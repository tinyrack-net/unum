use super::*;
use unum_proto::client::{ActivityEvent, ActivityNotification};

/// Commits may proceed concurrently. A new subscription takes an exclusive
/// barrier across the database snapshot and receiver registration so that no
/// committed notification is lost or replayed. Always acquire before a DB connection.
pub struct Sidebar {
    db: Db,
    pub(super) publication: RwLock<()>,
    events: broadcast::Sender<ActivityEvent>,
}

impl Sidebar {
    pub(super) fn new(db: Db) -> Self {
        Self { db, publication: Default::default(), events: broadcast::channel(512).0 }
    }

    pub async fn subscribe(
        &self,
        sparse: bool,
    ) -> Result<(ActivityEvent, broadcast::Receiver<ActivityEvent>)> {
        let _snapshot = self.publication.write().await;
        let sql = if sparse {
            "SELECT id, activity FROM conversations WHERE archived_at IS NULL AND scheduled=0 AND (running<>0 OR unread<>0)"
        } else {
            "SELECT id, activity FROM conversations WHERE archived_at IS NULL AND scheduled=0"
        };
        let rows = sqlx::query(sql).fetch_all(&self.db.pool).await?;
        let rx = self.events.subscribe();
        drop(_snapshot);
        let mut activities = Vec::with_capacity(rows.len());
        for row in rows {
            activities.push(activity_from(&row, row.try_get::<String, _>("id")?.parse()?)?);
        }
        Ok((ActivityEvent::Snapshot { activities }, rx))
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
        let _ = self.events.send(ActivityEvent::Removed { id });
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
        let _publication = self.sidebar.publication.read().await;
        sqlx::query("UPDATE conversations SET activity=$1, unread=$3 WHERE id=$2")
            .bind(serde_json::to_string(&status)?)
            .bind(self.id.to_string())
            .bind(i64::from(status.result_seq > status.read_seq))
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
        let route = TurnModel { provider: Uuid::nil(), model: "mock".into(), context_window: None };
        prepare_turn(c, "question".into(), None, route, false, vec![]).await
    }

    fn changed(
        rx: &mut broadcast::Receiver<ActivityEvent>,
        state: Phase,
        expected: Option<Notify>,
    ) -> ConversationActivity {
        let ActivityEvent::Changed { activity, notify, .. } = rx.try_recv().unwrap() else { panic!() };
        assert_eq!(notify, expected);
        assert_eq!(activity.state, state);
        activity
    }

    #[tokio::test]
    async fn live_requests_results_read_and_removal() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let chats = Conversations::load(db.clone()).await?;
        let (snapshot, mut rx) = chats.sidebar.subscribe(false).await?;
        assert_eq!(serde_json::to_value(snapshot)?, json!({"type":"snapshot","activities":[]}));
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
        let (snapshot, _) = restored.sidebar.subscribe(false).await?;
        assert_eq!(serde_json::to_value(snapshot)?, json!({"type":"snapshot","activities":[read]}));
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
            let (snapshot, rx) = restored.sidebar.subscribe(false).await?;
            assert_eq!(
                serde_json::to_value(snapshot)?,
                json!({"type":"snapshot","activities":[{
                    "id":c.id,"state":"idle","outcome":"interrupted","result_seq":1,"read_seq":0,
                    "turn_id":null,"started_at_ms":null,"revision":2
                }]})
            );
            assert!(rx.is_empty());
        }
        Ok(())
    }

    #[tokio::test]
    async fn uncommitted_finish_is_not_visible() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("test", None).await?;
        start(&c).await?;
        let (before, rx) = chats.sidebar.subscribe(false).await?;
        sqlx::query(
            "CREATE TRIGGER reject BEFORE UPDATE ON conversations BEGIN SELECT RAISE(FAIL, 'test'); END",
        )
        .execute(&db.pool)
        .await?;
        assert!(c.finish(Some(TurnOutcome::Completed)).await.is_err());
        assert!(rx.is_empty());
        assert_eq!(
            serde_json::to_value(before)?,
            serde_json::to_value(chats.sidebar.subscribe(false).await?.0)?
        );
        Ok(())
    }
    #[tokio::test]
    async fn reconnect_snapshots_only_active_or_unread_without_replaying_alerts() -> Result<()> {
        let chats = Conversations::load(Db::connect("sqlite::memory:").await?).await?;
        let c = chats.create("test", None).await?;
        let (empty, _) = chats.sidebar.subscribe(true).await?;
        assert!(matches!(empty, ActivityEvent::Snapshot{activities} if activities.is_empty()));
        start(&c).await?;
        let (active, _) = chats.sidebar.subscribe(true).await?;
        assert!(
            matches!(active, ActivityEvent::Snapshot{activities} if activities.len()==1 && activities[0].state==Phase::Running)
        );
        c.finish(Some(TurnOutcome::Completed)).await?;
        let (done, mut rx) = chats.sidebar.subscribe(true).await?;
        assert!(
            matches!(done, ActivityEvent::Snapshot{activities} if activities.len()==1 && activities[0].result_seq==1)
        );
        assert!(rx.is_empty());
        c.mark_read(1).await?;
        assert!(matches!(rx.try_recv()?, ActivityEvent::Changed { notify: None, .. }));
        let (read, _) = chats.sidebar.subscribe(true).await?;
        assert!(matches!(read, ActivityEvent::Snapshot{activities} if activities.is_empty()));
        Ok(())
    }
}
