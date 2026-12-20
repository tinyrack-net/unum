use super::*;
use unum_proto::client::{ActivityEvent, ActivityNotification, ResourceVersions};

struct Committed {
    activities: HashMap<Uuid, ConversationActivity>,
    summaries: HashMap<Uuid, ConversationSummary>,
    resources: ResourceVersions,
}

/// Hold only committed state. Snapshot and subscribe under the same lock as
/// publication so a reconnect neither loses changes nor replays notifications.
pub struct Sidebar {
    current: Mutex<Committed>,
    events: broadcast::Sender<ActivityEvent>,
}

impl Sidebar {
    pub(super) fn new() -> Self {
        Self {
            current: Mutex::new(Committed {
                activities: HashMap::new(),
                summaries: HashMap::new(),
                resources: ResourceVersions {
                    instance_id: Uuid::new_v4(),
                    projects: 0,
                    conversations: 0,
                    collections: [
                        "notes",
                        "capsules",
                        "schedules",
                        "files",
                        "envs",
                        "skills",
                        "mcp",
                        "providers",
                        "sessions",
                        "policy",
                        "vault",
                        "instructions",
                        "settings",
                    ]
                    .into_iter()
                    .map(|k| (k.to_owned(), 0))
                    .collect(),
                },
            }),
            events: broadcast::channel(512).0,
        }
    }

    pub fn subscribe(&self) -> (ActivityEvent, broadcast::Receiver<ActivityEvent>) {
        let current = self.current.lock().unwrap();
        let activities = current.activities.values().copied().collect();
        (
            ActivityEvent::Snapshot { activities, resources: current.resources.clone() },
            self.events.subscribe(),
        )
    }

    pub fn heartbeat(&self) -> ActivityEvent {
        ActivityEvent::Heartbeat { resources: self.current.lock().unwrap().resources.clone() }
    }

    pub fn collection_changed(&self, name: &'static str) {
        let mut current = self.current.lock().unwrap();
        *current.resources.collections.get_mut(name).expect("unknown resource collection") += 1;
        let _ = self.events.send(ActivityEvent::ResourcesChanged { resources: current.resources.clone() });
    }

    pub fn projects_changed(&self) {
        let mut current = self.current.lock().unwrap();
        current.resources.projects += 1;
        let _ = self.events.send(ActivityEvent::ResourcesChanged { resources: current.resources.clone() });
    }

    pub(super) fn summaries(&self) -> Vec<ConversationSummary> {
        self.current.lock().unwrap().summaries.values().cloned().collect()
    }

    pub(super) fn archives_deleted(&self, count: u64) {
        if count > 0 {
            self.conversations_changed(&mut self.current.lock().unwrap());
        }
    }

    fn conversations_changed(&self, current: &mut Committed) {
        current.resources.conversations += 1;
        let _ = self.events.send(ActivityEvent::ResourcesChanged { resources: current.resources.clone() });
    }

    pub(super) fn publish(&self, activity: ConversationActivity, summary: ConversationSummary) {
        let mut current = self.current.lock().unwrap();
        if current.summaries.get(&activity.id) != Some(&summary) {
            current.summaries.insert(activity.id, summary);
            self.conversations_changed(&mut current);
        }
        self.publish_activity(&mut current, activity);
    }

    fn publish_activity(&self, current: &mut Committed, activity: ConversationActivity) {
        let previous = current.activities.insert(activity.id, activity);
        if previous == Some(activity) {
            return;
        }
        let notify = previous.and_then(|old| {
            if activity.state == ConversationState::Waiting && old.state != ConversationState::Waiting {
                Some(ActivityNotification::Waiting)
            } else if activity.result_seq > old.result_seq {
                match activity.outcome {
                    Some(TurnOutcome::Completed) => Some(ActivityNotification::Completed),
                    Some(TurnOutcome::Failed) => Some(ActivityNotification::Failed),
                    _ => None,
                }
            } else {
                None
            }
        });
        let elapsed_ms = previous.and_then(|old| old.started_at_ms).map(|start| {
            let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64;
            now.saturating_sub(start)
        });
        let _ = self.events.send(ActivityEvent::Changed { activity, notify, elapsed_ms });
    }

    pub(super) fn progress(&self, id: Uuid, turn_id: Uuid, phase: Phase) {
        let _ = self.events.send(ActivityEvent::Progress { id, turn_id, phase });
    }

    pub(super) fn remove(&self, id: Uuid) {
        let mut current = self.current.lock().unwrap();
        if current.activities.remove(&id).is_some() {
            current.summaries.remove(&id);
            self.conversations_changed(&mut current);
            let _ = self.events.send(ActivityEvent::Removed { id });
        }
    }
}

impl State {
    pub(super) fn begin(&mut self) {
        self.status.turn_id = Some(Uuid::new_v4());
        self.status.started_at_ms =
            Some(SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64);
        self.status.state = ConversationState::Running;
        self.status.revision += 1;
    }

    pub(super) fn sidebar_status(&self) -> ConversationActivity {
        let mut status = self.status;
        if self.activity.is_none() {
            return status;
        }
        let state =
            if self.waiting.is_empty() { ConversationState::Running } else { ConversationState::Waiting };
        if state != status.state {
            status.state = state;
            status.revision += 1;
        }
        status
    }

    pub(super) fn end(&mut self, outcome: Option<TurnOutcome>) {
        let s = &mut self.status;
        s.state = ConversationState::Idle;
        s.started_at_ms = None;
        s.turn_id = None;
        s.revision += 1;
        let Some(outcome) = outcome else { return };
        // Stopping is user initiated. Never create a badge or hide an older unread result.
        if outcome != TurnOutcome::Stopped {
            s.result_seq += 1;
            s.outcome = Some(outcome);
        } else if s.read_seq == s.result_seq {
            s.outcome = Some(outcome);
        }
    }
}

impl Conversation {
    pub async fn mark_read(&self, seq: u64) -> Result<bool> {
        let _guard = self.save.lock().await;
        let Some(mut status) = self.with(|st| (!st.deleted && !st.stored.scheduled).then_some(st.status))
        else {
            return Ok(false);
        };
        if seq <= status.read_seq || seq > status.result_seq {
            return Ok(true);
        }
        status.read_seq = seq;
        status.revision += 1;
        sqlx::query("UPDATE conversations SET activity=$1 WHERE id=$2")
            .bind(serde_json::to_string(&status)?)
            .bind(self.id.to_string())
            .execute(&self.db.pool)
            .await?;
        self.with(|st| st.status = status);
        self.sidebar.publish_activity(&mut self.sidebar.current.lock().unwrap(), status);
        Ok(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ActivityNotification as Notify;
    use ConversationState as Phase;
    use serde_json::json;

    async fn start(c: &Conversation) -> Result<()> {
        let route = TurnModel { provider: Uuid::nil(), model: "mock".into(), context_window: None };
        prepare_turn(c, "question".into(), None, route, false, vec![]).await
    }

    fn changed(
        rx: &mut broadcast::Receiver<ActivityEvent>,
        state: Phase,
        expected: Option<Notify>,
    ) -> ConversationActivity {
        let mut event = rx.try_recv().unwrap();
        if matches!(event, ActivityEvent::ResourcesChanged { .. }) {
            event = rx.try_recv().unwrap();
        }
        let ActivityEvent::Changed { activity, notify, .. } = event else { panic!() };
        assert_eq!(notify, expected);
        assert_eq!(activity.state, state);
        activity
    }

    #[tokio::test]
    async fn collection_writes_reach_existing_and_reconnecting_clients() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let store = crate::store::Store::new(db.clone());
        let chats = Conversations::load(db).await?;
        let (snapshot, mut rx) = chats.sidebar.subscribe();
        let ActivityEvent::Snapshot { mut resources, .. } = snapshot else { panic!() };
        let legacy: ResourceVersions = serde_json::from_value(
            json!({"instance_id":resources.instance_id,"projects":0,"conversations":0}),
        )?;
        assert!(legacy.collections.is_empty());
        assert_eq!(resources.collections.len(), 13);
        assert!(resources.collections.values().all(|v| *v == 0));
        let (session, token) = store.create_session("client", None).await?;
        for _ in 0..2 {
            assert!(store.authenticate(&token).await?.is_some());
            assert_eq!(store.sessions().await.len(), 1);
        }
        assert!(store.delete_session(session.id).await?);
        assert!(!store.delete_session(session.id).await?);
        let instructions = store.instructions().await?;
        store.set_instructions(&instructions).await?;
        store.set_instructions(&instructions).await?;
        let policy = store.policy().await?;
        store.set_policy(policy.clone()).await?;
        assert!(store.set_policy(policy).await.is_err());
        chats.set_archive_days(30, 0).await?;
        chats.set_archive_days(30, 0).await?;
        for name in ["sessions", "sessions", "instructions", "policy", "settings"] {
            *resources.collections.get_mut(name).unwrap() += 1;
            assert!(matches!(rx.try_recv()?, ActivityEvent::ResourcesChanged{resources:r} if r==resources));
        }
        assert!(matches!(chats.sidebar.heartbeat(),ActivityEvent::Heartbeat{resources:r} if r==resources));
        assert!(
            matches!(chats.sidebar.subscribe().0,ActivityEvent::Snapshot{resources:r,..} if r==resources)
        );
        assert!(rx.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn live_requests_results_read_and_removal() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let chats = Conversations::load(db.clone()).await?;
        let (snapshot, mut rx) = chats.sidebar.subscribe();
        let ActivityEvent::Snapshot { ref resources, .. } = snapshot else { panic!() };
        assert_eq!(
            serde_json::to_value(&snapshot)?,
            json!({"type":"snapshot","activities":[],"resources":{"instance_id":resources.instance_id.to_string(),"projects":0,"conversations":0,"collections":resources.collections}})
        );
        let hidden = chats.create_run("scheduled", None, true).await?;
        assert!(!hidden.mark_read(1).await?);
        let c = chats.create("test", Some(Uuid::new_v4())).await?;
        assert_eq!(changed(&mut rx, Phase::Idle, None).id, c.id);
        start(&c).await?;
        assert!(start(&c).await.is_err());
        let running = changed(&mut rx, Phase::Running, None);
        assert!(running.turn_id.is_some() && running.started_at_ms.unwrap() >= 1_000_000_000_000);
        c.progress(super::Phase::Responding, None);
        c.progress(super::Phase::Responding, None);
        assert!(
            matches!(rx.try_recv()?, ActivityEvent::Progress {id,turn_id,phase:super::Phase::Responding} if id==c.id && Some(turn_id)==running.turn_id)
        );
        assert!(rx.is_empty());
        let tmp = tempfile::tempdir()?;
        let (vault, _) = Vault::open(tmp.path().to_owned(), None, None).await?;
        let answer = async {
            let event = rx.recv().await.unwrap();
            let ActivityEvent::Changed { activity, notify, .. } = event else { panic!() };
            assert_eq!(activity.state, Phase::Waiting);
            assert_eq!(notify, Some(Notify::Waiting));
            assert_eq!(activity.turn_id, running.turn_id);
            c.persist().await?;
            let id = c.with(|st| *st.waiting.keys().next().unwrap());
            c.respond(&vault, id, RequestResponse::Choose { option: 0 }).await
        };
        let ask =
            c.ask(RequestKind::Choice { question: "?".into(), options: vec!["one".into(), "two".into()] });
        let (response, answered) =
            tokio::time::timeout(std::time::Duration::from_secs(5), async { tokio::join!(ask, answer) })
                .await?;
        answered?;
        assert!(matches!(response, Some(Answer::Chosen(0))));
        assert_eq!(changed(&mut rx, Phase::Running, None).started_at_ms, running.started_at_ms);
        c.finish(Some(TurnOutcome::Completed)).await?;
        let done = changed(&mut rx, Phase::Idle, Some(Notify::Completed));
        assert_eq!((done.result_seq, done.read_seq, done.turn_id, done.started_at_ms), (1, 0, None, None));
        start(&c).await?;
        assert_ne!(changed(&mut rx, Phase::Running, None).turn_id, running.turn_id);
        c.error("provider failed".into()).await;
        c.finish(Some(TurnOutcome::Failed)).await?;
        let failed = changed(&mut rx, Phase::Idle, Some(Notify::Failed));
        assert_eq!(failed.result_seq, 2);
        c.mark_read(1).await?;
        let stale = changed(&mut rx, Phase::Idle, None);
        assert_eq!((stale.read_seq, stale.result_seq, stale.outcome), (1, 2, Some(TurnOutcome::Failed)));
        c.mark_read(1).await?;
        c.mark_read(99).await?;
        c.mark_read(2).await?;
        let read = changed(&mut rx, Phase::Idle, None);
        assert!(read.revision > stale.revision && read.read_seq == 2);
        let restored = Conversations::load(db).await?;
        let (snapshot, _) = restored.sidebar.subscribe();
        let ActivityEvent::Snapshot { resources: restarted, activities } = snapshot else { panic!() };
        assert_ne!(resources.instance_id, restarted.instance_id);
        assert_eq!(activities, vec![read]);
        start(&c).await?;
        changed(&mut rx, Phase::Running, None);
        c.finish(Some(TurnOutcome::Stopped)).await?;
        let stopped = changed(&mut rx, Phase::Idle, None);
        assert_eq!((stopped.outcome, stopped.result_seq), (Some(TurnOutcome::Stopped), 2));
        start(&c).await?;
        changed(&mut rx, Phase::Running, None);
        c.finish(None).await?;
        assert_eq!(changed(&mut rx, Phase::Idle, None).result_seq, 2);
        start(&c).await?;
        changed(&mut rx, Phase::Running, None);
        assert!(chats.delete(c.id).await?);
        c.finish(Some(TurnOutcome::Completed)).await?;
        assert!(matches!(rx.try_recv()?, ActivityEvent::ResourcesChanged { .. }));
        assert_eq!(serde_json::to_value(rx.try_recv()?)?, json!({"type":"removed","id":c.id}));
        assert!(rx.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn interrupted_once_even_after_another_restart() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("test", None).await?;
        start(&c).await?;
        for _ in 0..2 {
            let restored = Conversations::load(db.clone()).await?;
            let (snapshot, rx) = restored.sidebar.subscribe();
            assert_eq!(
                serde_json::to_value(snapshot)?["activities"],
                json!([{
                    "id":c.id,"state":"idle","outcome":"interrupted","result_seq":1,"read_seq":0,
                    "turn_id":null,"started_at_ms":null,"revision":2
                }])
            );
            assert!(rx.is_empty());
        }
        Ok(())
    }

    #[tokio::test]
    async fn resource_versions_follow_only_committed_list_changes() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let chats = Conversations::load(db.clone()).await?;
        let projects = crate::projects::Projects::new(db.clone(), chats.sidebar.clone());
        let id = Uuid::new_v4();
        sqlx::query("INSERT INTO projects VALUES($1,'test','env','/',0,0)")
            .bind(id.to_string())
            .execute(&db.pool)
            .await?;
        let (snapshot, mut rx) = chats.sidebar.subscribe();
        let ActivityEvent::Snapshot { mut resources, .. } = snapshot else { panic!() };
        projects.rename(id, "test").await?;
        assert!(!projects.delete(Uuid::nil()).await?);
        chats.create_run("scheduled", None, true).await?;
        assert!(rx.is_empty());
        projects.rename(id, "renamed").await?;
        resources.projects += 1;
        assert_eq!(
            serde_json::to_value(rx.try_recv()?)?,
            json!({"type":"resources_changed","resources":resources})
        );
        assert!(projects.delete(id).await?);
        resources.projects += 1;
        assert!(matches!(rx.try_recv()?, ActivityEvent::ResourcesChanged { resources:r } if r == resources));
        let c = chats.create("first", None).await?;
        resources.conversations += 1;
        assert!(matches!(rx.try_recv()?, ActivityEvent::ResourcesChanged { resources:r } if r == resources));
        changed(&mut rx, Phase::Idle, None);
        c.persist().await?;
        assert!(rx.is_empty());
        c.with(|st| st.stored.summary.title = "next".into());
        assert_eq!(chats.list()[0].title, "first");
        c.persist().await?;
        assert_eq!(chats.list()[0].title, "next");
        c.with(|st| st.stored.summary.updated_at += 1);
        c.persist().await?;
        for _ in 0..2 {
            resources.conversations += 1;
            assert!(
                matches!(rx.try_recv()?, ActivityEvent::ResourcesChanged { resources:r } if r == resources)
            );
        }
        assert!(chats.archive(c.id).await?);
        assert!(chats.restore(c.id).await?);
        resources.conversations += 2;
        assert_eq!(
            serde_json::to_value(chats.sidebar.heartbeat())?,
            json!({"type":"heartbeat","resources":resources})
        );
        let active = chats.get(c.id).await.unwrap();
        start(&active).await?;
        let (_, mut tokens) = chats.sidebar.subscribe();
        active.on_text("a");
        active.on_text("b");
        active.persist().await?;
        assert!(matches!(tokens.try_recv()?, ActivityEvent::Progress { .. }));
        assert!(tokens.is_empty());
        Ok(())
    }

    #[test]
    fn lag_resubscription_includes_latest_versions() {
        let sidebar = Sidebar::new();
        let (_, mut rx) = sidebar.subscribe();
        sidebar.collection_changed("notes");
        for _ in 0..513 {
            sidebar.projects_changed();
        }
        assert!(matches!(rx.try_recv(), Err(broadcast::error::TryRecvError::Lagged(_))));
        let (snapshot, mut rx) = sidebar.subscribe();
        let ActivityEvent::Snapshot { mut resources, .. } = snapshot else { panic!() };
        assert_eq!(resources.projects, 513);
        assert_eq!(resources.collections["notes"], 1);
        sidebar.projects_changed();
        resources.projects += 1;
        assert!(
            matches!(rx.try_recv(), Ok(ActivityEvent::ResourcesChanged { resources:r }) if r == resources)
        );
    }

    #[tokio::test]
    async fn uncommitted_finish_is_not_visible() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("test", None).await?;
        start(&c).await?;
        let (before, rx) = chats.sidebar.subscribe();
        let committed = chats.list();
        c.with(|st| st.stored.summary.title = "uncommitted".into());
        sqlx::query(
            "CREATE TRIGGER reject BEFORE UPDATE ON conversations BEGIN SELECT RAISE(FAIL, 'test'); END",
        )
        .execute(&db.pool)
        .await?;
        assert!(c.finish(Some(TurnOutcome::Completed)).await.is_err());
        assert_eq!(chats.list(), committed);
        assert!(rx.is_empty());
        assert_eq!(serde_json::to_value(before)?, serde_json::to_value(chats.sidebar.subscribe().0)?);
        Ok(())
    }
}
