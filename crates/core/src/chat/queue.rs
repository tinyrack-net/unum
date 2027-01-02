//! Queue edits, direct admission, steering and completion share `save`. Never
//! hold that lock during an agent run. A wakeup is only a hint: recheck the
//! head under the lock, even for a submit racing a previous turn's finish.
use super::*;
use anyhow::ensure;
use sha2::{Digest, Sha256};
use unum_proto::client::{PendingMessage, QueueAction, QueueMode};

#[derive(Clone, Default)]
pub(super) struct Queue {
    // Ephemeral routing hint only; never persist or expose session ids.
    sessions: HashMap<Uuid, Uuid>,
    // A one-shot handoff, not a persistent auto-resume. Recovery keeps the
    // ordered messages but requires explicit resume, like any other queue.
    pub(super) interrupt: Option<Uuid>,
    revision: u64,
    pub(super) paused: bool,
    pub(super) pending: Vec<PendingMessage>,
}

impl Queue {
    pub(super) async fn load(db: &Db, id: Uuid) -> Result<Self> {
        let Some(row) =
            sqlx::query("SELECT revision,paused,pending FROM conversation_queues WHERE conversation_id=$1 AND owner_id=$2")
                .bind(id.to_string()).bind(db.owner.to_string())
                .fetch_optional(&db.pool)
                .await?
        else {
            return Ok(Self::default());
        };
        Ok(Self {
            sessions: HashMap::new(),
            interrupt: None,
            revision: row.try_get::<i64, _>("revision")?.try_into()?,
            paused: row.try_get::<i64, _>("paused")? != 0,
            pending: serde_json::from_str(&row.try_get::<String, _>("pending")?)?,
        })
    }
    pub(super) fn event(&self) -> CoreToClient {
        CoreToClient::QueueChanged {
            revision: self.revision,
            paused: self.paused,
            pending: self.pending.clone(),
        }
    }
    async fn write(&mut self, conn: &mut sqlx::PgConnection, owner: Uuid, id: Uuid) -> Result<()> {
        self.revision += 1;
        let result=sqlx::query("INSERT INTO conversation_queues(conversation_id,revision,paused,pending,owner_id) VALUES ($1,$2,$3,$4,$5) ON CONFLICT(conversation_id) DO UPDATE SET revision=excluded.revision, paused=excluded.paused, pending=excluded.pending WHERE conversation_queues.owner_id=excluded.owner_id")
            .bind(id.to_string()).bind(self.revision as i64).bind(i64::from(self.paused)).bind(serde_json::to_string(&self.pending)?).bind(owner.to_string())
            .execute(conn).await?;
        ensure!(result.rows_affected() == 1, "Conversation unavailable");
        Ok(())
    }
}

pub(super) struct Promotion {
    queue: Queue,
    entries: Vec<Promoted>,
    steer: bool,
}

struct Promoted {
    id: Uuid,
    attachment_refs: Vec<Uuid>,
    item: TranscriptItem,
    message: Message,
}

impl Promotion {
    pub(super) fn stage(&self, delta: &mut entries::Delta, extra: &mut Vec<TranscriptItem>) -> Result<()> {
        for entry in &self.entries {
            delta.stage_user(&entry.item, &entry.message)?;
            extra.push(entry.item.clone());
        }
        Ok(())
    }
    pub(super) async fn write(
        &mut self,
        conn: &mut sqlx::PgConnection,
        owner: Uuid,
        chat: Uuid,
    ) -> Result<bool> {
        let mut uploads = false;
        self.queue.write(conn, owner, chat).await?;
        for entry in &self.entries {
            let TranscriptItem::User { attachments, .. } = &entry.item else { unreachable!() };
            for file in attachments {
                if entry.attachment_refs.contains(&file.id) {
                    // A reference can expire or be deleted while waiting in the queue.
                    crate::attachments::Attachments::visible(conn, owner, chat, file.id).await?;
                    continue;
                }
                uploads = true;
                sqlx::query("UPDATE attachments SET conversation_id=$1,queued_for=NULL,created_at=$2 WHERE id=$3 AND owner_id=$4 AND queued_for=$1 AND removal='' RETURNING id")
                    .bind(chat.to_string()).bind(now() as i64).bind(file.id.to_string()).bind(owner.to_string()).fetch_one(&mut *conn).await?;
            }
        }
        Ok(uploads)
    }
    pub(super) fn publish(self, c: &Conversation, st: &mut State) {
        st.stored.usage = None;
        st.stream = Default::default();
        st.revision += 1;
        c.publish_queue(st, self.queue);
        for Promoted { id, item, message, .. } in self.entries {
            st.stored.history.push(message);
            c.emit_locked(st, CoreToClient::QueueApplied { id, item, steer: self.steer });
        }
    }
}

impl Conversation {
    // Called under `save`. Steering skips ordinary follow-ups. At idle, even
    // leftover steers are follow-ups. Never pass a held item in the selected FIFO.
    async fn promotion(&self, route: Option<TurnModel>, steer: bool) -> Result<Option<Promotion>> {
        let mut count = self.with(|st| {
            let held = st.queue_edit.map(|(id, _)| id);
            st.queue.pending.iter().filter(|m| !steer || m.steer).take_while(|m| Some(m.id) != held).count()
        });
        if count == 0 {
            return Ok(None);
        }
        let mut queue = self.editable_queue()?;
        if !steer && queue.interrupt.take().is_some() {
            count = 1;
        } else if count > 1 {
            let settings = self.db.chat_settings().await?;
            let mode = if steer { settings.steering_mode } else { settings.follow_up_mode };
            if matches!(mode, QueueMode::OneAtATime) {
                count = 1;
            }
        }
        let mut entries = Vec::with_capacity(count);
        for pending in queue.pending.extract_if(.., |m| !steer || m.steer).take(count) {
            let PendingMessage { id, text, attachments, attachment_refs, .. } = pending;
            queue.sessions.remove(&id);
            entries.push(Promoted {
                id,
                attachment_refs,
                message: user_message(&text, &attachments)?,
                item: TranscriptItem::User { text, attachments, route: route.clone() },
            });
        }
        Ok(Some(Promotion { queue, entries, steer }))
    }
    fn publish_queue(&self, st: &mut State, queue: Queue) {
        st.queue = queue;
        self.emit_locked(st, st.queue.event());
    }
    fn editable_queue(&self) -> Result<Queue> {
        self.with(|st| {
            ensure!(!self.ephemeral && !st.deleted && !st.stored.scheduled, "Conversation unavailable");
            Ok(st.queue.clone())
        })
    }
    async fn commit_queue(
        &self,
        mut tx: sqlx::Transaction<'_, sqlx::Postgres>,
        mut queue: Queue,
    ) -> Result<()> {
        queue.write(&mut tx, self.db.owner, self.id).await?;
        tx.commit().await?;
        self.with(|st| self.publish_queue(st, queue));
        Ok(())
    }
    pub(crate) async fn queue_add(
        &self,
        id: Uuid,
        text: String,
        ids: Vec<Uuid>,
        mut attachment_refs: Vec<Uuid>,
        mode: SendMode,
        session: Uuid,
    ) -> Result<()> {
        let _guard = self.save.lock().await;
        let mut queue = self.editable_queue()?;
        ensure!(!text.trim().is_empty() || !ids.is_empty(), "Message is empty");
        // Preserve pre-reference receipts and treat the reference subset as unordered.
        ensure!(attachment_refs.len() <= ids.len(), "Invalid attachment references");
        attachment_refs.sort_unstable();
        let steer = mode == SendMode::Steer;
        let payload = if mode == SendMode::Interrupt {
            serde_json::to_vec(&(&text, &ids, mode, &attachment_refs))?
        } else if attachment_refs.is_empty() {
            serde_json::to_vec(&(&text, &ids, steer))?
        } else {
            serde_json::to_vec(&(&text, &ids, steer, &attachment_refs))?
        };
        let digest = hex::encode(Sha256::digest(payload));
        let mut tx = self.db.pool.begin().await?;
        let existing = sqlx::query_scalar::<_, String>(
            "SELECT digest FROM queue_receipts WHERE conversation_id=$1 AND id=$2 AND owner_id=$3",
        )
        .bind(self.id.to_string())
        .bind(id.to_string())
        .bind(self.db.owner.to_string())
        .fetch_optional(&mut *tx)
        .await?;
        if let Some(previous) = existing {
            ensure!(previous == digest, "Message ID already used");
            return Ok(());
        }
        ensure!(
            queue.pending.len() < 100
                && queue.pending.iter().map(|m| m.text.len()).sum::<usize>() + text.len() <= 1024 * 1024,
            "Queue is full"
        );
        let attachments = crate::attachments::Attachments::reserve(
            &mut tx,
            self.db.owner,
            self.id,
            &ids,
            &attachment_refs,
            true,
        )
        .await?;
        sqlx::query("INSERT INTO queue_receipts(conversation_id,id,digest,owner_id) VALUES ($1,$2,$3,$4)")
            .bind(self.id.to_string())
            .bind(id.to_string())
            .bind(digest)
            .bind(self.db.owner.to_string())
            .execute(&mut *tx)
            .await?;
        queue.sessions.insert(id, session);
        let message = PendingMessage { id, text, attachments, attachment_refs, steer };
        if mode == SendMode::Interrupt {
            queue.pending.insert(0, message);
            queue.interrupt = Some(id);
        } else {
            queue.pending.push(message);
        }
        self.commit_queue(tx, queue).await?;
        // Only a newly committed receipt can stop work. Still under `save`,
        // finish cannot race past us or cancel the replacement on a retry.
        if mode == SendMode::Interrupt && self.with(|st| st.activity.is_some()) {
            self.stop.send_replace(true);
        }
        Ok(())
    }
    // Open and socket teardown release their own reservation only. Normal
    // delivery must recheck the persisted pause flag after every release.
    pub(crate) fn release_queue_edit(&self, owner: Uuid) -> bool {
        self.with(|st| st.queue_edit.take_if(|(_, socket)| *socket == owner).is_some())
    }
    pub(crate) async fn queue_change(
        &self,
        owner: Uuid,
        revision: u64,
        action: QueueAction,
        id: Option<Uuid>,
        text: Option<String>,
        index: Option<usize>,
    ) -> Result<()> {
        let _guard = self.save.lock().await;
        let mut queue = self.editable_queue()?;
        if matches!(action, QueueAction::CancelEdit) {
            if self.with(|st| st.queue_edit == id.map(|i| (i, owner))) {
                self.release_queue_edit(owner);
            }
            return Ok(());
        }
        ensure!(queue.revision == revision, "Queue changed. Try again.");
        let pos = || queue.pending.iter().position(|m| Some(m.id) == id).context("Message no longer queued");
        if let Some(priority) = queue.interrupt {
            ensure!(
                id != Some(priority) && !(matches!(action, QueueAction::Move) && index == Some(0)),
                "Interrupt pending"
            );
        }
        if matches!(action, QueueAction::BeginEdit) {
            let item = queue.pending[pos()?].id;
            return self.with(|st| {
                ensure!(st.queue_edit.is_none(), "Queue changed. Try again.");
                st.queue_edit = Some((item, owner));
                Ok(())
            });
        }
        if let Some((held, socket)) = self.with(|st| st.queue_edit)
            && id == Some(held)
        {
            ensure!(owner == socket && matches!(action, QueueAction::Edit), "Queue changed. Try again.");
        }
        let mut tx = self.db.pool.begin().await?;
        match action {
            QueueAction::BeginEdit | QueueAction::CancelEdit => unreachable!(),
            QueueAction::Pause => {
                queue.paused = true;
                queue.interrupt = None;
            }
            QueueAction::Resume => queue.paused = false,
            QueueAction::Move => {
                let to = index.filter(|i| *i < queue.pending.len()).context("Invalid queue position")?;
                let item = queue.pending.remove(pos()?);
                queue.pending.insert(to, item);
            }
            QueueAction::Steer => {
                let i = pos()?;
                queue.pending[i].steer = true;
            }
            QueueAction::Edit => {
                let i = pos()?;
                let text = text.context("Missing message")?;
                ensure!(
                    !text.trim().is_empty() || !queue.pending[i].attachments.is_empty(),
                    "Message is empty"
                );
                queue.pending[i].text = text;
                ensure!(
                    queue.pending.iter().map(|m| m.text.len()).sum::<usize>() <= 1024 * 1024,
                    "Queue is full"
                );
            }
            QueueAction::Remove => {
                let item = queue.pending.remove(pos()?);
                queue.sessions.remove(&item.id);
                for file in item.attachments {
                    if item.attachment_refs.contains(&file.id) {
                        continue;
                    }
                    sqlx::query("UPDATE attachments SET queued_for=NULL WHERE id=$1 AND queued_for=$2 AND owner_id=$3")
                        .bind(file.id.to_string())
                        .bind(self.id.to_string()).bind(self.db.owner.to_string())
                        .execute(&mut *tx)
                        .await?;
                }
                if queue.pending.is_empty() {
                    queue.paused = false;
                }
            }
        }
        self.commit_queue(tx, queue).await?;
        if matches!(action, QueueAction::Edit) && self.with(|st| st.queue_edit == id.map(|i| (i, owner))) {
            self.release_queue_edit(owner);
        }
        Ok(())
    }
    pub(super) async fn pause_locked(&self) -> Result<()> {
        let Some(mut queue) = self.with(|st| {
            (!st.deleted
                && (!st.queue.paused || st.queue.interrupt.is_some())
                && !st.queue.pending.is_empty())
            .then(|| st.queue.clone())
        }) else {
            return Ok(());
        };
        queue.interrupt = None;
        queue.paused = true;
        let save = async { self.commit_queue(self.db.pool.begin().await?, queue).await }.await;
        if save.is_err() {
            // Keep the live queue fail-closed. Startup also pauses pending rows.
            self.with(|st| {
                st.queue.interrupt = None;
                st.queue.paused = true;
                self.emit_locked(st, st.queue.event());
                self.emit_locked(
                    st,
                    CoreToClient::QueueError { message: "Could not save queue pause".into() },
                );
            });
        }
        save
    }
    pub(crate) async fn stop_queue(&self) -> Result<()> {
        let guard = self.save.lock().await;
        let stop = self.stop_foreground_locked(&guard).await;
        self.pause_goal_locked(&guard, "Stopped by user").await?;
        stop
    }
    pub(super) async fn stop_foreground_locked(
        &self,
        _guard: &tokio::sync::MutexGuard<'_, ()>,
    ) -> Result<()> {
        // The composer stops only the foreground turn. Independent workers
        // retain their own cancellation handles, including pending approvals.
        self.with(|st| {
            // Stop can arrive after TurnDone but before an already posted wake.
            st.hold_reports = true;
            if st.activity.is_some() {
                self.stop.send_replace(true);
            }
        });
        self.pause_locked().await
    }
    pub(crate) async fn apply_steering(&self) -> Result<bool> {
        if !self.with(|st| st.queue.pending.iter().any(|m| m.steer)) {
            return Ok(false);
        }
        let guard = self.save.lock().await;
        if self.with(|st| st.deleted || st.activity.is_none() || st.queue.paused || *self.stop.borrow()) {
            return Ok(false);
        }
        let Some(promotion) = self.promotion(self.route(), true).await? else {
            return Ok(false);
        };
        self.save_locked(&guard, None, &[], None, Some(promotion)).await?;
        Ok(true)
    }
    fn ready(&self) -> bool {
        self.with(|st| {
            !st.deleted
                && st.activity.is_none()
                && (!st.queue.paused || st.queue.interrupt.is_some())
                && st
                    .queue
                    .pending
                    .first()
                    .is_some_and(|head| !st.queue_edit.is_some_and(|(id, _)| id == head.id))
        })
    }
    pub(super) fn report_ready(&self) -> bool {
        self.with(|st| {
            !st.deleted
                && !st.hold_reports
                && st.activity.is_none()
                && !st.stored.scheduled
                && !st.stored.reports.is_empty()
                && st.queue.interrupt.is_none()
                && (st.queue.paused || st.queue.pending.is_empty())
                && !*self.stop.borrow()
        })
    }
    // Treat wakeups as hints. Recheck both queues and resolve the current
    // model only once, under the admission lock, even with simultaneous wakes.
    pub(super) async fn next_turn<T>(
        &self,
        resolve: impl Future<Output = Result<(T, TurnModel)>>,
    ) -> Result<Option<(T, Option<Uuid>)>> {
        let guard = self.save.lock().await;
        let report = self.report_ready();
        if !report && !self.ready() {
            return Ok(None);
        }
        let attempt = async {
            let (deps, route) = resolve.await?;
            let (promotion, session) = if report {
                // No synthetic user entry, receipt, attachment or device session.
                (None, None)
            } else {
                let Some(batch) = self.promotion(Some(route), false).await? else { return Ok(None) };
                let session = self.with(|st| st.queue.sessions.get(&batch.entries[0].id).copied());
                (Some(batch), session)
            };
            prepare_locked(self, &guard, None, false, None, promotion).await?;
            Ok::<_, anyhow::Error>(Some((deps, session)))
        }
        .await;
        if let Err(e) = &attempt {
            // Do not hammer a missing model or retry an uncertain admission.
            self.with(|st| st.hold_reports = true);
            if report {
                self.notify(CoreToClient::Error { message: e.to_string() });
            } else {
                self.pause_locked().await?;
                self.notify(CoreToClient::QueueError { message: e.to_string() });
            }
        }
        attempt
    }
    pub(crate) fn wake_queue(self: &Arc<Self>, app: &Arc<crate::UserScope>) {
        let active = app.active.subscribe();
        if app.owner != self.db.owner || !*active.borrow() || (!self.ready() && !self.report_ready()) {
            return;
        }
        let (conv, app) = (self.clone(), app.clone());
        tokio::spawn(async move {
            if active.has_changed().unwrap_or(true) {
                return;
            }
            match conv.next_turn(crate::api::queue_deps(&app, &conv)).await {
                Ok(Some((mut deps, session))) => {
                    if active.has_changed().unwrap_or(true) {
                        conv.stop();
                    }
                    deps.session = session;
                    let _ = execute_turn(conv, deps, None, None).await;
                }
                Err(e) => warn!("queue admission failed: {e:#}"),
                Ok(None) => {}
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use unum_proto::client::ChatSettingsPatch;

    fn route() -> TurnModel {
        TurnModel {
            agent_id: None,
            provider: Uuid::nil(),
            model: "mock".into(),
            context_window: None,
            effort: None,
        }
    }
    async fn start(c: &Conversation) -> Result<()> {
        prepare_turn(c, "first".into(), None, route(), false, vec![]).await
    }

    async fn direct(c: &Conversation, ids: Vec<Uuid>, refs: Vec<Uuid>) -> Result<()> {
        let input = Direct { text: "again".into(), route: route(), ids, refs };
        prepare_input(c, None, false, input).await
    }

    async fn enqueue(c: &Conversation, text: &str, steer: bool) -> Result<Uuid> {
        let id = Uuid::new_v4();
        c.queue_add(
            id,
            text.into(),
            vec![],
            vec![],
            if steer { SendMode::Steer } else { SendMode::FollowUp },
            id,
        )
        .await?;
        Ok(id)
    }

    #[tokio::test]
    async fn interrupt_commits_before_stop_and_replay_cannot_stop_replacement() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        db.patch_chat_settings(ChatSettingsPatch {
            follow_up_mode: Some(QueueMode::All),
            ..Default::default()
        })
        .await?;
        let c = Conversations::load(db).await?.create("test", None).await?;
        start(&c).await?;
        let later = enqueue(&c, "later", false).await?;
        let id = Uuid::new_v4();
        let send = |files| c.queue_add(id, "now".into(), files, vec![], SendMode::Interrupt, id);
        assert!(send(vec![Uuid::new_v4()]).await.is_err());
        assert!(!*c.stop.borrow());
        let (a, b) = tokio::join!(send(vec![]), send(vec![]));
        a?;
        b?;
        assert!(*c.stop.borrow());
        let wake = || c.next_turn(async { Ok(((), route())) });
        assert!(wake().await?.is_none());
        c.finish(Some(TurnOutcome::Completed)).await?;
        let (a, b) = tokio::join!(biased; wake(), wake());
        assert_eq!(a?, Some(((), Some(id))));
        assert!(b?.is_none());
        send(vec![]).await?;
        assert!(c.queue_add(id, "now".into(), vec![], vec![], SendMode::FollowUp, id).await.is_err());
        assert!(!*c.stop.borrow());
        assert_eq!(
            c.open()
                .items
                .iter()
                .filter_map(|item| match item {
                    TranscriptItem::User { text, .. } => Some(text.as_str()),
                    _ => None,
                })
                .collect::<Vec<_>>(),
            ["first", "now"]
        );
        c.finish(Some(TurnOutcome::Completed)).await?;
        assert_eq!(wake().await?, Some(((), Some(later))));
        Ok(())
    }

    #[tokio::test]
    async fn interrupt_after_finish_bypasses_pause_once_but_explicit_stop_wins() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let c = Conversations::load(db).await?.create("test", None).await?;
        start(&c).await?;
        let later = enqueue(&c, "later", true).await?;
        c.finish(Some(TurnOutcome::Stopped)).await?;
        let send = |id| c.queue_add(id, "now".into(), vec![], vec![], SendMode::Interrupt, id);
        let id = Uuid::new_v4();
        send(id).await?;
        let wake = || c.next_turn(async { Ok(((), route())) });
        assert_eq!(wake().await?, Some(((), Some(id))));
        assert!(!c.apply_steering().await?);
        c.finish(Some(TurnOutcome::Completed)).await?;
        assert!(wake().await?.is_none());
        let second = Uuid::new_v4();
        send(second).await?;
        c.stop_queue().await?;
        assert!(wake().await?.is_none());
        let queue = c.editable_queue()?;
        assert!(queue.paused);
        assert_eq!(queue.pending.iter().map(|m| m.id).collect::<Vec<_>>(), [second, later]);
        Ok(())
    }

    #[tokio::test]
    async fn steering_batches_respect_fifo_holds_and_live_mode_changes() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let c = Conversations::load(db.clone()).await?.create("test", None).await?;
        start(&c).await?;
        let a = enqueue(&c, "A", true).await?;
        let later = enqueue(&c, "later", false).await?;
        let b = enqueue(&c, "B", true).await?;
        let held = enqueue(&c, "C", true).await?;
        let last = enqueue(&c, "D", true).await?;
        let owner = Uuid::new_v4();
        c.queue_change(owner, 5, QueueAction::BeginEdit, Some(held), None, None).await?;
        let mut events = c.open().events;
        assert!(c.apply_steering().await?);
        assert!(!c.apply_steering().await?);
        assert!(matches!(events.try_recv()?, CoreToClient::QueueChanged { revision: 6, pending, .. }
            if pending.iter().map(|m| m.id).collect::<Vec<_>>() == [later, held, last]));
        for expected in [a, b] {
            assert!(
                matches!(events.try_recv()?, CoreToClient::QueueApplied { id, steer: true, .. } if id == expected)
            );
        }
        assert!(events.try_recv().is_err());
        assert_eq!(c.editable_queue()?.sessions.len(), 3);
        db.patch_chat_settings(ChatSettingsPatch {
            steering_mode: Some(QueueMode::OneAtATime),
            ..Default::default()
        })
        .await?;
        c.queue_change(owner, 6, QueueAction::Edit, Some(held), Some("edited".into()), None).await?;
        assert!(c.apply_steering().await?);
        let q = Queue::load(&db, c.id).await?;
        assert_eq!(q.pending.iter().map(|m| m.id).collect::<Vec<_>>(), [later, last]);
        assert!(c.apply_steering().await?);
        c.finish(Some(TurnOutcome::Completed)).await?;
        let restored = Conversations::load(db).await?.get(c.id).await?.unwrap();
        let history = restored.active_history().2;
        assert_eq!(
            history.iter().map(|m| m.content.as_deref().unwrap()).collect::<Vec<_>>(),
            ["first", "A", "B", "edited", "D"]
        );
        assert_eq!(entries::users(&restored.open().items), 5);
        Ok(())
    }

    #[tokio::test]
    async fn follow_up_all_uses_head_session_and_stops_at_edit() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let c = Conversations::load(db.clone()).await?.create("test", None).await?;
        let head = enqueue(&c, "first", false).await?;
        let second = enqueue(&c, "leftover steer", true).await?;
        let held = enqueue(&c, "held", false).await?;
        let last = enqueue(&c, "last", false).await?;
        db.patch_chat_settings(ChatSettingsPatch {
            follow_up_mode: Some(QueueMode::All),
            ..Default::default()
        })
        .await?;
        let owner = Uuid::new_v4();
        c.queue_change(owner, 4, QueueAction::BeginEdit, Some(held), None, None).await?;
        let mut events = c.open().events;
        let wake = || c.next_turn(async { Ok(((), route())) });
        let (first, concurrent) = tokio::join!(biased; wake(), wake());
        assert_eq!(first?, Some(((), Some(head))));
        assert!(concurrent?.is_none());
        assert!(matches!(events.try_recv()?, CoreToClient::QueueChanged { revision: 5, .. }));
        for expected in [head, second] {
            assert!(
                matches!(events.try_recv()?, CoreToClient::QueueApplied { id, steer: false, item: TranscriptItem::User {route: Some(model), ..} } if id == expected && model.model == "mock")
            );
        }
        assert!(matches!(events.try_recv()?, CoreToClient::Activity { .. }));
        assert_eq!(c.editable_queue()?.sessions, HashMap::from([(held, held), (last, last)]));
        c.finish(Some(TurnOutcome::Completed)).await?;
        assert!(wake().await?.is_none());
        assert!(c.release_queue_edit(owner));
        assert_eq!(wake().await?, Some(((), Some(held))));
        assert!(c.editable_queue()?.sessions.is_empty());
        c.finish(Some(TurnOutcome::Completed)).await?;
        let restored = Conversations::load(db).await?.get(c.id).await?.unwrap();
        assert_eq!(restored.active_history().2.len(), 4);
        assert_eq!(entries::users(&restored.open().items), 4);
        assert!(restored.editable_queue()?.pending.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn late_invalid_reference_rolls_back_entire_follow_up_batch() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        db.patch_chat_settings(ChatSettingsPatch {
            follow_up_mode: Some(QueueMode::All),
            ..Default::default()
        })
        .await?;
        let files =
            crate::attachments::Attachments::new(db.clone(), Arc::new(object_store::memory::InMemory::new()));
        let c = Conversations::load(db.clone()).await?.create("test", None).await?;
        let old = files.upload("old.txt", vec![1]).await?.id;
        let fresh = files.upload("new.txt", vec![2]).await?.id;
        direct(&c, vec![old], vec![]).await?;
        c.finish(Some(TurnOutcome::Completed)).await?;
        let (a, b) = (Uuid::new_v4(), Uuid::new_v4());
        c.queue_add(a, "upload".into(), vec![fresh], vec![], SendMode::FollowUp, a).await?;
        c.queue_add(b, "reuse".into(), vec![old], vec![old], SendMode::FollowUp, b).await?;
        files.remove(old).await?;
        let mut events = c.open().events;
        assert!(c.next_turn(async { Ok(((), route())) }).await.is_err());
        while let Ok(event) = events.try_recv() {
            assert!(!matches!(event, CoreToClient::QueueApplied { .. }));
        }
        let q = Queue::load(&db, c.id).await?;
        assert!(q.paused);
        assert_eq!(q.pending.iter().map(|m| m.id).collect::<Vec<_>>(), [a, b]);
        assert_eq!(c.editable_queue()?.sessions.len(), 2);
        assert!(files.get(c.id, fresh).await.is_err());
        assert!(!files.discard(fresh).await?);
        assert_eq!(c.active_history().2.len(), 1);
        let restored = Conversations::load(db).await?.get(c.id).await?.unwrap();
        assert_eq!(entries::users(&restored.open().items), 1);
        Ok(())
    }

    #[tokio::test]
    async fn reattach_direct_preserves_order_images_and_branch_visibility() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let files =
            crate::attachments::Attachments::new(db.clone(), Arc::new(object_store::memory::InMemory::new()));
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("test", None).await?;
        let mut bytes = std::io::Cursor::new(Vec::new());
        image::DynamicImage::new_rgba8(12, 7).write_to(&mut bytes, image::ImageFormat::Png)?;
        let image = files.stage("image.png", bytes.into_inner()).await?;
        let old = files.upload("first.txt", vec![1]).await?;
        direct(&c, vec![old.id], vec![]).await?;
        c.show_attachments(std::slice::from_ref(&image)).await?;
        c.finish(Some(TurnOutcome::Completed)).await?;
        let fork = serde_json::from_value(serde_json::json!({"turn":0,"regenerate":false}))?;
        let child = chats.branch(&c, &fork, &files).await?;
        let later = files.upload("later.txt", vec![2]).await?;
        direct(&c, vec![later.id], vec![]).await?;
        c.finish(Some(TurnOutcome::Completed)).await?;
        let fresh = files.upload("new.txt", vec![3]).await?;
        for (ids, refs) in [
            (vec![old.id], vec![]),
            (vec![old.id], vec![image.id]),
            (vec![old.id, image.id], vec![old.id, old.id]),
            (vec![old.id, old.id], vec![old.id]),
            (vec![fresh.id], vec![fresh.id]),
            (vec![fresh.id, later.id], vec![later.id]),
        ] {
            assert!(direct(&child, ids, refs).await.is_err());
        }
        let ids = vec![image.id, fresh.id, old.id];
        let refs = vec![old.id, image.id];
        sqlx::query(
            "CREATE TRIGGER fail BEFORE INSERT ON conversation_entries
             FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('test')",
        )
        .execute(&db.pool)
        .await?;
        assert!(direct(&child, ids.clone(), refs.clone()).await.is_err());
        sqlx::query("DROP TRIGGER fail ON conversation_entries").execute(&db.pool).await?;
        assert_eq!(child.active_history().2.len(), 1);
        assert!(files.get(child.id, fresh.id).await.is_err());
        direct(&child, ids.clone(), refs).await?;
        child.finish(Some(TurnOutcome::Completed)).await?;
        let restored = Conversations::load(db).await?.get(child.id).await?.unwrap();
        assert!(
            matches!(restored.open().items.last(), Some(TranscriptItem::User { attachments, .. }) if attachments.iter().map(|a| a.id).collect::<Vec<_>>() == ids)
        );
        let mut history = restored.active_history().2;
        let last = history.last().unwrap();
        assert_eq!(last.media.len(), 1);
        assert_eq!(last.media[0].attachment, image.id);
        assert!(last.media[0].data.is_none());
        let content = last.content.as_ref().unwrap();
        assert!(content.find("image.png").unwrap() < content.find("new.txt").unwrap());
        assert!(content.find("new.txt").unwrap() < content.find("first.txt").unwrap());
        crate::media::hydrate(&files, &mut history, None).await?;
        assert!(history.last().unwrap().media[0].data.is_some());
        let timeline = files.timeline().await?;
        assert_eq!(timeline.transfers.len(), 4);
        assert_eq!(timeline.transfers.iter().filter(|t| t.conversation == child.id.to_string()).count(), 1);
        assert_eq!(files.get(c.id, old.id).await?, old);
        assert!(files.get(c.id, fresh.id).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn reattach_queue_replay_steering_and_deleted_reference() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let files =
            crate::attachments::Attachments::new(db.clone(), Arc::new(object_store::memory::InMemory::new()));
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("test", None).await?;
        let old = files.upload("old.txt", vec![1]).await?.id;
        let fresh = files.upload("new.txt", vec![2]).await?.id;
        direct(&c, vec![old], vec![]).await?;
        let id = Uuid::new_v4();
        let add = |refs| c.queue_add(id, String::new(), vec![old, fresh], refs, SendMode::Steer, Uuid::nil());
        assert!(add(vec![fresh]).await.is_err());
        add(vec![old]).await?;
        assert_eq!(Queue::load(&db, c.id).await?.pending[0].attachment_refs, [old]);
        assert!(add(vec![]).await.is_err());
        add(vec![old]).await?;
        assert!(c.apply_steering().await?);
        add(vec![old]).await?;
        assert_eq!(c.active_history().2.len(), 2);
        c.finish(Some(TurnOutcome::Completed)).await?;
        let next = Uuid::new_v4();
        c.queue_add(next, String::new(), vec![fresh, old], vec![old, fresh], SendMode::FollowUp, Uuid::nil())
            .await?;
        c.queue_add(next, String::new(), vec![fresh, old], vec![fresh, old], SendMode::FollowUp, Uuid::nil())
            .await?;
        assert!(c.next_turn(async { Ok(((), route())) }).await?.is_some());
        c.finish(Some(TurnOutcome::Completed)).await?;
        assert_eq!(files.timeline().await?.transfers.len(), 2);
        let reserved = files.upload("pending.txt", vec![3]).await?.id;
        let last = Uuid::new_v4();
        c.queue_add(
            last,
            String::new(),
            vec![reserved, old, fresh],
            vec![old, fresh],
            SendMode::FollowUp,
            Uuid::nil(),
        )
        .await?;
        files.remove(old).await?;
        assert!(c.next_turn(async { Ok(((), route())) }).await.is_err());
        assert_eq!(c.active_history().2.len(), 3);
        let queue = Queue::load(&db, c.id).await?;
        assert!(queue.paused && !files.discard(reserved).await?);
        c.queue_change(Uuid::nil(), queue.revision, QueueAction::Remove, Some(last), None, None).await?;
        assert!(files.discard(reserved).await?);
        assert!(files.get(c.id, fresh).await.is_ok());
        assert!(direct(&c, vec![old], vec![old]).await.is_err());
        direct(&c, vec![fresh], vec![fresh]).await?;
        Ok(())
    }

    #[tokio::test]
    async fn single_eligible_messages_do_not_require_readable_settings() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let c = Conversations::load(db.clone()).await?.create("test", None).await?;
        start(&c).await?;
        let later = enqueue(&c, "later", false).await?;
        enqueue(&c, "now", true).await?;
        let held = enqueue(&c, "held", true).await?;
        c.queue_change(Uuid::nil(), 3, QueueAction::BeginEdit, Some(held), None, None).await?;
        sqlx::query("INSERT INTO settings (key,value,owner_id) VALUES ('chat_settings','invalid',$1)")
            .bind(db.owner.to_string())
            .execute(&db.pool)
            .await?;
        assert!(db.chat_settings().await.is_err());
        assert!(c.apply_steering().await?);
        assert!(!c.apply_steering().await?);
        c.finish(Some(TurnOutcome::Completed)).await?;
        assert_eq!(c.next_turn(async { Ok(((), route())) }).await?, Some(((), Some(later))));
        assert_eq!(c.editable_queue()?.pending[0].id, held);
        Ok(())
    }

    #[tokio::test]
    async fn atomic_steering_reservations_and_replay() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let files =
            crate::attachments::Attachments::new(db.clone(), Arc::new(object_store::memory::InMemory::new()));
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("test", None).await?;
        start(&c).await?;
        let file = files.upload("test.txt", b"test".to_vec()).await?;
        let (a, b) = (Uuid::new_v4(), Uuid::new_v4());
        c.queue_add(a, "later".into(), vec![], vec![], SendMode::FollowUp, Uuid::nil()).await?;
        assert!(
            c.queue_add(b, "now".into(), vec![file.id, Uuid::new_v4()], vec![], SendMode::Steer, Uuid::nil())
                .await
                .is_err()
        );
        c.queue_add(b, "now".into(), vec![file.id], vec![], SendMode::Steer, Uuid::nil()).await?;
        c.queue_add(b, "now".into(), vec![file.id], vec![], SendMode::Steer, Uuid::nil()).await?;
        assert!(
            c.queue_add(b, "changed".into(), vec![file.id], vec![], SendMode::Steer, Uuid::nil())
                .await
                .is_err()
        );
        let tail = enqueue(&c, "tail", true).await?;
        sqlx::query("UPDATE attachments SET created_at=0").execute(&db.pool).await?;
        assert_eq!(files.expire().await?, 0);
        assert!(!files.discard(file.id).await?);
        assert!(files.claim(c.id, &[file.id]).await.is_err());
        assert!(files.list(c.id).await?.is_empty());
        let mut events = c.open().events;
        sqlx::query(
            "CREATE TRIGGER fail BEFORE INSERT ON conversation_entries
             FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('test')",
        )
        .execute(&db.pool)
        .await?;
        assert!(c.apply_steering().await.is_err());
        assert_eq!(c.active_history().2.len(), 1);
        assert_eq!(c.open().items.len(), 1);
        assert_eq!(Queue::load(&db, c.id).await?.pending.len(), 3);
        assert!(files.list(c.id).await?.is_empty());
        assert!(events.try_recv().is_err());
        sqlx::query("DROP TRIGGER fail ON conversation_entries").execute(&db.pool).await?;
        assert!(c.apply_steering().await?);
        assert!(!c.apply_steering().await?);
        assert!(
            matches!(events.try_recv()?,CoreToClient::QueueChanged{revision:4,pending,..} if pending.len()==1 && pending[0].id==a)
        );
        assert!(matches!(events.try_recv()?,CoreToClient::QueueApplied{id,steer:true,..} if id==b));
        assert!(matches!(events.try_recv()?,CoreToClient::QueueApplied{id,steer:true,..} if id==tail));
        assert_eq!(files.list(c.id).await?.len(), 1);
        let restored = Conversations::load(db).await?.get(c.id).await?.unwrap();
        restored.queue_add(b, "now".into(), vec![file.id], vec![], SendMode::Steer, Uuid::nil()).await?;
        assert!(
            matches!(restored.open().queue,CoreToClient::QueueChanged{revision:5,paused:true,pending} if pending.len()==1 && pending[0].id==a)
        );
        assert_eq!(restored.active_history().2.iter().filter(|m| m.role == "user").count(), 3);
        assert_eq!(entries::users(&restored.open().items), 3);
        Ok(())
    }

    #[tokio::test]
    async fn edit_reservation_guards_delivery_without_overriding_stop() -> Result<()> {
        use QueueAction::*;
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db).await?;
        let c = chats.create("edit", None).await?;
        start(&c).await?;
        let (id, owner, peer) = (Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4());
        c.queue_add(id, "original".into(), vec![], vec![], SendMode::Steer, Uuid::nil()).await?;
        c.queue_change(owner, 1, BeginEdit, Some(id), None, None).await?;
        assert!(!c.apply_steering().await?);
        assert!(!c.release_queue_edit(peer));
        assert!(c.queue_change(peer, 1, Remove, Some(id), None, None).await.is_err());
        c.finish(Some(TurnOutcome::Completed)).await?;
        assert!(!c.ready());
        c.queue_change(owner, 1, Edit, Some(id), Some("edited".into()), None).await?;
        assert!(c.ready());
        assert_eq!(c.editable_queue()?.pending[0].text, "edited");
        c.queue_change(owner, 2, BeginEdit, Some(id), None, None).await?;
        c.stop_queue().await?;
        c.queue_change(owner, 2, CancelEdit, Some(id), None, None).await?;
        assert!(!c.ready());
        assert!(!c.release_queue_edit(owner));
        Ok(())
    }

    #[tokio::test]
    async fn revisions_stop_and_followup_order() -> Result<()> {
        use QueueAction::*;
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("test", None).await?;
        start(&c).await?;
        let (a, b) = (Uuid::new_v4(), Uuid::new_v4());
        c.queue_add(a, "later".into(), vec![], vec![], SendMode::FollowUp, Uuid::nil()).await?;
        c.queue_add(b, "second".into(), vec![], vec![], SendMode::FollowUp, Uuid::nil()).await?;
        let (edit, stale) = tokio::join!(biased; c.queue_change(Uuid::nil(), 2,Edit,Some(b),Some("edited".into()),None),c.queue_change(Uuid::nil(), 2,Remove,Some(a),None,None));
        edit?;
        assert!(stale.is_err());
        c.queue_change(Uuid::nil(), 3, Move, Some(b), None, Some(0)).await?;
        c.queue_change(Uuid::nil(), 4, Steer, Some(b), None, None).await?;
        c.stop_queue().await?;
        assert!(!c.apply_steering().await?);
        c.finish(Some(TurnOutcome::Completed)).await?;
        assert!(!c.ready());
        assert!(start(&c).await.is_err());
        c.queue_change(Uuid::nil(), 6, Resume, None, None, None).await?;
        assert!(c.ready());
        let mut events = c.open().events;
        assert!(c.next_turn(async { Ok(((), route())) }).await?.is_some());
        assert!(matches!(events.try_recv()?, CoreToClient::QueueChanged { revision: 8, .. }));
        assert!(
            matches!(events.try_recv()?,CoreToClient::QueueApplied{id,steer:false,item:TranscriptItem::User{text,..}} if id==b && text=="edited")
        );
        assert!(matches!(events.try_recv()?, CoreToClient::Activity { .. }));
        c.finish(Some(TurnOutcome::Failed)).await?;
        let q = Queue::load(&db, c.id).await?;
        assert!(q.paused && q.pending.len() == 1 && q.pending[0].id == a);
        c.queue_change(Uuid::nil(), q.revision, Remove, Some(a), None, None).await?;
        c.queue_add(a, "later".into(), vec![], vec![], SendMode::FollowUp, Uuid::nil()).await?;
        assert!(c.editable_queue()?.pending.is_empty());
        Ok(())
    }
}
