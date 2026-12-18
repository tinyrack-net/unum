//! Structured delegation: all child futures are owned by one parent tool call.
use crate::{
    agent::{self, Outcome, Turn},
    chat::{Conversation, now},
    llm::{FunctionSpec, LlmClient, ToolSpec},
    mcp_tools::McpTurn,
    policy::{self, Decision},
};
use agent_proto::{
    features::SubagentSettings,
    subagents::{Batch, Definition, Run, Status, Step, Task},
};
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::{collections::HashMap, sync::Mutex, time::Duration};
use tokio::sync::{Notify, watch};
use uuid::Uuid;

pub fn spec(s: &SubagentSettings) -> ToolSpec {
    let choices: Vec<_> = s.agents.iter().filter(|a| a.enabled).map(|a| a.name.as_str()).collect();
    let roles = s
        .agents
        .iter()
        .filter(|a| a.enabled)
        .map(|a| {
            format!("{} ({}): {}", a.name, if a.read_only { "read only" } else { "standard" }, a.description)
        })
        .collect::<Vec<_>>()
        .join("\n");
    ToolSpec {
        kind: "function",
        function: FunctionSpec {
            name: "subagent_run",
            description: "Delegate independent tasks and wait for their reports.",
            parameters: json!({"type":"object","required":["tasks"],"properties":{"tasks":{"type":"array","minItems":1,"maxItems":s.max_runs_per_turn,"items":{"type":"object","required":["agent","title","task"],"properties":{"agent":{"type":"string","enum":choices,"description":roles},"title":{"type":"string","maxLength":160},"task":{"type":"string","maxLength":16384}}}}}}),
        },
    }
}

struct Entry {
    definition: Definition,
    cancel: watch::Sender<bool>,
    running: bool,
}
#[derive(Default)]
pub struct Coordinator {
    jobs: Mutex<HashMap<Uuid, Entry>>,
    changed: Notify,
    writer: tokio::sync::Mutex<()>,
}
impl Coordinator {
    pub fn refresh(&self, s: &SubagentSettings) {
        for job in self.jobs.lock().unwrap().values() {
            if !s.enabled || !s.agents.contains(&job.definition) {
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
                    ensure!(s.agents.contains(&j.definition), "Agent settings changed");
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
    pub definition: &'a Definition,
    coordinator: &'a Coordinator,
    run: Mutex<Run>,
}
impl Drop for Worker<'_> {
    fn drop(&mut self) {
        let run = self.run.get_mut().unwrap();
        self.coordinator.jobs.lock().unwrap().remove(&run.id);
        self.coordinator.changed.notify_waiters();
        if run.status.active() {
            run.status = Status::Cancelled;
            run.finished_at = Some(now());
            self.parent.publish_run(run);
        }
    }
}
fn clipped(s: &str, n: usize) -> String {
    if s.len() <= n { s.into() } else { format!("{}…", &s[..s.floor_char_boundary(n)]) }
}
fn allowed(read_only: bool, name: &str) -> bool {
    matches!(
        name,
        "env_read_file"
            | "env_list_dir"
            | "env_list"
            | "env_status"
            | "notes_read"
            | "notes_search"
            | "skill_read"
    ) || !read_only && matches!(name, "env_exec" | "env_write_file" | "notes_write")
}
impl Worker<'_> {
    pub fn task(&self) -> String {
        self.run.lock().unwrap().task.task.clone()
    }
    pub fn allowed(&self, name: &str, mcp: &McpTurn) -> bool {
        if let Some((server, _)) = mcp.routes.get(name) {
            return self.definition.mcp_servers.contains(&server.id)
                && (!self.definition.read_only || mcp.read_only.iter().any(|n| n == name));
        }
        allowed(self.definition.read_only, name)
            && (name != "skill_read" || !self.definition.skills.is_empty())
    }
    pub async fn recheck(&self, turn: &Turn<'_>, name: &str, mcp: &McpTurn) -> Result<()> {
        let s = turn.store.features().await?.subagents;
        ensure!(
            s.enabled && s.agents.contains(self.definition) && self.allowed(name, mcp),
            "Agent access revoked"
        );
        let p = turn.store.policy().await?;
        let key = agent::service_key(mcp, name);
        ensure!(
            policy::decide(&p, name, key.as_deref(), agent::is_read(mcp, name), false, &Value::Null)
                != Decision::Deny
                && policy::decide(&p, "subagent_run", None, false, false, &Value::Null) != Decision::Deny,
            "Tool access revoked"
        );
        self.update(|r| r.status = Status::Running);
        Ok(())
    }
    pub async fn service(&self, turn: &Turn<'_>, mcp: &McpTurn, name: &str, args: &Value) -> Result<String> {
        let (server, tool) = mcp.routes.get(name).context("Service unavailable")?;
        let live = turn.mcp.get(server.id).await?.context("Service removed")?;
        ensure!(
            live.enabled
                && live.status == agent_proto::mcp::McpStatus::Connected
                && live.url == server.url
                && live.name == server.name
                && live.secret_id == server.secret_id
                && live.tools.iter().any(|t| t.name == *tool && t.read_only == agent::is_read(mcp, name)),
            "Service changed; start a new turn"
        );
        // A child must never launch its own interactive elicitation or authentication flow.
        turn.mcp.call_tool(&live, tool, args.clone(), None).await
    }
    pub fn usage(&self, usage: agent_proto::subagents::TokenUsage) {
        self.update(|r| r.usage = usage);
    }
    fn update(&self, f: impl FnOnce(&mut Run)) {
        let mut r = self.run.lock().unwrap();
        f(&mut r);
        self.parent.publish_run(&r);
    }
    pub fn step(&self, n: usize) {
        self.update(|r| r.steps = n as u32);
    }
    pub fn tool(&self, name: &str, args: &Value) {
        self.update(|r| {
            if r.activity.len() == 40 {
                r.activity.remove(0);
            }
            r.activity.push(Step {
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
            if let Some(a) = r.activity.last_mut() {
                a.ok = Some(ok);
                a.output = Some(clipped(out, 2048));
            }
        });
    }
    pub fn waiting(&self, summary: &str) -> String {
        self.update(|r| r.status = Status::WaitingForApproval);
        format!("{} · {} — {summary}", self.definition.name, self.run.lock().unwrap().task.title)
    }
    async fn execute(&self, turn: &Turn<'_>, mcp: &McpTurn, specs: &[ToolSpec]) -> Result<Outcome> {
        let id = self.run.lock().unwrap().id;
        let _writer =
            if self.definition.read_only { None } else { Some(self.coordinator.writer.lock().await) };
        self.coordinator.acquire(turn, id).await?;
        let llm = if let (Some(id_provider), Some(model)) = (self.definition.provider, &self.definition.model)
        {
            let connections = turn.store.llm().await?;
            let p =
                connections.providers.iter().find(|p| p.id == id_provider).context("Provider was removed")?;
            let mut client = LlmClient::provider(p, turn.vault, id);
            client.model.clone_from(model);
            client.with_window(None)
        } else {
            turn.llm.clone()
        };
        self.update(|r| {
            r.status = Status::Running;
            r.model.clone_from(&llm.model);
        });
        agent::run_child(turn, self, &llm, mcp, specs).await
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
        ensure!(s.agents.iter().any(|a| a.enabled && a.name == t.agent), "Unknown or disabled agent");
    }
    Ok(())
}

pub async fn batch(
    turn: &Turn<'_>,
    mcp: &McpTurn,
    specs: &[ToolSpec],
    prepared: &SubagentSettings,
    batch: Uuid,
    args: &Value,
    remaining: &mut u32,
) -> Result<String> {
    let Batch { tasks } = serde_json::from_value(args.clone())?;
    validate(&tasks, prepared, *remaining)?;
    let current = turn.store.features().await?.subagents;
    ensure!(&current == prepared, "Subagent settings changed; start a new turn");
    *remaining -= tasks.len() as u32;
    let coordinator = &turn.store.subagents;
    let workers: Vec<_> = tasks
        .into_iter()
        .map(|task| {
            let definition = prepared.agents.iter().find(|a| a.name == task.agent).unwrap();
            let id = Uuid::new_v4();
            let (cancel, rx) = watch::channel(false);
            coordinator
                .jobs
                .lock()
                .unwrap()
                .insert(id, Entry { definition: definition.clone(), cancel, running: false });
            let run = Run {
                id,
                batch,
                task,
                model: definition.model.clone().unwrap_or_else(|| turn.llm.model.clone()),
                status: Status::Queued,
                steps: 0,
                usage: Default::default(),
                started_at: now(),
                finished_at: None,
                result: None,
                activity: vec![],
            };
            turn.conv.publish_run(&run);
            (Worker { parent: turn.conv, definition, coordinator, run: Mutex::new(run) }, rx)
        })
        .collect();
    turn.conv.persist_logged().await;
    let results=futures::future::join_all(workers.into_iter().map(|(worker,mut cancel)|async move {
        let (status,result)=tokio::select!{
            biased;
            _=agent::stopped(&mut cancel)=>(Status::Cancelled,String::new()),
            _=tokio::time::sleep(Duration::from_secs(300))=>(Status::LimitReached,"Time limit reached".into()),
            res=worker.execute(turn,mcp,specs)=>match res {
                Ok(Outcome::Cancelled)=>(Status::Cancelled,String::new()),
                Ok(Outcome::Limit)=>(Status::LimitReached,"Step limit reached".into()),
                Ok(Outcome::Completed(s)) if s.trim_start().starts_with("BLOCKED:")=>(Status::Blocked,s),
                Ok(Outcome::Completed(s))=>(Status::Completed,s),
                Err(e)=>(Status::Failed,e.to_string()),
            }
        };
        let summary=clipped(&result,12000);
        worker.update(|r|{r.status=status;r.finished_at=Some(now());r.result=Some(summary.clone());});
        let value={let r=worker.run.lock().unwrap();json!({"agent":r.task.agent,"title":r.task.title,"status":status,"steps":r.steps,"summary":summary})};
        drop(worker);
        turn.conv.persist_logged().await;
        value
    })).await;
    Ok(json!({"results":results}).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn child_history_is_private_and_restart_interrupts_unfinished_work() -> Result<()> {
        use crate::{chat::Conversations, db::Db, llm::Message};
        use agent_proto::client::TranscriptItem;
        let db = Db::connect("sqlite::memory:").await?;
        let conversations = Conversations::load(db.clone()).await?;
        let parent = conversations.create("parent", None).await?;
        let child = parent.child("delegated task".into());
        child.commit_reply(&Message::assistant("private report")).await;
        assert_eq!(child.active_history().2.len(), 2);
        assert!(parent.active_history().2.is_empty());
        let batch = Uuid::new_v4();
        let reply: Message = serde_json::from_value(
            json!({"role":"assistant","tool_calls":[{"id":"delegate","type":"function","function":{"name":"subagent_run","arguments":"{}"}}]}),
        )?;
        parent.commit_reply(&reply).await;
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
            result: None,
            activity: vec![],
        };
        parent.publish_run(&run);
        parent.persist_logged().await;
        for _ in 0..2 {
            let restored = Conversations::load(db.clone()).await?;
            assert_eq!(restored.list().await.len(), 1);
            let conv = restored.get(parent.id).await.unwrap();
            let history = conv.active_history().2;
            assert_eq!(history.len(), 2);
            assert_eq!(history[1].tool_call_id.as_deref(), Some("delegate"));
            assert!(
                conv.open().items.iter().any(|item| matches!(item, TranscriptItem::Subagent{run: restored} if restored.id == run.id && restored.status == Status::Interrupted))
            );
        }
        Ok(())
    }

    #[test]
    fn child_permissions_fail_closed() {
        for name in [
            "subagent_run",
            "ask_user",
            "request_credential",
            "browser_login",
            "mcp_add",
            "env_snapshot",
            "unknown",
        ] {
            assert!(!allowed(false, name));
        }
        for name in ["env_write_file", "env_exec", "notes_write"] {
            assert!(!allowed(true, name));
            assert!(allowed(false, name));
        }
        assert!(allowed(true, "env_read_file"));
    }
    #[test]
    fn validate_whole_batch_before_spending_budget() {
        let mut s = SubagentSettings::default();
        let task = Task { agent: "explorer".into(), title: "test".into(), task: "inspect".into() };
        let tasks = [task.clone(), task];
        assert!(validate(&tasks, &s, 3).is_err());
        s.enabled = true;
        assert!(validate(&tasks, &s, 1).is_err());
        assert!(validate(&tasks, &s, 2).is_ok());
        s.agents.retain(|a| a.name != "explorer");
        assert!(validate(&tasks, &s, 2).is_err());
    }
}
