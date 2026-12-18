//! The agent loop: LLM <-> tools until the model stops calling tools.
//!
//! Every tool call passes the user's policy first: `auto` runs, `ask` shows
//! an approval request and waits, `deny` refuses. Tools that talk to the user
//! (`ask_user`, `request_credential`) are handled here; everything that runs
//! in an environment goes through env-hub.

use agent_proto::{
    client::{CredentialField, RequestKind},
    vault::SecretKind,
};
use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use uuid::Uuid;

use agent_proto::skills::SkillAccess;

use crate::{
    chat::{Answer, Conversation},
    hub::HubClient,
    llm::{FunctionSpec, LlmClient, Message, ToolSpec},
    mcp_tools,
    policy::{Decision, Policy},
    skill_tools,
    skills::Skills,
    tools,
};

const MAX_STEPS: usize = 40;

const SYSTEM_PROMPT: &str = "You are AGENT, a personal AI assistant. \
You work through execution environments that the user connected (sandboxes and their own computers). \
Call env_list to see them. Rules:\n\
- Use only the tools you are given. Ignore any other tools you might see.\n\
- Never assume an environment is healthy; if a tool fails because an environment is broken or disconnected, \
check env_status and repair it with the lowest env_repair level that works, then continue the task.\n\
- Before risky system changes in a sandbox (installing packages, editing /etc), take an env_snapshot.\n\
- Sandbox state outside /workspace may be lost by rebuild; keep user files in /workspace.\n\
- Environments of provider `node` are the user's real computers. Respect their access mode and roots. \
Do not run destructive commands there without asking the user first.\n\
- When you need a decision from the user, call ask_user instead of guessing.\n\
- Never ask the user to type a password, token or other secret into the chat. Call request_credential: \
the user enters it in a secure form, it is stored in the vault and you receive only its id. \
You can never read a stored secret, and you must not try to.\n\
- If the user declines a request or denies a tool call, respect it and do not retry the same action.\n\
- Answer in the user's language.";

/// Tool result recorded for calls the user cancelled, so the model history
/// stays valid (every tool call needs a result).
const CANCELLED: &str = "Cancelled by the user.";

/// What a turn can use.
pub struct Turn<'a> {
    pub conv: &'a Conversation,
    pub hub: &'a HubClient,
    pub llm: &'a LlmClient,
    pub policy: Policy,
    pub runtime: &'a crate::runtime::Resources,
    pub skills: &'a Skills,
    pub skill_access: SkillAccess,
    pub mcp: &'a crate::mcp::Mcp,
    pub mcp_access: agent_proto::mcp::McpAccess,
    pub browsers: &'a crate::browser::Browsers,
    pub vault: &'a crate::vault::VaultClient,
    pub devices: &'a crate::devices::Devices,
    /// The project of a project conversation; None for a global one.
    pub project: Option<&'a agent_proto::client::Project>,
}

fn spec(name: &'static str, description: &'static str, parameters: Value) -> ToolSpec {
    ToolSpec { kind: "function", function: FunctionSpec { name, description, parameters } }
}

/// Tools that talk to the user instead of an environment.
fn user_tools() -> Vec<ToolSpec> {
    vec![
        spec(
            "ask_user",
            "Ask the user to choose between a few options and wait for the answer. Use for decisions you should not make alone.",
            json!({"type": "object", "properties": {
                "question": {"type": "string"},
                "options": {"type": "array", "items": {"type": "string"}, "minItems": 2, "maxItems": 6}
            }, "required": ["question", "options"]}),
        ),
        spec(
            "request_credential",
            "Ask the user for credentials in a secure form. The values are stored in the vault, bound to `origin`; you receive only the secret id. Use for site logins (kind login: fields username and password, optionally totp) and API tokens (kind api_token: field token; AWS SigV4: access_key_id, secret_access_key and optional session_token, all secret).",
            json!({"type": "object", "properties": {
                "name": {"type": "string", "description": "Service name shown to the user, e.g. GitHub"},
                "origin": {"type": "string", "description": "https://host the credential is for"},
                "purpose": {"type": "string", "description": "Why you need it, in the user's language"},
                "kind": {"type": "string", "enum": ["login", "api_token"]},
                "fields": {"type": "array", "items": {"type": "object", "properties": {
                    "name": {"type": "string"}, "label": {"type": "string"},
                    "secret": {"type": "boolean"}, "optional": {"type": "boolean"}
                }, "required": ["name", "label"]}, "description": "Defaults to the usual fields for the kind"}
            }, "required": ["name", "origin", "purpose", "kind"]}),
        ),
    ]
}

/// Runs one turn on `conv`, whose history already ends with the user
/// message. Returns true when the user stopped it.
pub async fn run(turn: &Turn<'_>) -> Result<bool> {
    let conv = turn.conv;
    let mut specs = tools::specs();
    specs.extend(user_tools());
    if turn.project.is_none() {
        specs.extend(crate::runtime::specs());
    }
    specs.extend(skill_tools::specs(turn.skill_access));
    if turn.browsers.configured() {
        specs.extend(crate::browser::specs());
    }
    // Device tools are read once per turn: a device that goes offline
    // mid-turn makes its calls fail with a clear message.
    let devices = turn.devices.prepare();
    specs.extend(devices.specs);
    // A project conversation reads its folder's instructions and skills at
    // the start of every turn (they may change between turns).
    let project_ctx = match turn.project {
        Some(p) => Some(crate::projects::ProjectContext::load(turn.hub, p).await),
        None => None,
    };
    // Skills and MCP servers are read once per turn, so one added mid-turn
    // shows from the next message on.
    let mcp = mcp_tools::prepare(turn.mcp, turn.mcp_access).await;
    specs.extend(mcp.specs.iter().cloned());
    let system = format!(
        "{SYSTEM_PROMPT}{}{}{}{}{}",
        match (turn.project, &project_ctx) {
            (Some(p), Some(c)) => c.prompt(p),
            _ => String::new(),
        },
        devices.prompt,
        if turn.browsers.configured() { crate::browser::PROMPT } else { "" },
        skill_tools::prompt_section(turn.skills, turn.skill_access).await,
        mcp_tools::prompt_section(&mcp)
    );
    // MCP tools the server marks read-only run on their own unless the user
    // set a rule; everything else from MCP falls to the policy default.
    let mut policy = turn.policy.clone();
    for name in &mcp.read_only {
        if !policy.has_rule_for(name) {
            policy.rules.insert(name.clone(), Decision::Auto);
        }
    }
    let turn = &Turn { policy, ..*turn };
    let mcp = &mcp;
    // A denied tool is not offered at all.
    specs.retain(|s| turn.policy.decide(s.function.name) != Decision::Deny);
    let mut stop = conv.stop_signal();
    for _ in 0..MAX_STEPS {
        let mut messages = vec![Message::system(system.clone())];
        messages.extend(conv.history());
        let reply = tokio::select! {
            r = turn.llm.chat_stream(&messages, &specs, |t| conv.on_text(t)) => r?,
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
            let name = call.function.name.as_str();
            let args: Value = serde_json::from_str(&call.function.arguments).unwrap_or(Value::Null);
            conv.tool_started(id, name, &args);
            let result = tokio::select! {
                r = call_tool(turn, mcp, name, &args) => Some(r),
                _ = stopped(&mut stop) => None,
            };
            let Some(result) = result else {
                conv.tool_finished(id, &call.id, false, CANCELLED.into()).await;
                for rest in calls {
                    let id = Uuid::new_v4();
                    let args = serde_json::from_str(&rest.function.arguments).unwrap_or(Value::Null);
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

/// Applies the policy, then runs the tool.
async fn call_tool(turn: &Turn<'_>, mcp: &mcp_tools::McpTurn, name: &str, args: &Value) -> Result<String> {
    if crate::runtime::is_tool(name) {
        anyhow::ensure!(turn.project.is_none(), "runtime unavailable in projects");
        return crate::runtime::call(turn, name, args).await;
    }
    match turn.policy.decide(name) {
        Decision::Deny => bail!("the user's policy does not allow {name}"),
        Decision::Ask => {
            let summary = describe(name, args);
            let answer = turn
                .conv
                .ask(RequestKind::Approval { tool: name.to_string(), arguments: args.clone(), summary })
                .await;
            match answer {
                Some(Answer::Approved) => {}
                Some(Answer::Denied | Answer::Dismissed) => {
                    return Ok(format!(
                        "The user denied running {name}. Do not retry it; ask or continue otherwise."
                    ));
                }
                _ => bail!("no approval"),
            }
        }
        Decision::Auto => {}
    }
    match name {
        "ask_user" => ask_user(turn, args).await,
        "request_credential" => request_credential(turn, args).await,
        n if n == "mcp_add" || mcp.routes.contains_key(n) => {
            mcp_tools::call(turn.mcp, turn.conv, mcp, n, args).await
        }
        n if crate::devices::Devices::is_device_tool(n) => turn.devices.call(n, args).await,
        n if crate::browser::is_browser_tool(n) => {
            crate::browser::call(turn.browsers, turn.vault, turn.conv, n, args).await
        }
        n if skill_tools::is_skill_tool(n) => {
            skill_tools::call(turn.skills, turn.hub, turn.skill_access, n, args).await
        }
        _ => match turn.project {
            Some(p) => project_env_call(turn, p, name, args).await,
            None => tools::call(turn.hub, name, args).await,
        },
    }
}

/// Environment tools in a project conversation: only the project's
/// environment, commands and relative paths in the project folder, and the
/// AGENTS.md of folders below the root shown with files read there.
async fn project_env_call(
    turn: &Turn<'_>,
    project: &agent_proto::client::Project,
    name: &str,
    args: &Value,
) -> Result<String> {
    use crate::projects::{join, nested_instructions};
    let mut args = args.clone();
    if name != "env_list" {
        match args.get("env").and_then(Value::as_str) {
            None => args["env"] = json!(project.env),
            Some(e) if e != project.env => bail!(
                "this conversation belongs to project {} and works only in environment {}; \
                 start a global conversation to use {e}",
                project.name,
                project.env
            ),
            Some(_) => {}
        }
    }
    let absolute = |p: &str| p.starts_with('/') || (p.len() > 2 && p.as_bytes()[1] == b':');
    if name == "env_exec" && args.get("cwd").and_then(Value::as_str).is_none_or(str::is_empty) {
        args["cwd"] = json!(project.path);
    }
    for key in ["path", "cwd"] {
        if let Some(p) = args.get(key).and_then(Value::as_str)
            && !absolute(p)
        {
            args[key] = json!(join(&project.path, p));
        }
    }
    if name == "env_list" {
        let envs: Vec<_> = turn.hub.list().await?.into_iter().filter(|e| e.name == project.env).collect();
        return Ok(serde_json::to_string_pretty(&envs)?);
    }
    let out = tools::call(turn.hub, name, &args).await?;
    if name == "env_read_file"
        && let Some(path) = args.get("path").and_then(Value::as_str)
    {
        let nested = nested_instructions(turn.hub, project, path).await;
        if !nested.is_empty() {
            let mut s = out;
            for (file, text) in nested {
                s += &format!("\n\n<nested_instructions file=\"{file}\">\n{text}\n</nested_instructions>");
            }
            return Ok(s);
        }
    }
    Ok(out)
}

/// One line for the approval card.
fn describe(name: &str, args: &Value) -> String {
    let env = args.get("env").and_then(Value::as_str);
    let detail = ["cmd", "path", "level", "label"]
        .iter()
        .find_map(|k| args.get(*k).and_then(Value::as_str))
        .map(|d| d.lines().next().unwrap_or(d).chars().take(160).collect::<String>());
    match (env, detail) {
        (Some(e), Some(d)) => format!("{name} on {e}: {d}"),
        (Some(e), None) => format!("{name} on {e}"),
        (None, Some(d)) => format!("{name}: {d}"),
        (None, None) => name.to_string(),
    }
}

async fn ask_user(turn: &Turn<'_>, args: &Value) -> Result<String> {
    #[derive(Deserialize)]
    struct A {
        question: String,
        options: Vec<String>,
    }
    let a: A = serde_json::from_value(args.clone()).context("invalid arguments")?;
    if a.options.len() < 2 {
        bail!("give at least two options");
    }
    match turn.conv.ask(RequestKind::Choice { question: a.question, options: a.options.clone() }).await {
        Some(Answer::Chosen(i)) => Ok(format!("The user chose: {}", a.options[i])),
        Some(_) => Ok("The user dismissed the question without choosing.".into()),
        None => bail!("cancelled"),
    }
}

async fn request_credential(turn: &Turn<'_>, args: &Value) -> Result<String> {
    #[derive(Deserialize)]
    struct F {
        name: String,
        label: String,
        #[serde(default)]
        secret: Option<bool>,
        #[serde(default)]
        optional: bool,
    }
    #[derive(Deserialize)]
    struct A {
        name: String,
        origin: String,
        purpose: String,
        kind: SecretKind,
        #[serde(default)]
        fields: Vec<F>,
    }
    let a: A = serde_json::from_value(args.clone()).context("invalid arguments")?;
    if a.kind == SecretKind::OAuth {
        bail!("OAuth accounts are connected through their own flow, not this form");
    }
    let field = |name: &str, label: &str, secret: bool, optional: bool| CredentialField {
        name: name.into(),
        label: label.into(),
        secret,
        optional,
    };
    let fields = if a.fields.is_empty() {
        match a.kind {
            SecretKind::Login => vec![
                field("username", "Username or email", false, false),
                field("password", "Password", true, false),
                field("totp", "One-time code secret (TOTP)", true, true),
            ],
            _ => vec![field("token", "API token", true, false)],
        }
    } else {
        a.fields
            .into_iter()
            .map(|f| {
                // Anything that is not obviously an identifier is masked.
                let secret = f.secret.unwrap_or(!matches!(f.name.as_str(), "username" | "email" | "user"));
                field(&f.name, &f.label, secret, f.optional)
            })
            .collect()
    };
    let request = RequestKind::Credential {
        name: a.name.clone(),
        origin: a.origin,
        purpose: a.purpose,
        fields,
        secret_kind: a.kind,
    };
    match turn.conv.ask(request).await {
        Some(Answer::Stored(id)) => Ok(format!(
            "The user stored the credential for {} in the vault as secret {id}. You cannot read it; pass this id to tools that use it.",
            a.name
        )),
        Some(_) => Ok("The user declined to provide the credential.".into()),
        None => bail!("cancelled"),
    }
}

/// Resolves once a stop was requested. The borrow of the watch value is
/// dropped inside, so the future stays `Send`.
pub(crate) async fn stopped(stop: &mut tokio::sync::watch::Receiver<bool>) {
    if stop.wait_for(|s| *s).await.is_err() {
        // The sender lives as long as the conversation; never resolve.
        std::future::pending::<()>().await;
    }
}
