//! The agent loop: LLM <-> tools until the model stops calling tools.
//!
//! Every tool call passes the user's policy first: `auto` runs, `ask` shows
//! an approval request and waits, `deny` refuses. Tools that talk to the user
//! (`ask_user`, `request_credential`) are handled here; everything that runs
//! in an environment goes through env-hub.

use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use unum_proto::{
    client::{ApprovalSubject, Attachment, CredentialField, GoalStatus, RequestKind},
    vault::SecretKind,
};
use uuid::Uuid;

use unum_proto::skills::SkillAccess;

use crate::{
    Environments,
    chat::{Answer, Conversation},
    llm::{FunctionSpec, LlmClient, ToolSpec},
    mcp_tools,
    policy::{Decision, Policy, ScriptConsent},
    prompts::reference,
    skill_tools,
    skills::Skills,
    tools,
};

/// Tool result recorded for calls the user cancelled, so the model history
/// stays valid (every tool call needs a result).
const CANCELLED: &str = "Cancelled by the user.";

/// What a turn can use.
pub struct Turn<'a> {
    pub agent_id: Uuid,
    pub session: Option<Uuid>,
    /// As the turn began, like the instructions.
    pub identity: &'a crate::prompts::Identity,
    pub instructions: &'a unum_proto::instructions::Instructions,
    /// As the turn began; a save applies from the next one.
    pub prompts: &'a crate::prompts::Config,
    pub server: &'a std::sync::Arc<crate::UserScope>,
    pub conv: &'a Conversation,
    pub hub: &'a Environments,
    pub llm: &'a LlmClient,
    pub policy: Policy,
    pub runtime: &'a crate::runtime::Resources,
    pub store: &'a crate::store::Store,
    pub skills: &'a Skills,
    pub skill_access: SkillAccess,
    pub mcp: &'a crate::mcp::Mcp,
    pub mcp_access: unum_proto::mcp::McpAccess,
    pub browsers: &'a crate::browser::Browsers,
    pub vault: &'a vault::Vault,
    pub devices: &'a crate::devices::Devices,
    /// The project of a project conversation; None for a global one.
    pub project: Option<&'a unum_proto::client::Project>,
    /// Only set by the parent for a call from installed capsule code.
    pub(crate) capsule: Option<&'a code_host::Principal>,
    /// Owner consent for a capsule refreshing itself. It bounds every call.
    pub refresh: Option<&'a crate::runtime::refresh::Approval>,
}

pub(crate) fn spec(name: &'static str, description: &'static str, parameters: Value) -> ToolSpec {
    ToolSpec {
        kind: "function",
        function: FunctionSpec { name: name.into(), description: description.into(), parameters },
    }
}

/// Tools that talk to the user instead of an environment.
fn user_tools() -> Vec<ToolSpec> {
    vec![
        spec(
            "ask_user",
            "Ask the user and wait for the answer. Use for decisions you should not make alone. Always send a questions array, even for one question. Use type multiple when inviting several selections. The user can always type their own answer instead, so do not add an option for it.",
            questions::schema(),
        ),
        spec(
            "request_credential",
            "Ask the user for credentials in a secure form. The values are stored in Vault, with optional ordered origin hints (not permission to use the credential); you receive only the secret id. Use for site logins (kind login: fields username and password) and API tokens (kind api_token: field token; AWS SigV4: access_key_id, secret_access_key and optional session_token, all secret).",
            json!({"type": "object", "properties": {
                "name": {"type": "string", "description": "Service name shown to the user, e.g. GitHub"},
                "origins": {"type": "array", "items": {"type": "string"}, "description": "Preferred origins in order, e.g. https://host or tls://hostname:port. Hints do not register browser sign-ins."},
                "kind": {"type": "string", "enum": ["login", "api_token"]},
                "fields": {"type": "array", "items": {"type": "object", "properties": {
                    "name": {"type": "string"}, "label": {"type": "string"},
                    "secret": {"type": "boolean"}, "optional": {"type": "boolean"}
                }, "required": ["name", "label"]}, "description": "Custom API token fields only. Never request one-time codes or setup keys."}
            }, "required": ["name", "kind"]}),
        ),
    ]
}

pub(crate) enum CaptureRenderer {
    Cdp,
    Desktop(crate::devices::CaptureTarget),
}
impl Turn<'_> {
    // A chat can switch profiles without a global policy revision change.
    pub(crate) fn grant_key(&self, policy: &Policy, key: &str) -> String {
        format!("{}:{}:{key}", self.agent_id, policy.agent_revision)
    }

    /// Reload global policy without dropping turn or worker ceilings. A deleted
    /// profile must not silently switch an in-flight operation to the default.
    pub(crate) async fn current_policy(&self) -> Result<Policy> {
        let mut p = self.store.policy().await?;
        let profiles = self.store.agent_profiles().await?;
        p.delegated_by = self.policy.delegated_by;
        p.agent_revision = profiles.revision;
        let profile = profiles.agents.iter().find(|a| a.id == self.agent_id).context("Agent removed")?;
        if let Some(parent) = p.delegated_by {
            anyhow::ensure!(profile.allow_subagent, "Delegated agent unavailable");
            let owner = profiles.agents.iter().find(|a| a.id == parent).context("Parent agent removed")?;
            crate::policy::apply_agent(&mut p, &owner.permissions);
            crate::policy::delegate(&mut p, &profile.permissions);
        } else {
            crate::policy::apply_agent(&mut p, &profile.permissions);
        }
        if let Some(principal) = self.capsule {
            principal.check(self.server).await?;
            // Keep global rules, delegation identity and mandatory ceilings, but
            // neither inherit the calling agent's grants nor its tool filters.
            p.agent_overrides.clear();
            p.parent_guards.clear();
            p.ceilings.clone_from(&self.policy.ceilings);
            principal.apply_policy(&mut p);
        } else {
            crate::policy::retain_snapshot(&mut p, &self.policy);
        }
        if let Some(approval) = self.refresh {
            approval.check(self).await?;
        }
        Ok(p)
    }

    pub(crate) fn capture_renderer(&self) -> Option<CaptureRenderer> {
        if self.browsers.configured() {
            Some(CaptureRenderer::Cdp)
        } else {
            self.devices.capture_target(self.session).map(CaptureRenderer::Desktop)
        }
    }
}

fn available_in_context(name: &str, unattended: bool, delegated: bool, capture: bool) -> bool {
    crate::host_features::required(name).available(unattended, delegated, capture)
}

#[test]
fn foreground_tools_are_owner_only() {
    // Like clicking and reading, for scheduled capsules and workers too.
    for name in [
        "browser_click",
        "browser_select",
        "browser_snapshot",
        "browser_wait",
        "browser_blockers",
        "browser_resolve",
    ] {
        assert!(available_in_context(name, true, false, false));
        assert!(available_in_context(name, false, true, false));
    }
    assert!(available_in_context("file_send", false, true, false));
    for tool in crate::subagents::controls().into_iter().chain([
        crate::subagents::spec(),
        crate::subagents::spawn_spec(),
        crate::browser::specs().into_iter().find(|s| s.function.name == "browser_dialog").unwrap(),
        goal::get_tool(),
        goal::control_tool(),
        goal::create_tool(),
        goal::tool(),
    ]) {
        let name = &tool.function.name;
        assert!(available_in_context(name, false, false, false));
        assert!(!available_in_context(name, true, false, false));
        assert!(!available_in_context(name, false, true, false));
    }
}

#[test]
fn capture_requires_an_interactive_owner_and_renderer() {
    assert!(available_in_context("capsule_capture", false, false, true));
    assert!(!available_in_context("capsule_capture", false, false, false));
    assert!(available_in_context("capsule_save", false, false, false));
    for name in ["capsule_capture", "capsule_save", "capsule_delete"] {
        assert!(!available_in_context(name, true, false, true));
        assert!(!available_in_context(name, false, true, true));
    }
}

fn time_spec() -> ToolSpec {
    spec(
        "time_now",
        "Return UTC and local time for an optional IANA time zone (default UTC).",
        json!({"type":"object","properties":{
            "timezone":{"type":"string","description":"IANA name, e.g. Asia/Seoul"}
        },"additionalProperties":false}),
    )
}

fn file_specs() -> Vec<ToolSpec> {
    let mut specs = vec![spec(
        "file_list",
        "List published Files metadata across chats, newest first. Filter by conversation_id or type. No content is read.",
        crate::attachments::browse_schema(false),
    )];
    specs.push(spec(
        "file_search",
        "Search global Files metadata by name, MIME, ID or chat title. Optional conversation_id: current or chat UUID.",
        crate::attachments::browse_schema(true),
    ));
    specs.push(spec(
        "file_send",
        "Send files together in order or none. Each item: UTF-8 text with name, environment path (env required outside projects, optional name), or Files id (published or an unsent draft). An ID sends the exact original bytes. Shows files to the user without model input. 32 MiB per file. Standalone .html files support visual diagrams and mockups (inline CSS/SVG; embedded JavaScript requires explicit user execution in the detail viewer; no external resources). Returns an array with published IDs.",
        json!({"type":"object","required":["files"],"additionalProperties":false,"properties":{
            "files":{"type":"array","minItems":1,"items":{
                "type":"object","additionalProperties":false,"properties":{
                    "env":{"type":"string"},"path":{"type":"string"},"name":{"type":"string"},
                    "text":{"type":"string"},"id":{"type":"string"}
                }
            }}
        }}),
    ));
    specs.extend(file_tools::specs());
    specs.push(spec("file_read", "Read a published Files ID or an unsent text draft. Use text.start_line/end_line (1-based inclusive), text.find with context, or text.tail for numbered excerpts. Bare reads and character offset return unnumbered text. Images, audio and PDF support regions, seconds or pages.", crate::media::schema()));
    specs.push(spec("file_copy", "Copy a Files original (published or an unsent draft) into an environment for processing. Provide env outside a project. Relative project paths start in its folder.",json!({"type":"object","properties":{"id":{"type":"string"},"env":{"type":"string"},"path":{"type":"string"}},"required":["id","path"]})));
    specs
}

/// Every built-in that `registry` can advertise, before any availability check.
/// Both use the same definitions; device, capsule and MCP tools are dynamic.
pub(crate) fn builtins() -> Vec<ToolSpec> {
    let mut specs = tools::specs();
    specs.extend(user_tools());
    specs.extend(skill_tools::specs(true, true, true));
    specs.extend(crate::runtime::specs());
    specs.extend(crate::browser::specs());
    specs.push(time_spec());
    specs.push(mcp_tools::add_spec());
    specs.extend(goal::specs());
    specs.push(crate::subagents::notify_spec());
    specs.extend(crate::subagents::specs());
    specs.extend(file_specs());
    specs.extend(crate::features::specs());
    specs.extend(crate::scheduler::tools::specs());
    specs
}

/// Policy inputs of every tool a turn advertises: name, service key, read-only.
#[cfg(test)]
pub(crate) async fn advertised(turn: &Turn<'_>) -> Result<Vec<(String, Option<String>, bool)>> {
    let r = registry(turn).await?;
    let direct = r.specs.iter().map(|s| s.function.name.clone());
    Ok(direct
        .chain(r.catalog.names().map(str::to_owned))
        .map(|name| (service_key(&r.mcp, &name), is_read(&r.mcp, &name), name))
        .map(|(key, read, name)| (name, key, read))
        .collect())
}

pub(crate) struct AgentManifest {
    folder: Option<crate::projects::ProjectContext>,
    capabilities: crate::composition::Capabilities,
    skills: skill_tools::SkillCatalog,
    specs: Vec<ToolSpec>,
    catalog: crate::catalog::Catalog,
    mcp: mcp_tools::McpTurn,
    features: crate::features::Prepared,
}

#[cfg(test)]
pub(crate) async fn system_prompt(turn: &Turn<'_>) -> Result<String> {
    Ok(prepare(turn).await?.0)
}

/// Context usage of the conversation's next request: its system prompt and
/// tools as this turn would build them, and its history.
pub async fn usage(turn: &Turn<'_>) -> Result<unum_proto::client::ContextUsage> {
    let (system, prepared) = prepare(turn).await?;
    let manager = crate::context::Manager::for_chat(Some(turn.conv), turn.llm, &system, &prepared.specs)?;
    manager.with_images(&turn.server.attachments, true).estimate(turn.conv).await
}

pub async fn run(turn: &Turn<'_>, command: Option<&unum_proto::client::ChatCommand>) -> Result<bool> {
    let mut stop = turn.conv.stop_signal();
    let resume = matches!(command, Some(unum_proto::client::ChatCommand::Resume));
    let (system, manifest) = tokio::select! {
        biased;
        _ = stopped(&mut stop) => return Ok(true),
        result = async { turn.mcp.rediscover(true).await; prepare(turn).await } => result?,
    };
    let command = command.filter(|_| !resume);
    let runner = Runner { turn, manifest: &manifest, system: &system, worker: None };
    Ok(matches!(Box::pin(runner.execute(command, resume)).await?, Outcome::Cancelled))
}

pub(crate) async fn scheduled(
    turn: &Turn<'_>,
    name: &str,
    tool: Option<String>,
    args: Value,
    digest: &str,
) -> Result<String> {
    let p = registry(turn).await?;
    let runner = Runner { turn, manifest: &p, system: "", worker: None };
    let mut host = CodeHost::new(&runner);
    crate::runtime::scheduled(&mut host, turn, name, tool, args, digest).await
}

pub(crate) enum Outcome {
    Completed(String),
    Cancelled,
}

pub(crate) async fn run_child(
    parent: &Turn<'_>,
    worker: &crate::subagents::Worker<'_>,
    target: &crate::subagents::Target,
) -> Result<Outcome> {
    let mut policy = parent.current_policy().await?;
    let conv = worker.conversation(target, &policy)?;
    policy.delegated_by = Some(parent.agent_id);
    let identity = crate::prompts::Identity::of(&target.profile);
    let mut turn = Turn {
        conv: &conv,
        agent_id: target.profile.id,
        identity: &identity,
        instructions: &target.instructions,
        llm: &target.llm,
        policy,
        ..*parent
    };
    crate::policy::delegate(&mut turn.policy, &target.profile.permissions);
    turn.policy = turn.current_policy().await?;
    let (system, p) = prepare(&turn).await?;
    let runner = Runner { turn: &turn, manifest: &p, system: &system, worker: Some(worker) };
    // Avoid embedding the full agent loop in every worker future in join_all.
    crate::turn_log::scope(parent.conv.id, worker.id(), "subagent", Box::pin(runner.execute(None, false)))
        .await
}

pub(crate) struct Runner<'a> {
    pub(crate) turn: &'a Turn<'a>,
    manifest: &'a AgentManifest,
    system: &'a str,
    worker: Option<&'a crate::subagents::Worker<'a>>,
}
impl std::ops::Deref for Runner<'_> {
    type Target = AgentManifest;
    fn deref(&self) -> &Self::Target {
        self.manifest
    }
}

mod authorization;
mod code_host;
mod execution;
mod failures;
mod file_tools;
mod goal;
mod interaction;
#[cfg(test)]
mod policy_tests;
mod preparation;
pub(crate) mod preview;
pub(crate) mod questions;
mod tool_dispatch;

use authorization::{authorize, authorize_call, repeatable_read};
pub(crate) use authorization::{builtin_read, is_read, service_key};
pub(crate) use code_host::CodeHost;
use failures::tool_failure;
use interaction::{ask_user, request_credential};
use preparation::{manifest, prepare, registry, render_manifest, render_manifest_with_skills};
pub(crate) use tool_dispatch::current_time;
use tool_dispatch::dispatch;

/// Resolves once a stop was requested. The borrow of the watch value is
/// dropped inside, so the future stays `Send`.
pub(crate) async fn stopped(stop: &mut tokio::sync::watch::Receiver<bool>) {
    if stop.wait_for(|s| *s).await.is_err() {
        // The sender lives as long as the conversation; never resolve.
        std::future::pending::<()>().await;
    }
}
