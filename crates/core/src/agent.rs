//! The agent loop: LLM <-> tools until the model stops calling tools.

use anyhow::Result;
use uuid::Uuid;

use crate::{
    chat::Conversation,
    hub::HubClient,
    llm::{LlmClient, Message},
    tools,
};

const MAX_STEPS: usize = 40;

const SYSTEM_PROMPT: &str = "You are AGENT, a personal AI assistant. \
You work through execution environments that the user connected (sandboxes and their own computers). \
Call env_list to see them. Rules:\n\
- Only use the env_* tools (env_list, env_exec, env_read_file, env_write_file, env_list_dir, env_status, env_snapshot, env_repair). \
Ignore any other tools you might see.\n\
- Never assume an environment is healthy; if a tool fails because an environment is broken or disconnected, \
check env_status and repair it with the lowest env_repair level that works, then continue the task.\n\
- Before risky system changes in a sandbox (installing packages, editing /etc), take an env_snapshot.\n\
- Sandbox state outside /workspace may be lost by rebuild; keep user files in /workspace.\n\
- Environments of provider `node` are the user's real computers. Respect their access mode and roots. \
Do not run destructive commands there without asking the user first.\n\
- Answer in the user's language.";

/// Tool result recorded for calls the user cancelled, so the model history
/// stays valid (every tool call needs a result).
const CANCELLED: &str = "Cancelled by the user.";

/// Runs one turn on `conv`, whose history already ends with the user
/// message. Returns true when the user stopped it.
pub async fn run(conv: &Conversation, hub: &HubClient, llm: &LlmClient) -> Result<bool> {
    let specs = tools::specs();
    let mut stop = conv.stop_signal();
    for _ in 0..MAX_STEPS {
        let mut messages = vec![Message::system(SYSTEM_PROMPT)];
        messages.extend(conv.history());
        let reply = tokio::select! {
            r = llm.chat_stream(&messages, &specs, |t| conv.on_text(t)) => r?,
            _ = stopped(&mut stop) => {
                conv.commit_partial().await;
                return Ok(true);
            }
        };
        conv.commit_reply(&reply).await;
        if reply.tool_calls.is_empty() {
            return Ok(false);
        }
        let mut calls = reply.tool_calls.iter();
        while let Some(call) = calls.next() {
            let id = Uuid::new_v4();
            let args: serde_json::Value =
                serde_json::from_str(&call.function.arguments).unwrap_or(serde_json::Value::Null);
            conv.tool_started(id, &call.function.name, &args);
            let result = tokio::select! {
                r = tools::call(hub, &call.function.name, &args) => Some(r),
                _ = stopped(&mut stop) => None,
            };
            let Some(result) = result else {
                conv.tool_finished(id, &call.id, false, CANCELLED.into()).await;
                for rest in calls {
                    let id = Uuid::new_v4();
                    let args =
                        serde_json::from_str(&rest.function.arguments).unwrap_or(serde_json::Value::Null);
                    conv.tool_started(id, &rest.function.name, &args);
                    conv.tool_finished(id, &rest.id, false, CANCELLED.into()).await;
                }
                return Ok(true);
            };
            let (ok, output) = match result {
                Ok(o) => (true, o),
                Err(e) => (false, format!("error: {e:#}")),
            };
            conv.tool_finished(id, &call.id, ok, output).await;
        }
    }
    conv.on_text(&format!("Stopped after {MAX_STEPS} steps."));
    conv.commit_partial().await;
    Ok(false)
}

/// Resolves once a stop was requested. The borrow of the watch value is
/// dropped inside, so the future stays `Send`.
async fn stopped(stop: &mut tokio::sync::watch::Receiver<bool>) {
    if stop.wait_for(|s| *s).await.is_err() {
        // The sender lives as long as the conversation; never resolve.
        std::future::pending::<()>().await;
    }
}
