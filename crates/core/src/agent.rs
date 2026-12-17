//! The agent loop: LLM <-> tools until the model stops calling tools.

use agent_proto::client::CoreToClient;
use anyhow::Result;
use tokio::sync::mpsc;
use uuid::Uuid;

use crate::{
    hub::HubClient,
    llm::{LlmClient, Message, ToolSpec},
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

pub struct Agent {
    hub: HubClient,
    tools: Vec<ToolSpec>,
    history: Vec<Message>,
}

impl Agent {
    pub fn new(hub: HubClient) -> Self {
        Self { hub, tools: tools::specs(), history: vec![Message::system(SYSTEM_PROMPT)] }
    }

    pub fn reset(&mut self) {
        self.history.truncate(1);
    }

    /// Handles one user message and streams events to the client.
    pub async fn turn(
        &mut self,
        llm: &LlmClient,
        text: String,
        out: &mpsc::Sender<CoreToClient>,
    ) -> Result<()> {
        let start = self.history.len();
        self.history.push(Message::user(text));
        let result = self.run(llm, out).await;
        if result.is_err() {
            // Drop the failed turn so the history stays valid for the next one.
            self.history.truncate(start);
        }
        result
    }

    async fn run(&mut self, llm: &LlmClient, out: &mpsc::Sender<CoreToClient>) -> Result<()> {
        for _ in 0..MAX_STEPS {
            let reply = llm.chat(&self.history, &self.tools).await?;
            self.history.push(reply.clone());
            if let Some(text) = reply.content.as_deref().filter(|t| !t.trim().is_empty()) {
                let _ = out.send(CoreToClient::AssistantMessage { text: text.to_string() }).await;
            }
            if reply.tool_calls.is_empty() {
                return Ok(());
            }
            for call in reply.tool_calls {
                let id = Uuid::new_v4();
                let args: serde_json::Value =
                    serde_json::from_str(&call.function.arguments).unwrap_or(serde_json::Value::Null);
                let _ = out
                    .send(CoreToClient::ToolCall {
                        id,
                        name: call.function.name.clone(),
                        arguments: args.clone(),
                    })
                    .await;
                let (ok, output) = match tools::call(&self.hub, &call.function.name, &args).await {
                    Ok(o) => (true, o),
                    Err(e) => (false, format!("error: {e:#}")),
                };
                let _ = out.send(CoreToClient::ToolResult { id, ok, output: output.clone() }).await;
                self.history.push(Message::tool(call.id, output));
            }
        }
        let _ = out
            .send(CoreToClient::AssistantMessage { text: format!("Stopped after {MAX_STEPS} steps.") })
            .await;
        Ok(())
    }
}
