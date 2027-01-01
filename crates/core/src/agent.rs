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

// Availability and authorization must not depend on the cached model prefix.
async fn registry(turn: &Turn<'_>) -> Result<AgentManifest> {
    manifest(turn, None).await
}

pub(crate) mod preview;
async fn manifest(
    turn: &Turn<'_>,
    preview: Option<&unum_proto::agents::AgentProfiles>,
) -> Result<AgentManifest> {
    let policy = &turn.policy;
    let unattended = turn.conv.unattended();
    let delegated = policy.delegated_by.is_some();
    let mut specs = tools::specs();
    if delegated && turn.conv.background_worker {
        specs.push(crate::subagents::notify_spec());
    }
    specs.extend(user_tools());
    specs.extend(turn.runtime.capsule_specs().await?);
    let mut skills = skill_tools::Permissions::new(policy, turn.skill_access).catalog(turn.skills).await?;
    specs.extend(skills.specs());
    let mut runtime = crate::runtime::specs();
    if delegated {
        crate::runtime::remove_worker_outputs(&mut runtime);
    }
    specs.extend(runtime);
    let capture = turn.capture_renderer().is_some();
    if turn.browsers.configured() {
        specs.extend(crate::browser::specs_for_wait(turn.runtime.control.policy().browser_wait_seconds));
    }
    specs.extend(turn.devices.prepare(policy));
    specs.push(time_spec());
    let mut mcp = if preview.is_some() {
        mcp_tools::prepare_with(turn.mcp, turn.mcp_access, true).await
    } else {
        mcp_tools::prepare(turn.mcp, turn.mcp_access).await
    };
    mcp.add_local(turn.hub).await?;
    specs.extend(mcp.specs.iter().cloned());
    let settings = turn.store.features().await?;
    let features = crate::features::Prepared::prepare(&crate::features::Access {
        settings: &settings,
        policy,
        unattended,
    });
    if !delegated && !unattended {
        // The main agent keeps the same policy-filtered tools on report wakes and recovery.
        specs.extend(goal::user_specs(policy));
        let saved;
        let profiles = match preview {
            Some(p) => p,
            None => {
                saved = turn.store.agent_profiles().await?;
                &saved
            }
        };
        specs.extend(crate::subagents::tools(profiles, turn.conv.has_background_work()));
    }
    specs.extend(file_specs());
    specs.extend(features.specs());
    crate::scheduler::tools::prepare(turn, &mut specs).await?;
    specs.retain(|s| {
        let name = s.function.name.as_str();
        available_in_context(name, unattended, delegated, capture)
            && !(delegated && turn.capsule.is_some() && name == "file_send")
    });
    let (catalog, specs, capabilities) = crate::composition::assemble(specs, &mcp, policy, &mut skills)?;
    Ok(AgentManifest { folder: None, capabilities, skills, catalog, specs, mcp, features })
}

async fn prepare(turn: &Turn<'_>) -> Result<(String, AgentManifest)> {
    let mut live = registry(turn).await?;
    live.folder = match turn.project {
        Some(p) => {
            let include_skills = skill_tools::Permissions::new(&turn.policy, turn.skill_access).project();
            Some(crate::projects::ProjectContext::load(turn.hub, p, include_skills).await)
        }
        None => None,
    };
    let system = render_manifest(turn, &live, |_, _, _| {}).await?;
    Ok((system, live))
}
async fn render_manifest(
    turn: &Turn<'_>,
    live: &AgentManifest,
    observe: impl FnMut(&str, &str, bool),
) -> Result<String> {
    render_manifest_with_skills(turn, live, &live.skills, observe).await
}
async fn render_manifest_with_skills(
    turn: &Turn<'_>,
    live: &AgentManifest,
    skills: &skill_tools::SkillCatalog,
    observe: impl FnMut(&str, &str, bool),
) -> Result<String> {
    let browser_profiles = if live.capabilities.prefix("browser_") {
        turn.browsers.profile_list().await?
    } else {
        String::new()
    };
    let scene = crate::prompts::Scene {
        tools: live.capabilities.clone(),
        background_work: turn.conv.has_background_work(),
        unattended: turn.conv.unattended(),
        delegated: turn.policy.delegated_by.is_some(),
        skills: Some(skills),
        project: turn.project.zip(live.folder.as_ref()),
        agent: Some(turn.identity),
        browser_profiles: &browser_profiles,
    };
    Ok(turn.prompts.render_with(&scene, turn.instructions, observe))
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

async fn external_input(conv: &Conversation) -> Result<Option<&'static str>> {
    Ok(if conv.apply_steering().await? {
        Some("steering")
    } else if conv.apply_reports().await? {
        Some("subagent")
    } else {
        None
    })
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
impl Runner<'_> {
    async fn execute(
        &self,
        command: Option<&unum_proto::client::ChatCommand>,
        resume: bool,
    ) -> Result<Outcome> {
        let Self { turn, worker, .. } = *self;
        let conv = turn.conv;

        let dialog = worker.filter(|w| w.background);
        let mut previews = crate::media::Previews::new(&turn.server.attachments);
        let mut stop = conv.stop_signal();
        // Progress is telemetry, not a budget. Stop on completion, cancellation or error.
        let mut step = 0_u32;
        let mut rejected_audio = false;
        // Provider limits may depend on the current batch. Never change the model catalog.
        let mut image_edge = None;
        let mut rejected_images = false;
        let mut steered = None;
        let mut llm = turn.llm.for_run();
        let mut goal = goal::Run::default();
        let mut goal_mode = worker.is_none() && command.is_none() && conv.active_goal().is_some();
        loop {
            // The prompt belongs to the turn. Re-evaluate tool availability and
            // authorization on each request, not project files or skill text:
            // a tool must not inject new instructions into its own running turn.
            let live;
            let prepared;
            let refreshed;
            let active = if step == 0 {
                self
            } else {
                live = Turn {
                    policy: turn.current_policy().await?,
                    skill_access: turn.store.skill_access().await,
                    mcp_access: turn.store.mcp_access().await,
                    ..*turn
                };
                prepared = tokio::select! {
                    _ = stopped(&mut stop) => return Ok(Outcome::Cancelled),
                    result = async {
                        live.mcp.rediscover(false).await;
                        let mut next=registry(&live).await?;
                        next.folder=self.manifest.folder.clone();
                        if !skill_tools::Permissions::new(&live.policy,live.skill_access).project()
                            && let Some(folder)=&mut next.folder {folder.skills.clear();}
                        // Keep live authorization and metadata for tool dispatch, but
                        // do not add or replace model-facing skill text mid-turn.
                        let visible = next.skills.restrict_prompt_to(&self.manifest.skills);
                        let system=render_manifest_with_skills(&live,&next,&visible,|_,_,_|{}).await?;
                        Ok::<_,anyhow::Error>((system,next))
                    } => result?,
                };
                refreshed = Runner { turn: &live, manifest: &prepared.1, system: &prepared.0, worker };
                &refreshed
            };
            let (turn, mcp) = (active.turn, &active.mcp);
            if goal_mode && !active.specs.iter().any(|s| s.function.name == "goal_update") {
                conv.pause_goal("Goal tool unavailable").await?;
                return Ok(Outcome::Cancelled);
            }
            let (system, specs) = (active.system, active.specs.as_slice());
            if let Some(w) = worker {
                w.step(step.saturating_add(1));
            }
            use unum_proto::client::Phase;
            if step > 0 {
                conv.progress(Phase::Reviewing, None);
            }
            step = step.saturating_add(1);
            let summary_id = Uuid::new_v4();
            let mut recovered = false;
            let mut overflow = false;
            let mut emitted = false;
            // Pick up input received during preparation as well. Consume at most
            // one steering batch per generation, including final-answer extensions.
            let worker_input = if let Some(w) = dialog {
                w.parent.apply_worker_messages(w.id(), conv, std::sync::Arc::downgrade(turn.server)).await?
            } else {
                false
            };
            if steered.is_none() {
                if worker_input {
                    steered = Some("steering");
                } else if worker.is_none() && command.is_none() {
                    steered = external_input(conv).await?;
                }
            }
            if steered.is_some() {
                goal.reset();
                llm.next_message();
            }
            let source = steered
                .take()
                .or_else(|| if goal.continuing { Some("goal") } else { (step > 1).then_some("tool") });
            crate::turn_log::step(step, source);
            let mut manager = crate::context::Manager::for_chat(Some(conv), &llm, system, specs)?;
            let mut resized = false;
            let reply = loop {
                manager.disable_audio = rejected_audio;
                manager = manager.with_images(&turn.server.attachments, !rejected_images);
                let (mut messages, usage, checkpoint) = tokio::select! {
                    biased;
                    _=stopped(&mut stop)=>return Ok(Outcome::Cancelled),
                    result=manager.prepare(conv,command,std::mem::take(&mut overflow))=>result?,
                };
                if let Some(cp) = checkpoint {
                    conv.checkpoint(cp).await?;
                    conv.progress(Phase::Preparing, None);
                }
                if command.is_some() {
                    return Ok(Outcome::Completed(String::new()));
                }
                if goal.continuing {
                    messages.push(crate::llm::Message::user(reference::goal::CONTINUE));
                }
                if resume && step == 1 {
                    messages.push(crate::llm::Message::user(reference::continuation::RESUME));
                }
                let has_images = messages.iter().any(|m| m.media.iter().any(|p| !p.source.audio()));
                let has_audio = messages.iter().any(|m| m.media.iter().any(|p| p.source.audio()));
                let inference = async {
                    crate::media::hydrate(&turn.server.attachments, &mut messages, image_edge).await?;
                    let active_goal = goal_mode && conv.goal_status() == Some(GoalStatus::Active);
                    llm.chat_stream_with_goal(
                        active_goal,
                        &messages,
                        specs,
                        None,
                        |t| {
                            conv.on_text(t);
                            if let Some(w) = worker {
                                w.text(t, !emitted);
                                emitted |= !t.is_empty();
                            }
                        },
                        |name| {
                            if let Some(name) = name {
                                conv.progress(
                                    Phase::Generating,
                                    specs
                                        .iter()
                                        .find(|s| s.function.name == name)
                                        .map(|s| s.function.name.as_str())
                                        .or_else(|| active.catalog.contains(name).then_some(name)),
                                );
                            } else {
                                conv.progress(Phase::Reasoning, None);
                            }
                        },
                        |s| conv.summary_delta(summary_id, s),
                    )
                    .await
                };
                let result = tokio::select! {
                    biased;
                    _ = stopped(&mut stop) => {
                        conv.commit_partial().await;
                        return Ok(Outcome::Cancelled);
                    }
                    r = inference => r,
                };
                match result {
                    Err(e) if !resized && e.is::<crate::llm::ImageEdgeLimit>() => {
                        let edge = e.downcast_ref::<crate::llm::ImageEdgeLimit>().unwrap().0;
                        if !messages
                            .iter()
                            .flat_map(|m| &m.media)
                            .any(|p| !p.source.audio() && p.width.max(p.height) > edge)
                        {
                            return Err(e);
                        }
                        image_edge = Some(edge);
                        resized = true;
                        continue;
                    }
                    Err(e) if has_audio && e.is::<crate::llm::AudioUnsupported>() => {
                        rejected_audio = true;
                        continue;
                    }
                    Err(e) if has_images && e.is::<crate::llm::ImagesUnsupported>() => {
                        rejected_images = true;
                        continue;
                    }
                    Err(e) if !recovered && e.is::<crate::llm::Overflow>() => {
                        recovered = true;
                        overflow = true;
                    }
                    r => {
                        let (reply, actual) = r?;
                        if let Some(w) = worker {
                            w.usage(manager.account(&actual, usage.fixed + usage.history, &reply));
                        } else if !resume && let Some(input) = actual.input {
                            manager.observe(conv, input, &messages, &usage);
                        }
                        break reply;
                    }
                }
            };
            if let Some(w) = worker
                && !emitted
                && let Some(text) = &reply.content
            {
                w.text(text, true);
            }
            conv.commit_reply(&reply).await?;
            if reply.tool_calls.is_empty() {
                if let Some(w) = dialog
                    && !w.parent.close_worker_if_empty(w.id())
                {
                    continue;
                }
                // A steer submitted during streaming extends this run, not the next one.
                if worker.is_none()
                    && let Some(source) = external_input(conv).await?
                {
                    steered = Some(source);
                    continue;
                }
                if goal_mode && goal.after_answer(conv).await? {
                    continue;
                }
                return Ok(Outcome::Completed(reply.content.unwrap_or_default()));
            }
            goal.reset();
            let mut tool_media = Vec::new();
            let mut calls = reply.tool_calls.iter();
            while let Some(call) = calls.next() {
                let id = Uuid::new_v4();
                let resolved =
                    active.catalog.resolve(&active.specs, &call.function.name, &call.function.arguments);
                let (actual, mut args, problem) = match resolved {
                    Ok((name, args)) => (name, args, None),
                    Err(e) => (call.function.name.clone(), Value::Null, Some(e)),
                };
                let name = actual.as_str();
                // A stale scheduled plan cannot actually present an input form.
                if conv.unattended()
                    && crate::host_features::required(name) == crate::host_features::Requirement::UserInput
                {
                    conv.require_attention();
                }
                tools::apply_model_defaults(name, &mut args);
                if problem.is_none()
                    && let Some(project) = turn.project
                {
                    crate::projects::apply_defaults(project, name, &mut args);
                }
                conv.tool_started(id, name, &args);
                if let Some(w) = worker {
                    w.tool(name, &args);
                }
                let mut control = None;
                let mut authorized = false;
                let mut delivered = Vec::new();
                let result = tokio::select! {
                    biased;
                    _ = stopped(&mut stop) => None,
                    r = async {
                        if let Some(e)=&problem {bail!("{e}");}
                        if call.function.name == "tool_execute" {
                            authorize(turn,mcp,"tool_execute",&json!({"name":name,"arguments":args}),worker).await?;
                        }
                        if name=="tool_search" {
                            authorize(turn,mcp,name,&args,worker).await?;
                            return active.catalog.search(&args);
                        }
                        if resume && !repeatable_read(mcp, name) && conv.already_completed(name, &args) {
                            bail!("Already completed. Use the saved result; do not repeat this action.");
                        }
                        if name == "goal_control" {
                            anyhow::ensure!(reply.tool_calls.len()==1, "Call goal_control alone");
                            let current = turn.current_policy().await?;
                            let action = goal::validate_control(conv, &args, &current)?;
                            authorize(turn,mcp,name,&args,worker).await?;
                            control = Some(action);
                            return Ok(String::new());
                        }
                        authorize(turn,mcp,name,&args,worker).await?;
                        authorized = true;
                        if name == "goal_get" {
                            anyhow::ensure!(args == json!({}), "goal_get takes no arguments");
                            return Ok(serde_json::to_string(&conv.current_goal())?);
                        }
                        if name == "goal_create" {
                            anyhow::ensure!(!goal_mode && matches!(conv.goal_status(), None | Some(GoalStatus::Completed)), "Unfinished goal: switch with goal_control action=edit, objective and resume=true");
                            anyhow::ensure!(goal::can_run(&turn.current_policy().await?), "Goal execution unavailable");
                            goal::create(conv, &args).await?;
                            goal_mode = true;
                            return Ok("Goal active. Replies continue until goal_update reports completion or a blocker.".into());
                        }
                        if name == "goal_update" {
                            anyhow::ensure!(goal_mode && conv.goal_status() == Some(GoalStatus::Active), "goal_update requires an active goal");
                            return goal.report(&args, reply.tool_calls.len());
                        }
                        if name == "subagent_notify" {
                            let w = worker.filter(|w| w.background).context("Only live background workers may report")?;
                            anyhow::ensure!(args.as_object().is_some_and(|o| o.len()==1), "Expected only message");
                            w.recheck(turn,name,mcp).await?;
                            return w.parent.notify_parent(w.id(),args["message"].as_str().context("Expected message")?.into()).await;
                        }
                        if name == "subagent_resume" {
                            return crate::subagents::resume(active,id,&args).await;
                        }
                        if name == "subagent_send" {
                            anyhow::ensure!(args.as_object().is_some_and(|o| o.len()==2), "Expected id and message");
                            return conv.send_worker(serde_json::from_value(args["id"].clone())?,args["message"].as_str().context("Expected message")?.into()).await;
                        }
                        if name == "subagent_read" {
                            return crate::subagents::read(conv,&args).await;
                        }
                        if crate::subagents::is_control(name) {
                            if name == "subagent_list" && args == json!({"targets":true}) {
                                return Ok(crate::subagents::directory(&turn.store.agent_profiles().await?));
                            }
                            let (output, ids) = conv.control(name, &args).await?;
                            delivered = ids;
                            return Ok(output);
                        }
                        if name=="subagent_spawn" {
                            return crate::subagents::spawn(active, id, &args).await;
                        }
                        if name=="subagent_run" {
                            return Box::pin(crate::subagents::batch(active, id, &args)).await.map(|out| conv.budget_results(out));
                        }
                        let mut host = CodeHost::new(active);
                        // Keep the browser and capsule dispatch futures off the turn's select stack.
                        let result = crate::runtime::in_execution(id,Box::pin(host.dispatch(name,&args))).await;
                        tool_media.append(&mut host.tool_media);
                        result
                    } => Some(r),
                };
                // Pause/clear may signal our own stop. Finish the serialized write
                // outside select! so cancellation cannot interrupt it mid-commit.
                let result = if let Some((action, expected)) = control {
                    let result = match &action {
                        goal::Action::Resume => conv.resume_goal(&expected).await.map(|()| true),
                        goal::Action::Edit { objective, resume } => {
                            conv.edit_goal(&expected, objective, *resume).await
                        }
                        _ => conv
                            .stop_or_clear_goal(action == goal::Action::Clear, Some(&expected))
                            .await
                            .map(|()| false),
                    };
                    Some(result.map(|active| {
                        goal_mode = active;
                        match (&action, active) {
                            (goal::Action::Edit { .. }, true) => {
                                "Goal updated and active. Continue toward the new objective."
                            }
                            (goal::Action::Edit { .. }, false) => "Goal updated. It is not running.",
                            (_, true) => "Goal resumed. Continue from saved progress.",
                            _ => "Goal control applied.",
                        }
                        .into()
                    }))
                } else {
                    result
                };
                // Track before any early return, including failed unattended calls.
                previews.track(&tool_media);
                // A cancelled handoff must not run later tool calls in the same
                // model response, even when the model requested them in advance.
                let result = if problem.is_none()
                    && worker.is_none()
                    && ((name == "browser_request_help"
                        && matches!(&result, Some(Err(e)) if e.is::<crate::browser::HandoffCancelled>()))
                        || (name == "subagent_wait" && *stop.borrow()))
                {
                    None
                } else {
                    result
                };
                // Never log unrecognized model-provided names or tool arguments.
                let logged_name = if problem.is_none() { name } else { "unknown" };
                let Some(result) = result else {
                    crate::turn_log::tool(logged_name, false);
                    if worker.is_none() && name == "browser_request_help" && *stop.borrow() {
                        turn.browsers.close(conv.id).await;
                    }
                    conv.tool_finished(id, &call.id, false, CANCELLED.into()).await;
                    for rest in calls {
                        let id = Uuid::new_v4();
                        let args = serde_json::from_str(&rest.function.arguments).unwrap_or(Value::Null);
                        conv.tool_started(id, &rest.function.name, &args);
                        conv.tool_finished(id, &rest.id, false, CANCELLED.into()).await;
                    }
                    conv.commit_tool_media(tool_media).await;
                    return Ok(Outcome::Cancelled);
                };
                let (ok, output, model_only) = match result {
                    // Only annotate direct model reads after authorization and rendering.
                    // Code and capsule callers always receive the literal file.
                    Ok(o) if name == "skill_read" => {
                        let unchanged = conv.skill_in_context(&args, &o);
                        (true, skill_tools::model_read(&args, o, unchanged), None)
                    }
                    Ok(o) => (true, o, None),
                    Err(e) => {
                        let (visible, model_only) = tool_failure(id, &e);
                        (false, visible, model_only)
                    }
                };
                crate::turn_log::tool(logged_name, ok);
                if let Some(w) = worker {
                    w.output(ok, &output);
                }
                // An ordinary authorized tool error is evidence, not a reason to kill
                // a scheduled agent. Never continue through a missing approval.
                if conv.unattended()
                    && (conv.needs_attention()
                        || (!ok && !authorized && problem.is_none() && name != "tool_search"))
                {
                    conv.finish_tool_result(id, &call.id, false, output.clone(), model_only).await;
                    for rest in calls {
                        let id = Uuid::new_v4();
                        conv.tool_started(id, &rest.function.name, &Value::Null);
                        conv.tool_finished(id, &rest.id, false, CANCELLED.into()).await;
                    }
                    bail!("{output}");
                }
                if delivered.is_empty() {
                    conv.finish_tool_result(id, &call.id, ok, output, model_only).await;
                } else {
                    conv.finish_wait(id, &call.id, output, &delivered).await?;
                }
            }
            // A user image part must never split an assistant/tool result batch.
            conv.commit_tool_media(tool_media).await;
            // The next iteration can now steer without splitting a tool-call batch.
        }
    }
}

/// Worker activity and unattended failures use only the first, user-visible string.
/// Never infer a trusted fault from guest-controlled error text.
fn tool_failure(id: Uuid, error: &anyhow::Error) -> (String, Option<String>) {
    if let Some(fault) = error.downcast_ref::<unum_proto::runtime::RuntimeFault>() {
        let mut detail = json!(fault);
        detail["execution_id"] = json!(id);
        detail["message"] = json!(fault.message());
        detail["retryable"] = json!(false);
        let mut visible = fault.message();
        if fault.code.starts_with("SQL_") {
            let unknown = fault.code == "SQL_COMMIT_UNKNOWN";
            detail["category"] = json!("database");
            detail["operation"] = json!("sql");
            detail["stage"] = json!(if unknown { "commit" } else { "database" });
            detail["outcome"] = json!(if unknown { "unknown" } else { "not_applied" });
        }
        if let Some(stage) = fault.fetch_stage() {
            detail["category"] = json!("network");
            detail["operation"] = json!("fetch");
            detail["stage"] = json!(stage);
            detail["outcome"] =
                json!(if stage == "receive_body" { "response_incomplete" } else { "no_response" });
        }
        if error.is::<crate::runtime::UnknownWrite>() {
            visible = "The result of the external request is unknown.";
            detail["message"] = json!(visible);
            detail["outcome"] = json!("unknown");
            detail["hint"] =
                json!("Verify the remote state before any further action. Do not replay the request.");
        }
        (visible.into(), Some(detail.to_string()))
    } else if error.is::<crate::browser::Interrupted>() {
        (error.to_string(), None)
    } else {
        (format!("error: {error:#}"), None)
    }
}

#[test]
fn fetch_failure_distinguishes_incomplete_read_from_unknown_write() {
    let issue = || {
        anyhow::Error::new(unum_proto::runtime::RuntimeFault {
            code: "FETCH_READ_INTERRUPTED".into(),
            actual: None,
            limit: None,
            unit: None,
        })
    };
    for (err, expected) in
        [(issue(), "response_incomplete"), (issue().context(crate::runtime::UnknownWrite), "unknown")]
    {
        let id = Uuid::new_v4();
        let (visible, detail) = tool_failure(id, &err);
        assert!(!visible.contains("FETCH_"));
        let data: Value = serde_json::from_str(&detail.unwrap()).unwrap();
        assert_eq!(data["code"], "FETCH_READ_INTERRUPTED");
        assert_eq!(data["stage"], "receive_body");
        assert_eq!(data["execution_id"], json!(id));
        assert_eq!(data["retryable"], false);
        assert_eq!(data["outcome"], expected);
    }
}

#[test]
fn ordinary_tool_errors_keep_their_context_and_do_not_parse_guest_json() {
    let text = r#"{"code":"SQL_CALL_LIMIT","actual":33}"#;
    let error = anyhow::Error::msg(text).context("guest");
    assert_eq!(tool_failure(Uuid::new_v4(), &error), (format!("error: guest: {text}"), None));
}

#[tokio::test]
async fn runtime_fault_details_only_reach_model_history() -> Result<()> {
    use unum_proto::client::{CoreToClient, TranscriptItem};
    let chats =
        crate::chat::Conversations::load(crate::db::Db::connect(&unum_test_db::fresh().await?).await?)
            .await?;
    let conv = chats.create("test", None).await?;
    let id = Uuid::new_v4();
    conv.tool_started(id, "runtime_run", &json!({}));
    let mut live = conv.open();
    let fault = unum_proto::runtime::RuntimeFault {
        code: "SQL_CALL_LIMIT".into(),
        actual: Some(33),
        limit: Some(32),
        unit: Some("calls".into()),
    };
    let message = fault.message();
    let error = anyhow::Error::new(fault).context("private context");
    let (visible, model_only) = tool_failure(id, &error);
    assert_eq!(visible, message);
    conv.finish_tool_result(id, "provider-call", false, visible, model_only).await;
    assert!(matches!(live.events.try_recv()?, CoreToClient::ToolResult { id: tid, ok: false, output }
        if tid == id && output == message));
    assert!(matches!(conv.open().items.last(),
        Some(TranscriptItem::Tool { ok: Some(false), output: Some(output), .. }) if output == message));
    let history = conv.active_history().2;
    let detail: Value = serde_json::from_str(history.last().unwrap().content.as_deref().unwrap())?;
    assert_eq!(
        detail,
        json!({
            "code":"SQL_CALL_LIMIT", "actual":33, "limit":32, "unit":"calls",
            "execution_id":id, "message":message, "retryable":false,
            "category":"database", "operation":"sql", "stage":"database", "outcome":"not_applied"
        })
    );
    Ok(())
}

pub(crate) fn service_key(mcp: &mcp_tools::McpTurn, name: &str) -> Option<String> {
    mcp.local
        .get(name)
        .map(|r| r.key())
        .or_else(|| mcp.routes.get(name).map(|(s, t)| mcp_tools::service_key(s.id, t)))
}
pub(crate) fn is_read(mcp: &mcp_tools::McpTurn, name: &str) -> bool {
    mcp.read_only.contains(name) && mcp.routes.contains_key(name)
}

fn repeatable_read(mcp: &mcp_tools::McpTurn, name: &str) -> bool {
    is_read(mcp, name) || builtin_read(name)
}

/// Built-ins that only read. The policy classifies them separately.
pub(crate) fn builtin_read(name: &str) -> bool {
    matches!(
        name,
        "subagent_list"
            | "goal_get"
            | "subagent_read"
            | "subagent_wait"
            | "device_list"
            | "time_now"
            | "env_list"
            | "file_list"
            | "file_search"
            | "file_read"
            | "capsule_list"
            | "capsule_read"
            | "skill_read"
            | "skill_list"
            | "skill_tree"
            | "notes_search"
            | "notes_read"
            | "agent_read"
            | "chats_search"
            | "chats_read"
    )
}

mod code_host;
mod file_tools;
mod goal;
#[cfg(test)]
mod policy_tests;
pub(crate) mod questions;
pub(crate) use code_host::CodeHost;

async fn approval_subject(turn: &Turn<'_>, policy: &Policy) -> Result<Option<ApprovalSubject>> {
    if let Some(principal) = turn.capsule {
        return Ok(Some(ApprovalSubject::Capsule { id: principal.id().to_owned() }));
    }
    let profiles = turn.store.agent_profiles().await?;
    anyhow::ensure!(profiles.revision == policy.agent_revision, "Permissions changed");
    let agent = profiles.agents.iter().find(|p| p.id == turn.agent_id).context("Agent removed")?;
    Ok(Some(ApprovalSubject::Agent { id: agent.id, name: agent.name.clone() }))
}

async fn remember_agent_read(turn: &Turn<'_>, current: &Policy, key: &str) -> Result<()> {
    let mut profiles = turn.store.agent_profiles().await?;
    anyhow::ensure!(profiles.revision == current.agent_revision, "Permissions changed");
    let agent = profiles.agents.iter_mut().find(|p| p.id == turn.agent_id).context("Agent removed")?;
    // A remembered read is not an explicit Allow: it must never defeat a
    // subsequent block, a profile limit, or a changed MCP read classification.
    agent.permissions.insert(format!("read:{key}"), Decision::Auto);
    let saved = turn.store.set_agent_profiles(profiles).await?;
    let live = turn.current_policy().await?;
    anyhow::ensure!(
        live.revision == current.revision && live.agent_revision == saved.revision,
        "Permissions changed"
    );
    Ok(())
}

async fn authorize(
    turn: &Turn<'_>,
    mcp: &mcp_tools::McpTurn,
    name: &str,
    args: &Value,
    worker: Option<&crate::subagents::Worker<'_>>,
) -> Result<()> {
    authorize_call(turn, mcp, name, args, worker, None).await
}

async fn authorize_call(
    turn: &Turn<'_>,
    mcp: &mcp_tools::McpTurn,
    name: &str,
    args: &Value,
    worker: Option<&crate::subagents::Worker<'_>>,
    host: Option<&mut CodeHost<'_>>,
) -> Result<()> {
    // Only CodeHost with a live worker can project a child onto its parent chat.
    // A capsule principal drops the agent profiles, so it cannot authorize this edge.
    if name == "file_send" && (worker.is_some() || turn.policy.delegated_by.is_some()) {
        anyhow::ensure!(
            turn.policy.delegated_by.is_some()
                && turn.capsule.is_none()
                && worker.is_some_and(|w| !w.parent.unattended()),
            "Missing delegated file delivery context"
        );
    }
    if !available_in_context(
        name,
        turn.conv.unattended(),
        worker.is_some(),
        name != "capsule_capture" || turn.capture_renderer().is_some(),
    ) {
        bail!("{name} is unavailable in this execution context");
    }
    if matches!(name, "env_exec" | "file_copy") {
        anyhow::ensure!(
            args["env"].as_str().is_some_and(|v| !v.trim().is_empty()),
            "Missing env: outside a project specify the target environment"
        );
    }
    let capsule_ask = match turn.capsule {
        Some(principal) if name != "tool_search" => principal.requires_approval(name)?,
        _ => false,
    };
    if crate::runtime::is_tool(name) && turn.capsule.is_none() {
        return Ok(());
    }
    let key = service_key(mcp, name);
    let read_only = is_read(mcp, name);
    let env = args["env"].as_str();
    let current = turn.current_policy().await?;
    // Searches (including tools.search from a running script) have no second
    // per-target authorization step. Do not disclose a stale catalog on revocation.
    if name == "tool_search" {
        if current != turn.policy {
            bail!("Permissions changed; request the catalog again");
        }
        if let Some(w) = worker {
            w.recheck(turn, name, mcp).await?;
        }
    }
    let decision = if let Some((id, _)) = name.strip_prefix("capsule__").and_then(|n| n.split_once("__")) {
        // The parent capsule grants this edge, not the agent. Keep explicit
        // global Run restrictions and mandatory ceilings on both entry points.
        let mut run = Decision::Auto;
        for key in [name, "runtime_run"] {
            match crate::policy::capsule_tool_decision(&current, key, args, "run", Some(id), Decision::Auto) {
                Decision::Deny => bail!("the user's policy does not allow {name}"),
                Decision::Ask => run = Decision::Ask,
                Decision::Auto => {}
            }
        }
        run
    } else {
        crate::policy::decide(&current, name, key.as_deref(), read_only, args)
    };
    let only_capsule_asks = capsule_ask && decision == Decision::Auto;
    let decision = if only_capsule_asks { Decision::Ask } else { decision };
    if !capsule_ask && name.starts_with("schedule_") && decision != Decision::Deny {
        // Scheduler validates the arguments and owns both read prompts and
        // mandatory mutation confirmations, including calls from code.
        return Ok(());
    }
    if name == "file_preview" && args["javascript"] == true {
        return authorize_script(turn, args, worker, current, capsule_ask).await;
    }
    // Only reads may be remembered across different arguments. No blanket
    // approval for payments, messaging, browser clicks or shell commands.
    let direct = worker.is_none()
        && current.delegated_by.is_none()
        && turn.refresh.is_none()
        && !turn.conv.unattended()
        && !crate::policy::agent_scoped(&current, name, key.as_deref());
    let safe_builtin = key.is_none() && crate::policy::rememberable_builtin(name);
    let agent_read = direct && turn.capsule.is_none() && (safe_builtin || read_only);
    // A capsule grant is keyed by the installed access snapshot, never by
    // agent identity alone. Do not persist a server-advertised read as an
    // unconditional capsule tool Allow (it could later become a write).
    let capsule_revision = turn
        .capsule
        .and_then(|p| p.direct_revision())
        .filter(|_| direct && only_capsule_asks && safe_builtin && host.is_some());
    let repeatable = agent_read || capsule_revision.is_some();
    let grant = match (turn.capsule, capsule_revision) {
        (Some(p), Some(revision)) => {
            turn.grant_key(&current, &format!("capsule:{}:{revision}:tool:{name}", p.id()))
        }
        _ => turn.grant_key(&current, &format!("{}:{env:?}", key.as_deref().unwrap_or(name))),
    };
    let pending = capsule_revision.is_some() && host.as_ref().is_some_and(|h| h.remembers_tool(name));
    match decision {
        Decision::Deny => bail!("the user's policy does not allow {name}"),
        Decision::Ask if pending || repeatable && turn.conv.granted(current.revision, &grant) => {}
        // The browser asks with the actual page and control instead.
        Decision::Ask
            if !capsule_ask
                && worker.is_none()
                && crate::browser::confirms(name)
                && (name != "browser_dialog"
                    || matches!(args["action"].as_str(), Some("accept" | "dismiss"))) => {}
        Decision::Ask => {
            let action = mcp.local.get(name).map(|r| r.label()).or_else(|| {
                mcp.routes.get(name).map(|(s, t)| format!("{} · {}", s.title, t.replace('_', " ")))
            });
            let summary = if read_only {
                "This service describes the action as read-only.".to_string()
            } else if key.is_some() {
                "This may change data or send information outside Unum. Review the details before allowing it.".to_string()
            } else {
                describe(name, args)
            };
            let summary = match turn.capsule {
                Some(principal) => format!("Capsule {}: {summary}", principal.id()),
                None => summary,
            };
            let (conv, summary) = match worker {
                Some(w) => (w.parent, w.waiting(&summary)),
                None => (turn.conv, summary),
            };
            let answer = conv
                .ask_for(
                    RequestKind::Approval {
                        tool: name.to_string(),
                        arguments: args.clone(),
                        summary,
                        action,
                        remember_chat: repeatable,
                        subject: approval_subject(turn, &current).await?,
                        remember_tool: repeatable && safe_builtin,
                        remember_service: agent_read && read_only && key.is_some(),
                    },
                    worker.is_some_and(|w| w.background),
                )
                .await;
            if turn.current_policy().await? != current {
                bail!("Permissions changed during approval; request the tool again");
            }
            match answer {
                Some(Answer::Approved) => {}
                Some(Answer::ApprovedChat) if repeatable => turn.conv.grant(current.revision, grant),
                Some(Answer::ApprovedTool) if capsule_revision.is_some() => {
                    host.context("missing capsule host")?.remember_tool(name)?;
                }
                Some(Answer::ApprovedTool) if agent_read && safe_builtin => {
                    remember_agent_read(turn, &current, name).await?;
                }
                Some(Answer::ApprovedService) if agent_read && read_only => {
                    remember_agent_read(turn, &current, key.as_deref().context("unknown service")?).await?;
                }
                Some(Answer::Denied | Answer::Dismissed) => {
                    bail!("The user denied running {name}. Do not retry it; ask or continue otherwise.");
                }
                _ => bail!("no approval"),
            }
        }
        Decision::Auto => {}
    }
    Ok(())
}

/// Running a file follows the owner's permissions: no prompt when they allow it,
/// otherwise one consent per chat, or per run when a rule asks every time.
async fn authorize_script(
    turn: &Turn<'_>,
    args: &Value,
    worker: Option<&crate::subagents::Worker<'_>>,
    current: Policy,
    capsule_ask: bool,
) -> Result<()> {
    let grant = turn.grant_key(&current, "file_preview:javascript");
    let consent = crate::policy::script_consent(&current, args);
    anyhow::ensure!(consent != ScriptConsent::Denied, "the user's policy does not allow file_preview");
    let conv = worker.map_or(turn.conv, |w| w.parent);
    anyhow::ensure!(
        !turn.conv.unattended() && !conv.unattended(),
        "JavaScript previews are unavailable in scheduled tasks"
    );
    // Refuse files that can never run before interrupting the user.
    crate::file_preview::runnable(turn, args).await?;
    let remember = turn.capsule.is_none()
        && worker.is_none()
        && consent == ScriptConsent::OncePerChat
        && !crate::policy::agent_scoped(&current, "file_preview", None);
    if !capsule_ask && consent == ScriptConsent::Allowed || remember && conv.granted(current.revision, &grant)
    {
        return Ok(());
    }
    let summary = "Run this file, written by Unum, in an isolated offline browser. Screenshots, text and errors go to the model. Isolation cannot rule out that scripts transmit data.";
    let answer = conv
        .ask_for(
            RequestKind::Approval {
                tool: "file_preview".into(),
                arguments: args.clone(),
                summary: worker.map_or_else(|| summary.to_string(), |w| w.waiting(summary)),
                action: None,
                remember_chat: remember,
                subject: approval_subject(turn, &current).await?,
                remember_tool: false,
                remember_service: false,
            },
            worker.is_some_and(|w| w.background),
        )
        .await;
    if turn.current_policy().await? != current {
        bail!("Permissions changed during approval; request the tool again");
    }
    match answer {
        Some(Answer::Approved) => Ok(()),
        Some(Answer::ApprovedChat) if remember => {
            conv.grant(current.revision, grant);
            Ok(())
        }
        Some(Answer::Denied | Answer::Dismissed) => {
            bail!("The user denied running this file. Do not retry it; use a static preview or ask.")
        }
        _ => bail!("no approval"),
    }
}

async fn send_files(turn: &Turn<'_>, args: &Value) -> Result<String> {
    let batch = args["files"].as_array().context("files must be an array")?;
    anyhow::ensure!(args.as_object().is_some_and(|o| o.len() == 1), "use files alone");
    anyhow::ensure!(!batch.is_empty(), "send at least one file");
    let mut files = Vec::with_capacity(batch.len());
    let result = async {
        // Stage one payload at a time; only metadata accumulates in memory.
        for (i, item) in batch.iter().enumerate() {
            files.push(prepare_file(turn, item).await.with_context(|| format!("files[{i}]"))?);
        }
        let output = serde_json::to_string(&files)?;
        // Staging can block on envd. Do not publish under stale worker permissions.
        if turn.policy.delegated_by.is_some() {
            anyhow::ensure!(
                turn.capsule.is_none() && turn.current_policy().await? == turn.policy,
                "Permissions changed; request the tool again"
            );
        }
        turn.conv.show_attachments(&files).await?;
        Ok(output)
    }
    .await;
    if result.is_err() {
        for (item, file) in batch.iter().zip(files) {
            if item.get("id").is_none() {
                let _ = turn.server.attachments.discard(file.id).await;
            }
        }
    }
    result
}

async fn prepare_file(turn: &Turn<'_>, args: &Value) -> Result<Attachment> {
    let fields = args.as_object().context("expected file arguments")?;
    anyhow::ensure!(
        fields.keys().all(|key| matches!(key.as_str(), "id" | "text" | "path" | "env" | "name"))
            && fields.values().all(Value::is_string),
        "unsupported file argument"
    );
    let file = match (args["id"].as_str(), args["text"].as_str(), args["path"].as_str()) {
        (Some(id), None, None) if fields.len() == 1 => {
            turn.server.attachments.accessible(id.parse()?).await?
        }
        (None, Some(text), None) if !fields.contains_key("env") => {
            let name = args["name"].as_str().filter(|v| !v.trim().is_empty()).context("missing file name")?;
            turn.server.attachments.stage(name, text.as_bytes().to_vec()).await?
        }
        (None, None, Some(path)) if !path.is_empty() => {
            use base64::{Engine, engine::general_purpose::STANDARD};
            use unum_proto::envd::{Op, OpResult, OpValue};
            let env = args["env"].as_str().context("missing environment")?;
            let name = args["name"].as_str().filter(|n| !n.is_empty()).unwrap_or(path);
            let path = path.to_owned();
            let bytes = match turn.hub.op(env, &Op::ReadBytes { path }).await? {
                OpResult::Ok { value: OpValue::Bytes { data } } => STANDARD.decode(data)?,
                OpResult::Err { message } => bail!("{message}"),
                _ => bail!("Unexpected response from envd"),
            };
            turn.server.attachments.stage(name, bytes).await?
        }
        _ => bail!("provide text and name, an environment path, or a file id"),
    };
    Ok(file)
}

async fn dispatch(
    turn: &Turn<'_>,
    features: &crate::features::Prepared,
    mcp: &mcp_tools::McpTurn,
    capabilities: &crate::composition::Capabilities,
    name: &str,
    args: &Value,
) -> Result<String> {
    match name {
        "time_now" => current_time(args, chrono::Utc::now()),
        n if n.starts_with("schedule_") => crate::scheduler::tools::call(turn, n, args).await,

        n if crate::features::Prepared::owns(n) => features.call(turn, n, args).await,
        "file_list" | "file_search" => {
            turn.server.attachments.browse(turn.conv.id, args, name == "file_search").await
        }
        "file_write" => Ok(turn.server.attachments.write_text(args).await?.to_string()),
        "file_edit" => Ok(turn.server.attachments.edit_text(args).await?.to_string()),
        "file_send" => send_files(turn, args).await,
        "file_copy" => {
            use base64::{Engine, engine::general_purpose::STANDARD};
            use unum_proto::envd::{Op, OpResult};
            let env = args["env"].as_str().context("missing environment")?;
            let a = turn.server.attachments.accessible(serde_json::from_value(args["id"].clone())?).await?;
            let path = args["path"].as_str().filter(|s| !s.is_empty()).context("missing destination path")?;
            let path = path.to_owned();
            let data = STANDARD.encode(turn.server.attachments.bytes(a.id).await?);
            match turn.hub.op(env, &Op::WriteBytes { path, data }).await? {
                OpResult::Ok { .. } => Ok(format!("Copied {} bytes", a.size)),
                OpResult::Err { message } => bail!("{message}"),
            }
        }
        "ask_user" => ask_user(turn, args).await,
        "request_credential" => request_credential(turn, args).await,
        n if mcp.local.contains_key(n) || mcp.routes.contains_key(n) => {
            let current = turn.current_policy().await?;
            let key = service_key(mcp, n);
            let decision = crate::policy::decide(&current, n, key.as_deref(), is_read(mcp, n), args);
            // Remembering a read may just have made it Auto. An Ask, on the
            // other hand, requires the exact policy used for authorization.
            anyhow::ensure!(
                decision == Decision::Auto || (decision == Decision::Ask && current == turn.policy),
                "MCP policy changed; start a new turn"
            );
            if let Some(route) = mcp.local.get(n) {
                route.call(turn.hub, args).await
            } else {
                mcp_tools::call(turn.mcp, turn.conv, mcp, n, args).await
            }
        }
        "mcp_add" => {
            if turn.store.mcp_access().await != unum_proto::mcp::McpAccess::Manage {
                bail!("MCP management disabled");
            }
            mcp_tools::call(turn.mcp, turn.conv, mcp, name, args).await
        }
        n if crate::devices::Devices::is_device_tool(n) => {
            turn.devices.call(n, args, &turn.current_policy().await?).await
        }
        n if crate::browser::is_browser_tool(n) => crate::browser::bounded::call(turn, n, args).await,
        n if skill_tools::is_skill_tool(n) => {
            let policy = turn.current_policy().await?;
            skill_tools::Permissions::new(&policy, turn.store.skill_access().await)
                .with_capabilities(capabilities)
                .call(turn.skills, n, args)
                .await
        }
        _ => environment_call(turn, mcp, name, args).await,
    }
}

pub(crate) fn current_time(args: &Value, now: chrono::DateTime<chrono::Utc>) -> Result<String> {
    #[derive(serde::Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Args {
        timezone: Option<String>,
    }
    let args: Args = serde_json::from_value(args.clone())?;
    let zone = args
        .timezone
        .as_deref()
        .unwrap_or("UTC")
        .parse::<chrono_tz::Tz>()
        .context("Expected an IANA time zone")?;
    Ok(json!({"utc":now.to_rfc3339(),"timezone":zone.name(),"local":now.with_timezone(&zone).to_rfc3339()})
        .to_string())
}

#[test]
fn time_is_explicit_and_zone_aware() {
    let now = "2026-01-01T20:00:00Z".parse().unwrap();
    let read = |args| serde_json::from_str::<Value>(&current_time(&args, now).unwrap()).unwrap();
    assert_eq!(read(json!({}))["timezone"], "UTC");
    assert_eq!(read(json!({"timezone":"Asia/Seoul"}))["local"], "2026-01-02T05:00:00+09:00");
    assert!(current_time(&json!({"timezone":"Not/AZone"}), now).is_err());
}

async fn environment_call(
    turn: &Turn<'_>,
    mcp: &mcp_tools::McpTurn,
    name: &str,
    args: &Value,
) -> Result<String> {
    use crate::projects::nested_instructions;
    let out = tools::call(turn, mcp, name, args).await?;
    if name == "env_exec"
        && let Some(project) = turn.project
        && args["env"] == project.env
        && let Some(cwd) = args.get("cwd").and_then(Value::as_str)
    {
        let nested = nested_instructions(turn.hub, project, cwd).await;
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
    if name == "file_send" {
        return "Share these files in this chat and the owner's Files library.".into();
    }
    if name == "goal_control" {
        return match args["action"].as_str() {
            Some("pause") => "Pause this goal and stop the current turn.",
            Some("resume") => "Resume this goal and continue working automatically.",
            Some("edit") if args["resume"] == true => {
                "Replace this goal's objective and continue working automatically."
            }
            Some("edit") => "Replace this goal's objective.",
            _ => "Remove this goal and stop any active goal work.",
        }
        .into();
    }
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
    let request = questions::request(args)?;
    let answer = turn.conv.ask(request.clone()).await;
    questions::result(&request, answer)
}

#[test]
fn credential_form_checks_scope_before_asking() {
    let request = |kind: &str, origin: &str| {
        credential_request(&json!({"kind": kind, "name": "Mail", "origins": [origin]}))
    };
    for kind in ["login", "api_token"] {
        let (_, form) = request(kind, "tls://Mail.Example:993").unwrap();
        assert!(
            matches!(form, RequestKind::Credential { origins, sign_in: false, .. } if origins == ["tls://mail.example:993"])
        );
        assert!(request(kind, "tls://mail.example").is_err());
    }
    for kind in ["oauth", "browser_state"] {
        assert!(request(kind, "tls://mail.example:993").is_err());
    }
}

#[test]
fn credential_hints_are_optional_ordered_and_validated() {
    let spec = user_tools().into_iter().find(|t| t.function.name == "request_credential").unwrap();
    assert_eq!(spec.function.parameters["required"], json!(["name", "kind"]));
    let mut args = json!({"kind":"api_token", "name":"Mail"});
    let form = |args: &Value| {
        let (_, RequestKind::Credential { origins, .. }) = credential_request(args).unwrap() else {
            unreachable!()
        };
        origins
    };
    assert!(spec.function.parameters["properties"].get("origin").is_none());
    assert!(form(&args).is_empty());
    args["origin"] = json!("https://old.example");
    assert!(credential_request(&args).is_err());
    args["origins"] = json!(["https://mail.example"]);
    assert!(credential_request(&args).is_err());
    args["origin"] = Value::Null;
    assert!(credential_request(&args).is_err());
    args.as_object_mut().unwrap().remove("origin");
    args["origins"] = json!([]);
    assert!(form(&args).is_empty());
    args["origins"] = json!(["https://Mail.Example/path", "tls://Mail.Example:993", "https://mail.example"]);
    assert_eq!(form(&args), ["https://mail.example", "tls://mail.example:993"]);
    args["origins"] = json!(["https://mail.example", "tls://mail.example"]);
    assert!(credential_request(&args).is_err());
}

fn credential_request(args: &Value) -> Result<(String, RequestKind)> {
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
        #[serde(default)]
        origins: Vec<String>,
        kind: SecretKind,
        #[serde(default)]
        fields: Vec<F>,
    }
    if args.get("origin").is_some() {
        bail!("origin is not supported; use origins instead");
    }
    let a: A = serde_json::from_value(args.clone()).context("invalid arguments")?;
    if !matches!(a.kind, SecretKind::Login | SecretKind::ApiToken) {
        bail!("only login and api_token credentials can be requested");
    }
    let mut origins = Vec::new();
    for hint in a.origins {
        let canonical = vault::credential_origin(a.kind, &hint)
            .context("expected an http(s) URL or explicit tls://hostname:port")?;
        if !origins.contains(&canonical) {
            origins.push(canonical);
        }
    }
    let field = |name: &str, label: &str, secret: bool, optional: bool| CredentialField {
        name: name.into(),
        label: label.into(),
        secret,
        optional,
    };
    let fields = if a.kind == SecretKind::Login || a.fields.is_empty() {
        match a.kind {
            SecretKind::Login => vec![
                field("username", "Username or email", false, false),
                field("password", "Password", true, false),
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
        origins,
        fields,
        sign_in: false,
        secret_kind: a.kind,
    };
    Ok((a.name, request))
}

async fn request_credential(turn: &Turn<'_>, args: &Value) -> Result<String> {
    let (name, request) = credential_request(args)?;
    match turn.conv.ask(request).await {
        Some(Answer::Stored(id)) => Ok(format!(
            "The user stored the credential for {} in Vault as secret {id}. You cannot read it; pass this id to tools that use it.",
            name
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

#[test]
fn sql_commit_uncertainty_is_not_retryable() {
    let error = unum_proto::runtime::RuntimeFault {
        code: "SQL_COMMIT_UNKNOWN".into(),
        actual: None,
        limit: None,
        unit: None,
    };
    let (_, raw) = tool_failure(Uuid::new_v4(), &error.into());
    let detail: serde_json::Value = serde_json::from_str(&raw.unwrap()).unwrap();
    assert_eq!(detail["outcome"], "unknown");
    assert_eq!(detail["retryable"], false);
    assert_eq!(detail["stage"], "commit");
}
