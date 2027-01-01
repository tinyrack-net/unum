//! Synchronous batches belong to a tool call. Background workers belong to the conversation.
mod read;
pub(crate) use read::read;
mod resume;
use crate::chat::TurnDeps;
use crate::{
    agent::{self, Outcome, Turn},
    chat::{Conversation, now},
    llm::{FunctionSpec, ToolSpec},
    mcp_tools::McpTurn,
    policy::{self, Decision},
};
use anyhow::{Context, Result, ensure};
pub(crate) use resume::resume;
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio::sync::watch;
use unum_proto::agents::{AgentProfile, AgentProfiles};
use unum_proto::subagents::{Batch, Run, Status, Step, Task, TaskRequest};
use uuid::Uuid;

pub(crate) fn tools(profiles: &AgentProfiles, background: bool) -> Vec<ToolSpec> {
    if profiles.agents.iter().any(|a| a.allow_subagent) {
        specs()
    } else if background {
        controls().into_iter().filter(|t| t.function.name != "subagent_resume").collect()
    } else {
        Vec::new()
    }
}

/// Everything the main agent can use when a delegation target exists.
pub(crate) fn specs() -> Vec<ToolSpec> {
    [spec(), spawn_spec()].into_iter().chain(controls()).collect()
}

/// Only for background workers.
pub(crate) fn notify_spec() -> ToolSpec {
    agent::spec(
        "subagent_notify",
        "Send an intermediate report to your parent without ending this background task. This does not request user approval.",
        json!({"type":"object","required":["message"],"additionalProperties":false,"properties":{"message":{"type":"string"}}}),
    )
}

pub fn spec() -> ToolSpec {
    ToolSpec {
        kind: "function",
        function: FunctionSpec {
            name: "subagent_run".into(),
            description: "Delegate independent tasks and wait for their reports.".into(),
            parameters: json!({"type":"object","required":["tasks"],"properties":{"tasks":{"type":"array","minItems":1,"items":{"type":"object","required":["title","task"],"properties":{"agent":{"type":"string","description":"Optional eligible agent name or UUID. Omission selects the default profile if eligible, otherwise the sole eligible profile. With multiple alternatives specify an agent."},"title":{"type":"string","maxLength":160},"task":{"type":"string"}}}}}}),
        },
    }
}

pub fn spawn_spec() -> ToolSpec {
    let mut tool = spec();
    tool.function.name = "subagent_spawn".into();
    tool.function.description = "Start background tasks in this conversation. Returns runs with IDs immediately; reports are delivered automatically, including after this turn ends.".into();
    tool
}

pub(crate) fn is_control(name: &str) -> bool {
    matches!(
        name,
        "subagent_list"
            | "subagent_wait"
            | "subagent_cancel"
            | "subagent_read"
            | "subagent_send"
            | "subagent_resume"
    )
}

pub(crate) fn is_tool(name: &str) -> bool {
    matches!(name, "subagent_run" | "subagent_spawn" | "subagent_notify") || is_control(name)
}

pub(crate) const MAX_IDS: usize = 16;
pub(crate) const MAX_TIMEOUT_MS: u64 = 120_000;

pub(crate) fn controls() -> [ToolSpec; 6] {
    let ids = json!({"type":"array","minItems":1,"maxItems":MAX_IDS,"uniqueItems":true,"items":{"type":"string","format":"uuid"}});
    let id = json!({"type":"string","format":"uuid"});
    [
        agent::spec(
            "subagent_read",
            "Read a saved final report in this conversation. Offset (zero-based) and page size count Unicode characters. Follow next_offset until null.",
            json!({"type":"object","required":["id"],"additionalProperties":false,"properties":{"id":id,"offset":{"type":"integer","minimum":0},"limit":{"type":"integer","minimum":1,"maximum":32768,"default":4096}}}),
        ),
        agent::spec(
            "subagent_send",
            "Queue a message for a live background worker in this conversation at its next model step. Does not interrupt tools or grant approval.",
            json!({"type":"object","required":["id","message"],"additionalProperties":false,"properties":{"id":id,"message":{"type":"string"}}}),
        ),
        agent::spec(
            "subagent_resume",
            "Start a new background run of a finished worker with a follow-up task. Reuses available history or saved task and report. Does not restore approvals.",
            json!({"type":"object","required":["id","task"],"additionalProperties":false,"properties":{"id":id,"task":{"type":"string"}}}),
        ),
        agent::spec(
            "subagent_list",
            "List live and recent runs, or pass targets:true for available delegation profiles (metadata only).",
            json!({"type":"object","properties":{"targets":{"type":"boolean","enum":[true]}},"additionalProperties":false}),
        ),
        agent::spec(
            "subagent_wait",
            "Wait for any or all selected background runs in this conversation. Returns statuses and only previously undelivered reports. Timeout (default 30000 ms) or steering ends the wait without stopping workers.",
            json!({"type":"object","required":["ids","mode"],"additionalProperties":false,"properties":{"ids":ids,"mode":{"type":"string","enum":["any","all"]},"timeout_ms":{"type":"integer","minimum":0,"maximum":MAX_TIMEOUT_MS}}}),
        ),
        agent::spec(
            "subagent_cancel",
            "Request cancellation of live background runs in this conversation. Does not undo actions.",
            json!({"type":"object","required":["ids"],"additionalProperties":false,"properties":{"ids":ids}}),
        ),
    ]
}

type Jobs = HashMap<(Uuid, Uuid), watch::Sender<bool>>;

pub struct Coordinator {
    owner: Uuid,
    jobs: Arc<Mutex<Jobs>>,
    histories: Arc<Mutex<resume::Histories>>,
}
impl Default for Coordinator {
    fn default() -> Self {
        Self { owner: crate::PRIMARY, jobs: Default::default(), histories: Default::default() }
    }
}
impl Coordinator {
    pub(crate) fn scoped(&self, owner: Uuid) -> Self {
        Self { owner, jobs: self.jobs.clone(), histories: self.histories.clone() }
    }
    pub(crate) fn register(&self, id: Uuid, cancel: watch::Sender<bool>) {
        self.jobs.lock().unwrap().insert((self.owner, id), cancel);
    }
    pub fn cancel(&self, id: Uuid) -> bool {
        let jobs = self.jobs.lock().unwrap();
        let Some(cancel) = jobs.get(&(self.owner, id)) else { return false };
        cancel.send_replace(true);
        true
    }
}

#[test]
fn coordinator_isolates_matching_run_ids() {
    let a = Coordinator::default();
    let b = a.scoped(Uuid::new_v4());
    let id = Uuid::new_v4();
    let (tx, rx) = watch::channel(false);
    a.register(id, tx);
    assert!(!b.cancel(id));
    let (tx, other) = watch::channel(false);
    b.register(id, tx);
    assert!(b.cancel(id) && *other.borrow() && !*rx.borrow());
    assert!(a.cancel(id) && *rx.borrow());
}

pub struct Worker<'a> {
    pub parent: &'a Conversation,
    coordinator: &'a Coordinator,
    id: Uuid,
    task: Task,
    dirty: &'a AtomicBool,
    pub(crate) background: bool,
    resumed: bool,
}
impl Drop for Worker<'_> {
    fn drop(&mut self) {
        self.coordinator.jobs.lock().unwrap().remove(&(self.coordinator.owner, self.id));
        self.update(|run| {
            run.status = Status::Cancelled;
            run.finished_at = Some(now());
        });
    }
}
fn clipped(s: &str, n: usize) -> String {
    if s.len() <= n { s.into() } else { format!("{}…", &s[..s.floor_char_boundary(n)]) }
}
impl Worker<'_> {
    #[cfg(test)]
    pub(crate) fn test_worker<'a>(
        parent: &'a Conversation,
        coordinator: &'a Coordinator,
        dirty: &'a AtomicBool,
    ) -> Worker<'a> {
        Worker {
            parent,
            coordinator,
            id: Uuid::new_v4(),
            task: Task { agent: "Worker".into(), title: "Report".into(), task: "inspect".into() },
            dirty,
            background: true,
            resumed: false,
        }
    }
    pub(crate) fn id(&self) -> Uuid {
        self.id
    }
    pub fn task(&self) -> String {
        self.task.task.clone()
    }
    pub async fn recheck(&self, turn: &Turn<'_>, name: &str, mcp: &McpTurn) -> Result<()> {
        // Delegated tasks never change the user's instructions; only the main agent may, with review.
        ensure!(
            (!is_tool(name) || (self.background && name == "subagent_notify"))
                && !matches!(name, "agent_read" | "instructions_write"),
            "Agent access revoked"
        );
        let p = turn.current_policy().await?;
        if name == "file_send" {
            ensure!(turn.capsule.is_none() && p == turn.policy, "File delivery permissions changed");
        }
        // The parent authorized the handoff. A worker that itself forbids
        // delegation may still do its own work.
        let mut owner = turn.store.policy().await?;
        let profiles = turn.store.agent_profiles().await?;
        let parent =
            profiles.agents.iter().find(|a| Some(a.id) == p.delegated_by).context("Parent agent removed")?;
        policy::apply_agent(&mut owner, &parent.permissions);
        let key = agent::service_key(mcp, name);
        ensure!(
            policy::decide(&p, name, key.as_deref(), agent::is_read(mcp, name), &Value::Null)
                != Decision::Deny
                && policy::decide(
                    &owner,
                    if self.resumed {
                        "subagent_resume"
                    } else if self.background {
                        "subagent_spawn"
                    } else {
                        "subagent_run"
                    },
                    None,
                    false,
                    &Value::Null
                ) != Decision::Deny,
            "Tool access revoked"
        );
        if let Some((server, tool)) = mcp.routes.get(name) {
            let live = turn.mcp.get(server.id).await?.context("Service removed")?;
            ensure!(
                live.enabled
                    && live.status == unum_proto::mcp::McpStatus::Connected
                    && live.url == server.url
                    && live.name == server.name
                    && live.secret_id == server.secret_id
                    && live.tools.iter().any(|t| t.name == *tool && t.read_only == agent::is_read(mcp, name)),
                "Service changed; start a new turn"
            );
        }
        self.update(|r| r.status = Status::Running);
        Ok(())
    }
    pub fn usage(&self, usage: unum_proto::subagents::TokenUsage) {
        self.update(|r| r.usage = usage);
    }
    fn update(&self, f: impl FnOnce(&mut Run)) {
        self.parent.update_run(self.id, false, f);
        self.dirty.store(true, Ordering::Relaxed);
    }
    pub fn text(&self, text: &str, first: bool) {
        if text.is_empty() {
            return;
        }
        self.parent.update_run(self.id, true, |r| {
            const LIMIT: usize = 128 * 1024;
            if r.response.len() >= LIMIT {
                return;
            }
            if first && !r.response.is_empty() {
                r.response.push_str("\n\n");
            }
            let remaining = LIMIT.saturating_sub(r.response.len());
            if text.len() > remaining {
                r.response.push_str(&text[..text.floor_char_boundary(remaining)]);
                r.response.push('…');
            } else {
                r.response.push_str(text);
            }
        });
        self.dirty.store(true, Ordering::Relaxed);
    }
    pub fn step(&self, n: u32) {
        self.update(|r| r.steps = n);
    }
    pub fn tool(&self, name: &str, args: &Value) {
        self.update(|r| {
            if r.activity.len() == 40 {
                r.activity.remove(0);
            }
            r.activity.push(Step {
                response_offset: r.response.encode_utf16().count(),
                tool: clipped(name, 128),
                arguments: if args.to_string().len() > 2048 {
                    json!("[large arguments omitted]")
                } else {
                    args.clone()
                },
                ok: None,
                output: None,
            });
        });
    }
    pub fn output(&self, ok: bool, out: &str) {
        self.update(|r| {
            r.status = Status::Running;
            if let Some(a) = r.activity.iter_mut().rev().find(|a| a.ok.is_none()) {
                a.ok = Some(ok);
                a.output = Some(clipped(out, 2048));
            }
        });
    }
    pub fn waiting(&self, summary: &str) -> String {
        self.update(|r| r.status = Status::WaitingForApproval);
        format!("{} — {summary}", self.task.title)
    }
}

pub(crate) fn directory(profiles: &AgentProfiles) -> String {
    let agents: Vec<_> = profiles
        .agents
        .iter()
        .filter(|a| a.allow_subagent)
        .map(|a| json!({"id":a.id,"name":a.name,"description":a.description}))
        .collect();
    json!({"targets":agents}).to_string()
}

fn select<'a>(profiles: &'a AgentProfiles, selector: Option<&str>) -> Result<&'a AgentProfile> {
    let mut eligible = profiles.agents.iter().filter(|a| a.allow_subagent);
    let Some(selector) = selector else {
        if let Some(default) = eligible.clone().find(|a| a.id == profiles.default_id) {
            return Ok(default);
        }
        let only = eligible.next().context("No eligible delegated agent")?;
        ensure!(eligible.next().is_none(), "Multiple eligible agents; specify agent by name or UUID");
        return Ok(only);
    };
    let id = Uuid::parse_str(selector).ok();
    let mut candidates = eligible.filter(|a| id.map_or(a.name == selector, |id| a.id == id));
    let agent = candidates.next().context("Unknown or unavailable delegated agent")?;
    ensure!(candidates.next().is_none(), "Ambiguous agent name; use UUID");
    Ok(agent)
}

pub(crate) struct Target {
    pub(crate) profile: AgentProfile,
    /// Resolved with the profile: global or the agent's own.
    pub(crate) instructions: unum_proto::instructions::Instructions,
    pub(crate) llm: crate::llm::LlmClient,
    previous: Option<resume::Previous>,
}

/// Resolve all selectors and models before registering or starting any job.
async fn plan(turn: &Turn<'_>, args: &Value) -> Result<Vec<(Task, Target)>> {
    ensure!(turn.store.subagents.owner == turn.store.db.owner, "Invalid subagent scope");
    ensure!(turn.policy.delegated_by.is_none() && !turn.conv.unattended(), "Delegation unavailable");
    let Batch { tasks } = serde_json::from_value(args.clone())?;
    validate(&tasks)?;
    let profiles = turn.store.agent_profiles().await?;
    let mut jobs = Vec::with_capacity(tasks.len());
    for request in tasks {
        let profile = select(&profiles, request.agent.as_deref())?.clone();
        let task = Task { agent: profile.name.clone(), title: request.title, task: request.task };
        let llm = crate::api::profile_llm(turn.server, &profile, turn.conv.id).await?;
        let instructions = profiles.instructions(&profile);
        jobs.push((task, Target { profile, instructions, llm, previous: None }));
    }
    Ok(jobs)
}

fn validate(tasks: &[TaskRequest]) -> Result<()> {
    ensure!(!tasks.is_empty(), "Expected at least one task");
    for t in tasks {
        ensure!(
            !t.title.trim().is_empty() && t.title.chars().count() <= 160 && !t.task.trim().is_empty(),
            "Invalid task or title"
        );
    }
    Ok(())
}

fn new_run(id: Uuid, batch: Uuid, task: Task, target: &Target) -> Run {
    Run {
        id,
        batch,
        task,
        agent_id: Some(target.profile.id),
        model: target.llm.model.clone(),
        status: Status::Running,
        steps: 0,
        usage: Default::default(),
        started_at: now(),
        finished_at: None,
        response: String::new(),
        result: None,
        activity: vec![],
    }
}

async fn execute(
    worker: &Worker<'_>,
    cancel: &mut watch::Receiver<bool>,
    job: impl Future<Output = Result<Outcome>>,
) -> Value {
    let (status, summary) = tokio::select! {
        biased;
        _ = agent::stopped(cancel) => (Status::Cancelled, String::new()),
        res = job => match res {
            Ok(Outcome::Cancelled) => (Status::Cancelled, String::new()),
            Ok(Outcome::Completed(s)) if s.trim_start().starts_with("BLOCKED:") => (Status::Blocked, s),
            Ok(Outcome::Completed(s)) => (Status::Completed, s),
            Err(e) => (Status::Failed, e.to_string()),
        }
    };
    let mut steps = 0;
    worker.update(|r| {
        steps = r.steps;
        r.status = status;
        r.finished_at = Some(now());
        r.result = Some(summary.clone());
    });
    json!({"id":worker.id,"agent":worker.task.agent,"title":worker.task.title,"status":status,"steps":steps,"summary":summary})
}

pub(crate) async fn spawn(parent: &agent::Runner<'_>, batch: Uuid, args: &Value) -> Result<String> {
    let turn = parent.turn;
    let tasks = plan(turn, args).await?;
    start_background(turn, batch, tasks).await
}

async fn start_background(turn: &Turn<'_>, batch: Uuid, tasks: Vec<(Task, Target)>) -> Result<String> {
    let app = turn.server.clone();
    let conv = app.conversations.current(turn.conv.id).context("Conversation unavailable")?;
    ensure!(std::ptr::eq(&*conv, turn.conv) && !turn.conv.unattended(), "Delegation unavailable");
    let mut deps = crate::api::turn_deps(&app, &conv, turn.llm.clone(), Some(turn.agent_id)).await?;
    deps.session = turn.session;
    deps.agent_id = turn.agent_id;
    deps.policy = turn.current_policy().await?;
    if tasks.iter().any(|(_, target)| target.previous.is_some()) {
        resume::check_policy(&deps.policy)?;
    }
    deps.instructions = Default::default();
    // Workers belong to this turn, even if the texts were saved since it began.
    deps.prompts = turn.prompts.clone();
    let (runs, targets): (Vec<_>, Vec<_>) = tasks
        .into_iter()
        .map(|(task, target)| {
            let run = new_run(Uuid::new_v4(), batch, task, &target);
            (run, target)
        })
        .unzip();
    let receipt: Vec<_> = runs
        .iter()
        .map(|r| json!({"id":r.id,"agent":r.task.agent,"title":r.task.title,"status":r.status}))
        .collect();
    ensure!(app.is_active(), "Account disabled");
    let jobs = conv.register_background(runs, &turn.store.subagents)?;
    // Registration and handing off ownership have no intervening cancellation point.
    launch(conv, deps, jobs, targets);
    Ok(json!({"batch":batch,"runs":receipt}).to_string())
}

pub(crate) type Job = (Uuid, Task, watch::Receiver<bool>);

// Keep the recursive agent future behind a non-async task boundary. Never start
// a child (including a possible write) until its run record is durable.
fn launch(conv: Arc<Conversation>, deps: TurnDeps, jobs: Vec<Job>, targets: Vec<Target>) {
    tokio::spawn(async move {
        let dirty = AtomicBool::new(false);
        let saved = conv.persist().await.is_ok();
        let turn = deps.turn(&conv);
        let jobs = futures::future::join_all(jobs.into_iter().zip(targets).map(
            |((id, task, mut cancel), target)| {
                let worker = Worker {
                    parent: &conv,
                    coordinator: &deps.store.subagents,
                    id,
                    task,
                    dirty: &dirty,
                    background: true,
                    resumed: target.previous.is_some(),
                };
                let (conv, app, turn) = (&conv, &deps.server, &turn);
                async move {
                    execute(&worker, &mut cancel, async {
                        ensure!(saved, "Could not save background run");
                        Box::pin(agent::run_child(turn, &worker, &target)).await
                    })
                    .await;
                    drop(worker);
                    conv.persist_logged().await;
                    conv.wake_queue(app);
                }
            },
        ));
        tokio::select! { _ = jobs => (), _ = checkpoint(&conv, &dirty) => unreachable!() }
    });
}

async fn checkpoint(conv: &Conversation, dirty: &AtomicBool) {
    loop {
        tokio::time::sleep(std::time::Duration::from_secs(3)).await;
        if dirty.swap(false, Ordering::Relaxed) {
            conv.persist_logged().await;
        }
    }
}

pub(crate) async fn batch(parent: &agent::Runner<'_>, batch: Uuid, args: &Value) -> Result<String> {
    let turn = parent.turn;
    let tasks = plan(turn, args).await?;
    ensure!(turn.server.is_active(), "Account disabled");
    let coordinator = &turn.store.subagents;
    let dirty = AtomicBool::new(false);
    let mut runs = Vec::with_capacity(tasks.len());
    let workers: Vec<_> = tasks
        .into_iter()
        .map(|(task, target)| {
            let id = Uuid::new_v4();
            let (cancel, rx) = watch::channel(false);
            coordinator.register(id, cancel);
            let run = new_run(id, batch, task.clone(), &target);
            runs.push(run);
            (
                Worker {
                    parent: turn.conv,
                    coordinator,
                    id,
                    task,
                    dirty: &dirty,
                    background: false,
                    resumed: false,
                },
                rx,
                target,
            )
        })
        .collect();
    turn.conv.register_runs(runs);
    turn.conv.persist_logged().await;
    let jobs =
        futures::future::join_all(workers.into_iter().map(|(worker, mut cancel, target)| async move {
            let value =
                execute(&worker, &mut cancel, Box::pin(agent::run_child(turn, &worker, &target))).await;
            drop(worker);
            turn.conv.persist_logged().await;
            value
        }));
    // Checkpoint partial output on long generations without blocking worker polling
    // or leaving a detached writer behind when the parent is cancelled.
    let results = tokio::select! {
        results = jobs => results,
        _ = checkpoint(turn.conv, &dirty) => unreachable!(),
    };
    Ok(json!({"results":results}).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn child_history_is_private_and_restart_interrupts_unfinished_work() -> Result<()> {
        use crate::{chat::Conversations, db::Db, llm::Message};
        use unum_proto::client::TranscriptItem;
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let conversations = Conversations::load(db.clone()).await?;
        let parent = conversations.create("parent", None).await?;
        let child = parent.child("delegated task".into());
        child.commit_reply(&Message::assistant("private report")).await?;
        assert_eq!(child.active_history().2.len(), 2);
        assert!(parent.active_history().2.is_empty());
        let batch = Uuid::new_v4();
        let reply: Message = serde_json::from_value(
            json!({"role":"assistant","tool_calls":[{"id":"delegate","type":"function","function":{"name":"subagent_run","arguments":"{}"}}]}),
        )?;
        parent.commit_reply(&reply).await?;
        parent.tool_started(batch, "subagent_run", &json!({}));
        let run = Run {
            id: Uuid::new_v4(),
            batch,
            agent_id: Some(Uuid::new_v4()),
            task: Task { agent: "explorer".into(), title: "test".into(), task: "inspect".into() },
            model: "mock".into(),
            status: Status::Running,
            steps: 1,
            usage: Default::default(),
            started_at: now(),
            finished_at: None,
            response: String::new(),
            result: None,
            activity: vec![],
        };
        let sibling = Run { id: Uuid::new_v4(), ..run.clone() };
        let mut events = parent.open().events;
        parent.register_runs(vec![run.clone(), sibling.clone()]);
        use unum_proto::client::CoreToClient;
        let CoreToClient::SubagentBatch { runs } = events.try_recv()? else { panic!("expected batch") };
        assert_eq!(runs.iter().map(|r| r.id).collect::<Vec<_>>(), [run.id, sibling.id]);
        let coordinator = Coordinator::default();
        let dirty = AtomicBool::new(false);
        let worker = Worker {
            parent: &parent,
            coordinator: &coordinator,
            id: run.id,
            task: run.task.clone(),
            dirty: &dirty,
            background: false,
            resumed: false,
        };
        let (before, mut inspector) = parent.inspect_run(run.id).unwrap();
        assert!(before.response.is_empty());
        worker.text("안", true);
        worker.text("녕", false);
        assert!(inspector.has_changed()?);
        assert!(events.try_recv().is_err(), "no child deltas on the main channel");
        assert_eq!(parent.inspect_run(run.id).unwrap().0.response, "안녕");
        assert!(parent.inspect_run(sibling.id).unwrap().0.response.is_empty());
        worker.tool("read", &json!({"file":"test"}));
        worker.waiting("read");
        assert_eq!(parent.inspect_run(run.id).unwrap().0.status, Status::WaitingForApproval);
        worker.output(true, "tool output");
        worker.text("report", true);
        inspector.changed().await?;
        let (detail, _) = parent.inspect_run(run.id).unwrap();
        assert_eq!(detail.response, "안녕\n\nreport");
        assert_eq!(detail.activity[0].response_offset, 2);
        assert_eq!(detail.activity[0].output.as_deref(), Some("tool output"));
        let compact = detail.compact();
        assert!(compact.response.is_empty() && compact.task.task.is_empty() && compact.activity.is_empty());
        assert_eq!(serde_json::from_value::<Run>(serde_json::to_value(compact)?)?.response, "");
        let report = "결과".repeat(8000);
        let second = Worker {
            parent: &parent,
            coordinator: &coordinator,
            id: sibling.id,
            task: sibling.task.clone(),
            dirty: &dirty,
            background: false,
            resumed: false,
        };
        let (_tx, mut cancel) = watch::channel(false);
        let output = execute(&second, &mut cancel, async { Ok(Outcome::Completed(report.clone())) }).await;
        assert_eq!(output["id"], json!(sibling.id));
        assert_eq!(output["summary"], report);
        drop(second);
        parent.persist_logged().await;
        for _ in 0..2 {
            let restored = Conversations::load(db.clone()).await?;
            assert_eq!(restored.list().await?.len(), 2);
            let conv = restored.get(parent.id).await?.unwrap();
            let (interrupted, _) = conv.inspect_run(run.id).unwrap();
            assert_eq!(interrupted.response, detail.response);
            assert_eq!(interrupted.activity.len(), 1);
            let (completed, _) = conv.inspect_run(sibling.id).unwrap();
            assert_eq!(completed.result.as_deref(), Some(report.as_str()));
            assert_eq!(completed.status, Status::Completed);
            assert!(completed.compact().result.is_none());
            let history = conv.active_history().2;
            assert_eq!(history.len(), 2);
            assert_eq!(history[1].tool_call_id.as_deref(), Some("delegate"));
            assert!(
                conv.open().items.iter().any(|item| matches!(item, TranscriptItem::Subagent{run: restored} if restored.id == run.id && restored.status == Status::Interrupted))
            );
        }
        let (_, mut end) = parent.inspect_run(run.id).unwrap();
        drop(worker);
        end.changed().await?;
        let (cancelled, _) = parent.inspect_run(run.id).unwrap();
        assert_eq!(cancelled.status, Status::Cancelled);
        assert_eq!(cancelled.response, detail.response);
        Ok(())
    }

    #[test]
    fn only_eligible_profiles_are_named_or_advertised() {
        let id = Uuid::new_v4();
        let a = AgentProfile {
            id,
            name: "reviewer".into(),
            description: "Review code".into(),
            instructions: "private".into(),
            inherit_instructions: None,
            allow_subagent: true,
            enabled: false,
            agent_edit: false,
            model: None,
            permissions: Default::default(),
        };
        let hidden =
            AgentProfile { id: Uuid::new_v4(), name: "owner".into(), allow_subagent: false, ..a.clone() };
        let mut profiles = AgentProfiles {
            revision: 0,
            default_id: hidden.id,
            global_instructions: None,
            agents: vec![hidden, a.clone()],
        };
        assert_eq!(select(&profiles, Some("reviewer")).unwrap().id, id);
        assert_eq!(select(&profiles, Some(&id.to_string())).unwrap().id, id);
        assert!(select(&profiles, Some("owner")).is_err());
        assert!(select(&profiles, Some(&profiles.default_id.to_string())).is_err());
        assert!(select(&profiles, Some("general")).is_err());
        assert_eq!(select(&profiles, None).unwrap().id, id);
        assert!(select(&profiles, Some("")).is_err());
        assert_eq!(tools(&profiles, false).len(), 8);
        profiles.agents[1].allow_subagent = false;
        assert!(tools(&profiles, false).is_empty());
        let management = tools(&profiles, true);
        assert_eq!(management.len(), 5);
        assert!(management.iter().all(|s| is_control(&s.function.name)));
        assert!(select(&profiles, None).is_err());
        profiles.agents[1].allow_subagent = true;
        let prompt = directory(&profiles);
        assert!(prompt.contains("Review code") && !prompt.contains("owner") && !prompt.contains("private"));
        profiles.agents.push(AgentProfile { id: Uuid::new_v4(), ..a });
        assert!(select(&profiles, None).is_err());
        profiles.default_id = id;
        assert_eq!(select(&profiles, None).unwrap().id, id);
        assert!(select(&profiles, Some("reviewer")).is_err());
        assert_eq!(select(&profiles, Some(&id.to_string())).unwrap().id, id);
        for tool in [spec(), spawn_spec()] {
            let item = &tool.function.parameters["properties"]["tasks"]["items"];
            assert_eq!(item["properties"]["agent"]["type"], "string");
            assert_eq!(item["required"], json!(["title", "task"]));
        }
    }

    #[test]
    fn validate_all_tasks_without_a_batch_cap() {
        let task: TaskRequest = serde_json::from_value(json!({"title":"test","task":"inspect"})).unwrap();
        assert!(task.agent.is_none());
        assert!(
            serde_json::from_value::<TaskRequest>(json!({"agent":null,"title":"test","task":"inspect"}))
                .is_err()
        );
        let mut tasks = vec![task; 100];
        assert!(spec().function.parameters["properties"]["tasks"].get("maxItems").is_none());
        assert!(validate(&[]).is_err());
        assert!(validate(&tasks).is_ok());
        tasks.last_mut().unwrap().task = "한".repeat(20000);
        assert!(validate(&tasks).is_ok());
        assert!(
            spec().function.parameters["properties"]["tasks"]["items"]["properties"]["task"]
                .get("maxLength")
                .is_none()
        );
        tasks.last_mut().unwrap().task.clear();
        assert!(validate(&tasks).is_err());
    }
}
