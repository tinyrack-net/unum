//! Structured delegation: all child futures are owned by one parent tool call.
use crate::{
    agent::{self, Outcome, Turn},
    chat::{Conversation, now},
    llm::{FunctionSpec, ToolSpec},
    mcp_tools::McpTurn,
    policy::{self, Decision},
};
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    sync::{
        Mutex,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio::sync::{Notify, watch};
use unum_proto::{
    features::SubagentSettings,
    subagents::{Batch, Run, Status, Step, Task},
};
use uuid::Uuid;

pub fn spec(s: &SubagentSettings) -> ToolSpec {
    ToolSpec {
        kind: "function",
        function: FunctionSpec {
            name: "subagent_run".into(),
            description: "Delegate independent tasks and wait for their reports.".into(),
            parameters: json!({"type":"object","required":["tasks"],"properties":{"tasks":{"type":"array","minItems":1,"maxItems":s.max_runs_per_turn,"items":{"type":"object","required":["title","task"],"properties":{"title":{"type":"string","maxLength":160},"task":{"type":"string","maxLength":16384}}}}}}),
        },
    }
}

struct Entry {
    cancel: watch::Sender<bool>,
    running: bool,
}
#[derive(Default)]
pub struct Coordinator {
    jobs: Mutex<HashMap<Uuid, Entry>>,
    changed: Notify,
}
impl Coordinator {
    pub fn refresh(&self, s: &SubagentSettings) {
        for job in self.jobs.lock().unwrap().values() {
            if !s.enabled {
                job.cancel.send_replace(true);
            }
        }
        self.changed.notify_waiters();
    }
    pub fn cancel(&self, id: Uuid) -> bool {
        let jobs = self.jobs.lock().unwrap();
        let Some(job) = jobs.get(&id) else { return false };
        job.cancel.send_replace(true);
        true
    }
    async fn acquire(&self, turn: &Turn<'_>, id: Uuid) -> Result<()> {
        loop {
            let notified = self.changed.notified();
            let s = turn.store.features().await?.subagents;
            ensure!(s.enabled, "Subagents disabled");
            {
                let mut jobs = self.jobs.lock().unwrap();
                if jobs.values().filter(|j| j.running).count() < s.max_concurrent as usize {
                    let j = jobs.get_mut(&id).context("Task cancelled")?;
                    j.running = true;
                    return Ok(());
                }
            }
            notified.await;
        }
    }
}

pub struct Worker<'a> {
    pub parent: &'a Conversation,
    coordinator: &'a Coordinator,
    id: Uuid,
    task: Task,
    dirty: &'a AtomicBool,
}
impl Drop for Worker<'_> {
    fn drop(&mut self) {
        self.coordinator.jobs.lock().unwrap().remove(&self.id);
        self.coordinator.changed.notify_waiters();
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
    pub fn task(&self) -> String {
        self.task.task.clone()
    }
    pub async fn recheck(&self, turn: &Turn<'_>, name: &str, mcp: &McpTurn) -> Result<()> {
        let s = turn.store.features().await?.subagents;
        ensure!(s.enabled && name != "subagent_run", "Agent access revoked");
        let p = turn.store.policy().await?;
        let key = agent::service_key(mcp, name);
        ensure!(
            policy::decide(&p, name, key.as_deref(), agent::is_read(mcp, name), false, &Value::Null)
                != Decision::Deny
                && policy::decide(&p, "subagent_run", None, false, false, &Value::Null) != Decision::Deny,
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
    async fn execute(&self, parent: &agent::Runner<'_>) -> Result<Outcome> {
        self.coordinator.acquire(parent.turn, self.id).await?;
        self.update(|r| r.status = Status::Running);
        agent::run_child(parent, self).await
    }
}

fn validate(tasks: &[Task], s: &SubagentSettings, remaining: u32) -> Result<()> {
    ensure!(
        s.enabled && !tasks.is_empty() && tasks.len() <= remaining as usize,
        "Delegation disabled or task limit exceeded"
    );
    for t in tasks {
        ensure!(
            !t.title.trim().is_empty()
                && t.title.chars().count() <= 160
                && !t.task.trim().is_empty()
                && t.task.len() <= 16384,
            "Invalid task or title"
        );
        ensure!(t.agent == "general", "Unknown or disabled agent");
    }
    Ok(())
}

pub(crate) async fn batch(
    parent: &agent::Runner<'_>,
    prepared: &SubagentSettings,
    batch: Uuid,
    args: &Value,
    remaining: &mut u32,
) -> Result<String> {
    let turn = parent.turn;
    let Batch { tasks } = serde_json::from_value(args.clone())?;
    validate(&tasks, prepared, *remaining)?;
    let current = turn.store.features().await?.subagents;
    ensure!(&current == prepared, "Subagent settings changed; start a new turn");
    *remaining -= tasks.len() as u32;
    let coordinator = &turn.store.subagents;
    let dirty = AtomicBool::new(false);
    let mut runs = Vec::with_capacity(tasks.len());
    let workers: Vec<_> = tasks
        .into_iter()
        .map(|task| {
            let id = Uuid::new_v4();
            let (cancel, rx) = watch::channel(false);
            coordinator.jobs.lock().unwrap().insert(id, Entry { cancel, running: false });
            let run = Run {
                id,
                batch,
                task: task.clone(),
                model: turn.llm.model.clone(),
                status: Status::Queued,
                steps: 0,
                usage: Default::default(),
                started_at: now(),
                finished_at: None,
                response: String::new(),
                result: None,
                activity: vec![],
            };
            runs.push(run);
            (Worker { parent: turn.conv, coordinator, id, task, dirty: &dirty }, rx)
        })
        .collect();
    turn.conv.register_runs(runs);
    turn.conv.persist_logged().await;
    let jobs = futures::future::join_all(workers.into_iter().map(|(worker, mut cancel)| async move {
        let (status, result) = tokio::select! {
            biased;
            _ = agent::stopped(&mut cancel) => (Status::Cancelled, String::new()),
            res = worker.execute(parent) => match res {
                Ok(Outcome::Cancelled) => (Status::Cancelled, String::new()),
                Ok(Outcome::Completed(s)) if s.trim_start().starts_with("BLOCKED:") => (Status::Blocked, s),
                Ok(Outcome::Completed(s)) => (Status::Completed, s),
                Err(e) => (Status::Failed, e.to_string()),
            }
        };
        let summary = clipped(&result, 12000);
        let mut steps = 0;
        worker.update(|r| {
            steps = r.steps;
            r.status = status;
            r.finished_at = Some(now());
            r.result = Some(summary.clone());
        });
        let value = json!({"agent":worker.task.agent,"title":worker.task.title,"status":status,"steps":steps,"summary":summary});
        drop(worker);
        turn.conv.persist_logged().await;
        value
    }));
    // Checkpoint partial output on long generations without blocking worker polling
    // or leaving a detached writer behind when the parent is cancelled.
    let checkpoint = async {
        loop {
            tokio::time::sleep(std::time::Duration::from_secs(3)).await;
            if dirty.swap(false, Ordering::Relaxed) {
                turn.conv.persist_logged().await;
            }
        }
    };
    let results = tokio::select! {
        results = jobs => results,
        _ = checkpoint => unreachable!(),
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
        let db = Db::connect("sqlite::memory:").await?;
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
        parent.update_run(sibling.id, false, |r| {
            r.status = Status::Completed;
            r.result = Some("finished".into());
        });
        parent.persist_logged().await;
        for _ in 0..2 {
            let restored = Conversations::load(db.clone()).await?;
            assert_eq!(restored.list().await?.len(), 1);
            let conv = restored.get(parent.id).await?.unwrap();
            let (interrupted, _) = conv.inspect_run(run.id).unwrap();
            assert_eq!(interrupted.response, detail.response);
            assert_eq!(interrupted.activity.len(), 1);
            let (completed, _) = conv.inspect_run(sibling.id).unwrap();
            assert_eq!(completed.result.as_deref(), Some("finished"));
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
    fn validate_whole_batch_before_spending_budget() {
        let mut s = SubagentSettings::default();
        let task: Task = serde_json::from_value(json!({"title":"test","task":"inspect"})).unwrap();
        let tasks = [task.clone(), task];
        assert!(s.enabled);
        assert!(validate(&tasks, &s, 1).is_err());
        assert!(validate(&tasks, &s, 2).is_ok());
        s.enabled = false;
        assert!(validate(&tasks, &s, 2).is_err());
    }
}
