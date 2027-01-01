use super::*;
use unum_proto::client::{ActivityEvent, ActivityNotification, ResourceVersions};

/// Commits may proceed concurrently. A new subscription takes an exclusive
/// barrier across the database snapshot and receiver registration so that no
/// committed notification is lost or replayed. Always acquire before a DB connection.
pub struct Sidebar {
    db: Db,
    resources: Mutex<ResourceVersions>,
    pub(super) publication: RwLock<()>,
    events: broadcast::Sender<ActivityEvent>,
}

impl Sidebar {
    pub(super) fn new(db: Db) -> Self {
        Self {
            db,
            resources: Mutex::new(ResourceVersions {
                instance_id: Uuid::new_v4(),
                projects: 0,
                conversations: 0,
                file_conversation: None,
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
                    "prompts",
                    "settings",
                    "chat_settings",
                ]
                .into_iter()
                .map(|k| (k.to_owned(), 0))
                .collect(),
            }),
            publication: Default::default(),
            events: broadcast::channel(512).0,
        }
    }

    pub async fn subscribe(
        &self,
        sparse: bool,
    ) -> Result<(ActivityEvent, broadcast::Receiver<ActivityEvent>)> {
        let _snapshot = self.publication.write().await;
        let sql = if sparse {
            "SELECT id, project_id, activity FROM conversations WHERE owner_id=$1 AND archived_at IS NULL AND scheduled=0 AND (running<>0 OR unread<>0)"
        } else {
            "SELECT id, project_id, activity FROM conversations WHERE owner_id=$1 AND archived_at IS NULL AND scheduled=0"
        };
        let rows = sqlx::query(sql).bind(self.db.owner.to_string()).fetch_all(&self.db.pool).await?;
        let (resources, rx) = {
            let versions = self.resources.lock().unwrap();
            (versions.clone(), self.events.subscribe())
        };
        drop(_snapshot);
        let mut activities = Vec::with_capacity(rows.len());
        for row in rows {
            activities.push(activity_from(&row, row.try_get::<String, _>("id")?.parse()?)?);
        }
        Ok((ActivityEvent::Snapshot { activities, resources }, rx))
    }

    pub fn heartbeat(&self) -> ActivityEvent {
        ActivityEvent::Heartbeat { resources: self.resources.lock().unwrap().clone() }
    }

    pub fn collection_changed(&self, name: &'static str) {
        let mut current = self.resources.lock().unwrap();
        *current.collections.get_mut(name).expect("unknown resource collection") += 1;
        let _ = self.events.send(ActivityEvent::ResourcesChanged { resources: current.clone() });
    }

    pub(super) fn files_changed(&self, conversation: Uuid) {
        let mut current = self.resources.lock().unwrap();
        *current.collections.get_mut("files").unwrap() += 1;
        let mut resources = current.clone();
        resources.file_conversation = Some(conversation);
        let _ = self.events.send(ActivityEvent::ResourcesChanged { resources });
    }

    pub fn projects_changed(&self) {
        let mut current = self.resources.lock().unwrap();
        current.projects += 1;
        let _ = self.events.send(ActivityEvent::ResourcesChanged { resources: current.clone() });
    }

    pub(super) fn archives_deleted(&self, count: u64) {
        if count > 0 {
            self.conversations_changed();
        }
    }

    pub(super) fn conversations_changed(&self) {
        let mut current = self.resources.lock().unwrap();
        current.conversations += 1;
        let _ = self.events.send(ActivityEvent::ResourcesChanged { resources: current.clone() });
    }

    pub(super) fn publish(&self, previous: Option<ConversationActivity>, activity: ConversationActivity) {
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
        self.conversations_changed();
        let _ = self.events.send(ActivityEvent::Removed { id });
    }
}

impl State {
    pub(super) fn begin(&mut self) {
        self.capsule_edits.clear();
        self.status.turn_id = Some(Uuid::new_v4());
        self.status.started_at_ms =
            Some(SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64);
        self.status.state = ConversationState::Running;
        self.status.revision += 1;
    }

    pub(super) fn sidebar_status(&self) -> ConversationActivity {
        let mut status = self.status;
        let state = if !self.waiting.is_empty() {
            ConversationState::Waiting
        } else if self.activity.is_some() || !self.background.is_empty() {
            ConversationState::Running
        } else {
            ConversationState::Idle
        };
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
        let _publication = self.sidebar.publication.read().await;
        sqlx::query("UPDATE conversations SET activity=$1, unread=$3 WHERE id=$2 AND owner_id=$4")
            .bind(serde_json::to_string(&status)?)
            .bind(self.id.to_string())
            .bind(i64::from(status.result_seq > status.read_seq))
            .bind(self.db.owner.to_string())
            .execute(&self.db.pool)
            .await?;
        let previous = self.with(|st| {
            st.status = status;
            st.committed.replace(status)
        });
        self.sidebar.publish(previous, status);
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
        let route = TurnModel {
            agent_id: None,
            provider: Uuid::nil(),
            model: "mock".into(),
            context_window: None,
            effort: None,
        };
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
    async fn only_the_file_event_carries_its_conversation() -> Result<()> {
        let sidebar = Sidebar::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let (_, mut rx) = sidebar.subscribe(false).await?;
        let id = Uuid::new_v4();
        sidebar.files_changed(id);
        let ActivityEvent::ResourcesChanged { resources } = rx.try_recv()? else { panic!() };
        assert_eq!(resources.file_conversation, Some(id));
        let ActivityEvent::Heartbeat { resources } = sidebar.heartbeat() else { panic!() };
        assert_eq!(resources.file_conversation, None);
        assert_eq!(resources.collections["files"], 1);
        Ok(())
    }

    #[tokio::test]
    async fn collection_writes_reach_existing_and_reconnecting_clients() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let store = crate::store::Store::new(db.clone());
        let chats = Conversations::load(db).await?;
        let (snapshot, mut rx) = chats.sidebar.subscribe(false).await?;
        let ActivityEvent::Snapshot { mut resources, .. } = snapshot else { panic!() };
        let legacy: ResourceVersions = serde_json::from_value(
            json!({"instance_id":resources.instance_id,"projects":0,"conversations":0}),
        )?;
        assert!(legacy.collections.is_empty());
        assert_eq!(resources.collections.len(), 15);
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
        for _ in 0..2 {
            store
                .db
                .patch_chat_settings(unum_proto::client::ChatSettingsPatch {
                    follow_up_mode: Some(unum_proto::client::QueueMode::All),
                    ..Default::default()
                })
                .await?;
        }
        for name in ["sessions", "sessions", "instructions", "policy", "settings", "chat_settings"] {
            *resources.collections.get_mut(name).unwrap() += 1;
            assert!(matches!(rx.try_recv()?, ActivityEvent::ResourcesChanged{resources:r} if r==resources));
        }
        assert!(matches!(chats.sidebar.heartbeat(),ActivityEvent::Heartbeat{resources:r} if r==resources));
        assert!(
            matches!(chats.sidebar.subscribe(false).await?.0,ActivityEvent::Snapshot{resources:r,..} if r==resources)
        );
        assert!(rx.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn live_requests_results_read_and_removal() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let (snapshot, mut rx) = chats.sidebar.subscribe(false).await?;
        let ActivityEvent::Snapshot { ref resources, .. } = snapshot else { panic!() };
        let main = ConversationActivity { id: chats.list().await?[0].id, ..Default::default() };
        assert_eq!(
            serde_json::to_value(&snapshot)?,
            json!({"type":"snapshot","activities":[main],"resources":{"instance_id":resources.instance_id.to_string(),"projects":0,"conversations":0,"collections":resources.collections}})
        );
        let hidden = chats.create_run("scheduled", None, true).await?;
        assert!(!hidden.mark_read(1).await?);
        let project = Uuid::new_v4();
        seed_project(&chats.db, project).await?;
        let c = chats.create("test", Some(project)).await?;
        assert_eq!(changed(&mut rx, Phase::Idle, None).id, c.id);
        start(&c).await?;
        assert!(start(&c).await.is_err());
        let running = changed(&mut rx, Phase::Running, None);
        assert_eq!(running.project, Some(project));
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
        let (snapshot, _) = restored.sidebar.subscribe(false).await?;
        let ActivityEvent::Snapshot { resources: restarted, activities } = snapshot else { panic!() };
        assert_ne!(resources.instance_id, restarted.instance_id);
        assert_eq!(activities.len(), 2);
        assert!(activities.contains(&read) && activities.contains(&main));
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
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("test", None).await?;
        start(&c).await?;
        for _ in 0..2 {
            let restored = Conversations::load(db.clone()).await?;
            let (snapshot, rx) = restored.sidebar.subscribe(true).await?;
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
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let projects = crate::projects::Projects::new(db.clone(), chats.sidebar.clone());
        let id = Uuid::new_v4();
        seed_project(&db, id).await?;
        let (snapshot, mut rx) = chats.sidebar.subscribe(false).await?;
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
        assert_eq!(chats.list().await?.into_iter().find(|s| !s.is_main).unwrap().title, "first");
        c.persist().await?;
        assert_eq!(chats.list().await?.into_iter().find(|s| !s.is_main).unwrap().title, "next");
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
        let active = chats.get(c.id).await?.unwrap();
        start(&active).await?;
        let (_, mut tokens) = chats.sidebar.subscribe(false).await?;
        active.on_text("a");
        active.on_text("b");
        active.persist().await?;
        assert!(matches!(tokens.try_recv()?, ActivityEvent::Progress { .. }));
        assert!(tokens.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn sparse_versions_survive_lazy_reload_and_archive_deletion() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        let id = chats.create("idle", None).await?.id;
        assert!(chats.current(id).is_none());
        let (snapshot, rx) = chats.sidebar.subscribe(true).await?;
        let ActivityEvent::Snapshot { activities, mut resources } = snapshot else { panic!() };
        assert!(activities.is_empty());
        assert_eq!(resources.conversations, 1);
        chats.get(id).await?.unwrap().persist().await?;
        assert!(rx.is_empty());
        assert!(chats.archive(id).await?);
        assert!(chats.delete(id).await?);
        assert!(!chats.delete(id).await?);
        resources.conversations += 2;
        assert!(
            matches!(chats.sidebar.heartbeat(), ActivityEvent::Heartbeat { resources:r } if r == resources)
        );
        Ok(())
    }

    #[tokio::test]
    async fn lag_resubscription_includes_latest_versions() -> Result<()> {
        let sidebar = Sidebar::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let (_, mut rx) = sidebar.subscribe(false).await?;
        sidebar.collection_changed("notes");
        for _ in 0..513 {
            sidebar.projects_changed();
        }
        assert!(matches!(rx.try_recv(), Err(broadcast::error::TryRecvError::Lagged(_))));
        let (snapshot, mut rx) = sidebar.subscribe(false).await?;
        let ActivityEvent::Snapshot { mut resources, .. } = snapshot else { panic!() };
        assert_eq!(resources.projects, 513);
        assert_eq!(resources.collections["notes"], 1);
        sidebar.projects_changed();
        resources.projects += 1;
        assert!(
            matches!(rx.try_recv(), Ok(ActivityEvent::ResourcesChanged { resources:r }) if r == resources)
        );
        Ok(())
    }

    #[tokio::test]
    async fn uncommitted_finish_is_not_visible() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("test", None).await?;
        start(&c).await?;
        let (before, rx) = chats.sidebar.subscribe(false).await?;
        let committed = chats.list().await?;
        c.with(|st| st.stored.summary.title = "uncommitted".into());
        sqlx::query(
            "CREATE TRIGGER reject BEFORE UPDATE ON conversations
             FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('test')",
        )
        .execute(&db.pool)
        .await?;
        assert!(c.finish(Some(TurnOutcome::Completed)).await.is_err());
        assert_eq!(chats.list().await?, committed);
        assert!(rx.is_empty());
        assert_eq!(
            serde_json::to_value(before)?,
            serde_json::to_value(chats.sidebar.subscribe(false).await?.0)?
        );
        Ok(())
    }
    #[tokio::test]
    async fn reconnect_snapshots_only_active_or_unread_without_replaying_alerts() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        let project = Uuid::new_v4();
        seed_project(&chats.db, project).await?;
        let c = chats.create("test", Some(project)).await?;
        let (empty, _) = chats.sidebar.subscribe(true).await?;
        assert!(matches!(empty, ActivityEvent::Snapshot{activities,..} if activities.is_empty()));
        start(&c).await?;
        // Older persisted activity JSON lacks the project key.
        sqlx::query("UPDATE conversations SET activity=(activity::jsonb - 'project')::text WHERE id=$1")
            .bind(c.id.to_string())
            .execute(&chats.sidebar.db.pool)
            .await?;
        let (active, _) = chats.sidebar.subscribe(true).await?;
        assert_eq!(serde_json::to_value(&active)?["activities"][0]["project"], json!(project));
        assert!(
            matches!(active, ActivityEvent::Snapshot{activities,..} if activities.len()==1 && activities[0].state==Phase::Running)
        );
        c.finish(Some(TurnOutcome::Completed)).await?;
        let (done, mut rx) = chats.sidebar.subscribe(true).await?;
        assert!(
            matches!(done, ActivityEvent::Snapshot{activities,..} if activities.len()==1 && activities[0].result_seq==1)
        );
        assert!(rx.is_empty());
        c.mark_read(1).await?;
        assert!(matches!(rx.try_recv()?, ActivityEvent::Changed { notify: None, .. }));
        let (read, _) = chats.sidebar.subscribe(true).await?;
        assert!(matches!(read, ActivityEvent::Snapshot{activities,..} if activities.is_empty()));
        Ok(())
    }

    #[tokio::test]
    async fn several_questions_are_answered_once_and_recorded() -> Result<()> {
        use unum_proto::client::{Question, QuestionAnswer};
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db).await?;
        let c = chats.create("test", None).await?;
        start(&c).await?;
        let tmp = tempfile::tempdir()?;
        let (vault, _) = Vault::open(tmp.path().to_owned(), None, None).await?;
        let q = |text: &str, multiple| Question {
            question: text.into(),
            options: vec!["a".into(), "b".into()],
            multiple,
            other: true,
        };
        let ask = c.ask(RequestKind::Questions { questions: vec![q("one", false), q("many", true)] });
        let answer = async {
            let id = loop {
                if let Some(id) = c.with(|st| st.waiting.keys().next().copied()) {
                    break id;
                }
                tokio::task::yield_now().await;
            };
            let wrong = vec![QuestionAnswer { selected: vec![0, 1], other: None }, QuestionAnswer::default()];
            assert!(c.respond(&vault, id, RequestResponse::Answers { answers: wrong }).await.is_err());
            assert!(c.respond(&vault, id, RequestResponse::Choose { option: 0 }).await.is_err());
            let answers = vec![
                QuestionAnswer::default(),
                QuestionAnswer { selected: vec![1, 0], other: Some("c".into()) },
            ];
            c.respond(&vault, id, RequestResponse::Answers { answers }).await
        };
        let (response, answered) =
            tokio::time::timeout(std::time::Duration::from_secs(5), async { tokio::join!(ask, answer) })
                .await?;
        answered?;
        let expected =
            vec![QuestionAnswer::default(), QuestionAnswer { selected: vec![0, 1], other: Some("c".into()) }];
        assert!(matches!(response, Some(Answer::Answers(ref a)) if *a == expected));
        let state = c.with(|st| {
            st.stored.items.iter().find_map(|i| match i {
                TranscriptItem::Request { state, .. } => Some(state.clone()),
                _ => None,
            })
        });
        assert!(matches!(state, Some(RequestState::Replied { answers }) if answers == expected));
        Ok(())
    }
}
