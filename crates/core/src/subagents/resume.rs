use super::*;
use crate::{llm::Message, prompts::reference};
use std::collections::VecDeque;

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    id: Uuid,
    task: String,
}

// Private child history is ephemeral. Keep a bounded cache across cold chat
// opens, keyed independently of the public run ID (branches copy run IDs).
type Key = (Uuid, Uuid, Uuid);
type History = (String, Vec<Message>);
#[derive(Default)]
pub(super) struct Histories {
    entries: VecDeque<(Key, Arc<[u8]>)>,
    bytes: usize,
}
impl Histories {
    fn insert(&mut self, key: Key, bytes: Arc<[u8]>) {
        const MAX: usize = 64 * 1024 * 1024;
        if bytes.len() > MAX {
            return;
        }
        self.bytes += bytes.len();
        self.entries.push_back((key, bytes));
        while self.bytes > MAX || self.entries.len() > 256 {
            self.bytes -= self.entries.pop_front().unwrap().1.len();
        }
    }
    fn get(&self, key: Key) -> Option<Arc<[u8]>> {
        self.entries.iter().rev().find(|(k, _)| *k == key).map(|(_, data)| data.clone())
    }
}

pub(super) struct Previous(History);
impl Previous {
    fn load(coordinator: &Coordinator, chat: Uuid, run: &Run) -> Result<Self> {
        ensure!(!run.status.active(), "Worker is still active");
        let key = (coordinator.owner, chat, run.id);
        let cached = coordinator.histories.lock().unwrap().get(key);
        if let Some(bytes) = cached {
            return Ok(Self(serde_json::from_slice(&bytes)?));
        }
        // Legacy runs and restarts have only the durable task and public report.
        // Never synthesize tool invocations or replay pending work.
        let mut messages = vec![Message::user(run.task.task.clone())];
        let report = run.result.as_deref().filter(|s| !s.is_empty()).unwrap_or(&run.response);
        if !report.is_empty() {
            messages.push(Message::assistant(report));
        }
        Ok(Self((
            reference::fill(reference::background::PRIOR_STATUS, &[("status", &format!("{:?}", run.status))]),
            messages,
        )))
    }
}

// Drop runs on cancellation too, before the terminal status becomes visible.
pub(crate) struct Child<'a> {
    conv: Conversation,
    coordinator: &'a Coordinator,
    key: Key,
}
impl std::ops::Deref for Child<'_> {
    type Target = Conversation;
    fn deref(&self) -> &Conversation {
        &self.conv
    }
}
impl Drop for Child<'_> {
    fn drop(&mut self) {
        if let Ok(bytes) = serde_json::to_vec(&self.conv.worker_history()) {
            let bytes = bytes.into();
            self.coordinator.histories.lock().unwrap().insert(self.key, bytes);
        }
    }
}
impl Worker<'_> {
    pub(crate) fn conversation(&self, target: &Target, policy: &policy::Policy) -> Result<Child<'_>> {
        let mut conv = match &target.previous {
            Some(previous) => {
                check_policy(policy)?;
                self.parent.continued_child(previous.0.clone(), self.task())
            }
            None => self.parent.child(self.task()),
        };
        conv.background_worker = self.background;
        Ok(Child {
            conv,
            coordinator: self.coordinator,
            key: (self.coordinator.owner, self.parent.id, self.id),
        })
    }
}

pub(super) fn check_policy(policy: &policy::Policy) -> Result<()> {
    for name in ["subagent_spawn", "subagent_resume"] {
        ensure!(
            policy::decide(policy, name, None, false, &Value::Null) != Decision::Deny,
            "Delegation revoked"
        );
    }
    Ok(())
}

pub(crate) async fn resume(parent: &agent::Runner<'_>, batch: Uuid, args: &Value) -> Result<String> {
    let turn = parent.turn;
    let coordinator = &turn.store.subagents;
    ensure!(coordinator.owner == turn.store.db.owner, "Invalid subagent scope");
    ensure!(turn.policy.delegated_by.is_none() && !turn.conv.unattended(), "Delegation unavailable");
    let Request { id, task } = serde_json::from_value(args.clone())?;
    ensure!(!task.trim().is_empty(), "Expected a nonblank task");
    check_policy(&turn.current_policy().await?)?;
    let run = match turn.conv.inspect_run(id) {
        Some((run, _)) => run,
        None => turn.conv.saved_run(id).await?.context("Unknown run in this conversation")?,
    };
    let profile_id = run.agent_id.context("Original delegated agent unavailable")?;
    let profiles = turn.store.agent_profiles().await?;
    let profile = select(&profiles, Some(&profile_id.to_string()))?.clone();
    let previous = Some(Previous::load(coordinator, turn.conv.id, &run)?);
    let llm = crate::api::profile_llm(turn.server, &profile, turn.conv.id).await?;
    let task = Task { agent: profile.name.clone(), title: run.task.title, task };
    let instructions = profiles.instructions(&profile);
    start_background(turn, batch, vec![(task, Target { profile, instructions, llm, previous })]).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{chat::Conversations, db::Db};

    #[tokio::test]
    async fn continuation_forks_private_history_and_seals_pending_calls() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        let parent = chats.create("parent", None).await?;
        let coordinator = Coordinator::default();
        let run = Run {
            id: Uuid::new_v4(),
            batch: Uuid::new_v4(),
            agent_id: Some(Uuid::new_v4()),
            task: Task { agent: "test".into(), title: "title".into(), task: "original".into() },
            model: "mock".into(),
            status: Status::Cancelled,
            steps: 1,
            usage: Default::default(),
            started_at: now(),
            finished_at: Some(now()),
            response: "public".into(),
            result: None,
            activity: vec![],
        };
        let child = Child {
            conv: parent.child(run.task.task.clone()),
            coordinator: &coordinator,
            key: (coordinator.owner, parent.id, run.id),
        };
        let reply: Message = serde_json::from_value(
            json!({"role":"assistant","tool_calls":[{"id":"pending","type":"function","function":{"name":"write","arguments":"{}"}}]}),
        )?;
        child.commit_reply(&reply).await?;
        drop(child);
        let mut active = run.clone();
        active.status = Status::Running;
        assert!(Previous::load(&coordinator, parent.id, &active).is_err());
        for task in ["next", "another"] {
            let previous = Previous::load(&coordinator, parent.id, &run)?;
            let fork = parent.continued_child(previous.0, task.into());
            let (_, _, history) = fork.active_history();
            assert_eq!(history.len(), 4);
            assert_eq!(history[0].content.as_deref(), Some("original"));
            assert_eq!(history[2].tool_call_id.as_deref(), Some("pending"));
            assert_eq!(history[3].content.as_deref(), Some(task));
        }
        assert!(parent.active_history().2.is_empty());
        let other = coordinator.scoped(Uuid::new_v4());
        for (scope, chat) in [(&other, parent.id), (&coordinator, Uuid::new_v4())] {
            let Previous((summary, history)) = Previous::load(scope, chat, &run)?;
            assert_eq!(
                summary,
                "Prior worker status: Cancelled. Only the saved task and report remain; check uncertain side effects before retrying."
            );
            assert_eq!(history.len(), 2);
            assert_eq!(history[1].content.as_deref(), Some("public"));
        }
        Ok(())
    }

    #[test]
    fn revoked_delegation_blocks_continuation() {
        for tool in ["subagent_run", "subagent_spawn", "subagent_resume"] {
            let mut p = policy::Policy::default();
            assert!(check_policy(&p).is_ok());
            p.rules.insert(tool.into(), Decision::Deny);
            assert!(check_policy(&p).is_err());
        }
    }
}
