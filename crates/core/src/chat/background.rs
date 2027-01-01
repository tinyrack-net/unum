//! Worker handles are live only in this process. Finished reports have their own
//! durable inbox; they never enter the user's queue or create user transcript rows.
use super::*;
use crate::subagents::{Coordinator, Job};
use serde_json::Value;

// A save serializes consumers. Workers may still append to the tail, but
// nobody removes the selected reports until the matching history write has committed.
pub(super) struct Delivery {
    pub ack: Ack,
    pub message: Message,
    pub cost: usize,
}

pub(super) enum Ack {
    Prefix(usize),
    Wait { ids: Vec<Uuid>, tool: Uuid, output: String },
}

impl Ack {
    fn selected(ids: &[Uuid], report: &Value) -> bool {
        report["id"].as_str().and_then(|s| s.parse::<Uuid>().ok()).is_some_and(|id| ids.contains(&id))
    }

    pub(super) fn remaining(&self, reports: &[Value]) -> Result<String> {
        match self {
            Self::Prefix(n) => Ok(serde_json::to_string(&reports[*n..])?),
            Self::Wait { ids, .. } => {
                let rest = reports.iter().filter(|r| !Self::selected(ids, r)).collect::<Vec<_>>();
                anyhow::ensure!(rest.len() + ids.len() == reports.len(), "Wait reports changed");
                Ok(serde_json::to_string(&rest)?)
            }
        }
    }

    pub(super) fn publish(self, conv: &Conversation, st: &mut State) {
        match self {
            Self::Prefix(n) => {
                st.stored.reports.drain(..n);
            }
            Self::Wait { ids, tool, output } => {
                st.stored.reports.retain(|r| !Self::selected(&ids, r));
                conv.publish_tool_result(st, tool, true, output);
            }
        }
    }
}

// Snapshot only under the state lock; tokenize outside it, including on idle admission
// (which resets usage before the history transaction).
pub(super) struct Pending {
    budget: report_budget::Budget,
    reports: Vec<Value>,
    prefix: String,
}

impl Pending {
    pub(super) fn new(st: &State) -> Self {
        let inbox = &st.stored.reports;
        let active = st.background.len();
        let count = inbox.len().min(4);
        let pending = inbox.len() - count;
        Self {
            budget: report_budget::Budget::new(st),
            reports: inbox[..count].to_vec(),
            // The budget appends the rows, repricing them as it shortens reports.
            prefix: reference::fill(
                reference::background::REPORTS,
                &[("active", &active.to_string()), ("pending", &pending.to_string()), ("reports", "")],
            ),
        }
    }

    pub(super) fn render(self) -> Delivery {
        let count = self.reports.len();
        let text = self.budget.render(Value::Array(self.reports), &self.prefix);
        let mut message = Message::user(text);
        message.role = "subagent_report".into();
        Delivery { ack: Ack::Prefix(count), message, cost: 0 }
    }
}

impl Conversation {
    pub(crate) fn register_background(&self, runs: Vec<Run>, coordinator: &Coordinator) -> Result<Vec<Job>> {
        self.with(|st| {
            anyhow::ensure!(
                !st.deleted && st.activity.is_some() && !*self.stop.borrow(),
                "Conversation stopped"
            );
            let mut jobs = Vec::new();
            for run in &runs {
                let (tx, rx) = watch::channel(false);
                coordinator.register(run.id, tx.clone());
                st.background.insert(run.id, tx);
                st.dialogs.insert(run.id, Default::default());
                jobs.push((run.id, run.task.clone(), rx));
                st.stored.items.push(TranscriptItem::Subagent { run: run.clone() });
            }
            self.emit_locked(st, CoreToClient::SubagentBatch { runs });
            Ok(jobs)
        })
    }

    // Called under the same state lock as the terminal run update. Checkpoints
    // must never see a completed run without its report (or vice versa).
    pub(super) fn finish_background(st: &mut State, run: &Run) {
        st.dialogs.remove(&run.id);
        if st.background.remove(&run.id).is_some()
            && !st.deleted
            && run.status != unum_proto::subagents::Status::Cancelled
        {
            st.stored.reports.push(serde_json::json!({
                "id":run.id,"batch":run.batch,"title":run.task.title,"status":run.status,
                "steps":run.steps,"summary":run.result,
            }));
        }
    }

    // Only called at a model boundary, never during streaming or a tool batch.
    // Record the inbox removal and model history append in the same transaction.
    pub(crate) async fn apply_reports(&self) -> Result<bool> {
        if self.with(|st| st.stored.reports.is_empty()) {
            return Ok(false);
        }
        let guard = self.save.lock().await;
        let delivery = self.with(|st| {
            if st.deleted
                || st.activity.is_none()
                || *self.stop.borrow()
                || (!st.queue.paused && !st.queue.pending.is_empty())
                || st.stored.reports.is_empty()
                || st.stored.history.last().is_some_and(|m| owner_prompt(m) || m.role == "subagent_report")
            {
                return None;
            }
            Some(Pending::new(st))
        });
        let Some(pending) = delivery else { return Ok(false) };
        let mut delivery = pending.render();
        (delivery.message, delivery.cost) = self.priced(delivery.message).await;
        self.save_staged(&guard, None, &[], None, None, Some(delivery)).await?;
        Ok(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use unum_proto::subagents::{Status, Task};

    async fn start(c: &Conversation) -> Result<()> {
        let route = TurnModel {
            agent_id: None,
            provider: Uuid::nil(),
            model: "mock".into(),
            context_window: None,
            effort: None,
        };
        prepare_turn(c, "owner".into(), None, route, false, vec![]).await
    }

    fn register(c: &Conversation, coordinator: &Coordinator) -> Result<Job> {
        let run = Run {
            id: Uuid::new_v4(),
            batch: Uuid::new_v4(),
            agent_id: None,
            task: Task { agent: "Unum".into(), title: "test".into(), task: "private".into() },
            model: "mock".into(),
            status: Status::Running,
            steps: 1,
            usage: Default::default(),
            started_at: now(),
            finished_at: None,
            response: "private".into(),
            result: None,
            activity: vec![],
        };
        Ok(c.register_background(vec![run], coordinator)?.pop().unwrap())
    }

    fn complete(c: &Conversation, id: Uuid) {
        c.update_run(id, false, |r| {
            r.status = Status::Completed;
            r.result = Some("evidence".into());
        });
    }

    #[tokio::test]
    async fn idle_admission_is_exactly_once_and_creates_no_user_or_queue_event() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("parent", None).await?;
        start(&c).await?;
        let (id, _, _rx) = register(&c, &Coordinator::default())?;
        c.commit_reply(&Message::assistant("foreground")).await?;
        c.finish(Some(TurnOutcome::Completed)).await?;
        assert!(!c.open().running && !c.report_ready());
        assert!(chats.archive(c.id).await.is_err());
        let mut events = c.open().events;
        complete(&c, id);
        complete(&c, id);
        assert!(c.report_ready());
        assert!(matches!(events.try_recv()?, CoreToClient::Subagent { .. }));
        {
            let guard = c.save.lock().await;
            prepare_locked(&c, &guard, None, false, None, None).await?;
        }
        assert!(matches!(events.try_recv()?, CoreToClient::Activity { .. }));
        assert!(events.try_recv().is_err());
        assert!(!c.apply_reports().await?);
        assert_eq!(entries::users(&c.open().items), 1);
        c.finish(Some(TurnOutcome::Completed)).await?;
        let restored = Conversations::load(db).await?.get(c.id).await?.unwrap();
        assert!(!restored.report_ready());
        let history = restored.active_history().2;
        assert_eq!(history.iter().filter(|m| owner_prompt(m)).count(), 1);
        assert_eq!(history.len(), 3);
        let body = history[2].content.as_ref().unwrap();
        assert!(body.contains("0 active, 0 more reports queued"));
        assert!(body.contains("evidence") && body.contains(&id.to_string()) && !body.contains("private"));
        Ok(())
    }

    #[tokio::test]
    async fn queued_and_steered_input_precede_inbox_and_restart_never_replays() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("parent", None).await?;
        start(&c).await?;
        let (id, _, _rx) = register(&c, &Coordinator::default())?;
        c.commit_reply(&Message::assistant("foreground")).await?;
        c.queue_add(Uuid::new_v4(), "steer".into(), vec![], vec![], SendMode::Steer, Uuid::nil()).await?;
        complete(&c, id);
        assert!(!c.apply_reports().await?);
        assert!(c.apply_steering().await?);
        assert!(!c.apply_reports().await?);
        c.finish(Some(TurnOutcome::Failed)).await?;
        assert!(!c.report_ready());
        let restored = Conversations::load(db).await?.get(c.id).await?.unwrap();
        assert!(!restored.report_ready());
        assert_eq!(restored.with(|s| s.stored.reports.len()), 1);
        start(&restored).await?;
        assert!(!restored.apply_reports().await?);
        restored.commit_reply(&Message::assistant("new request first")).await?;
        assert!(restored.apply_reports().await?);
        assert!(!restored.apply_reports().await?);
        Ok(())
    }

    #[tokio::test]
    async fn approval_outlives_foreground_and_restart_interrupts_even_off_page() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("parent", None).await?;
        start(&c).await?;
        let (id, _, _rx) = register(&c, &Coordinator::default())?;
        let mut events = c.open().events;
        let ask =
            c.ask_for(RequestKind::Choice { question: "review".into(), options: vec!["ok".into()] }, true);
        tokio::pin!(ask);
        tokio::select! {
            _=&mut ask=>panic!("premature answer"),
            event=events.recv()=>assert!(matches!(event?,CoreToClient::Request{..})),
        }
        // Poll the pending request through its initial persistence.
        tokio::select! {
            biased;
            _=&mut ask=>panic!("premature answer"),
            result=c.finish(Some(TurnOutcome::Completed))=>result?,
        }
        assert_eq!(c.with(|s| s.waiting.len()), 1);
        start(&c).await?;
        c.with(|st| st.stored.items.extend((0..120).map(|seconds| TranscriptItem::Thought { seconds })));
        c.finish(Some(TurnOutcome::Completed)).await?;
        assert!(
            c.open_socket(Window::Turns)
                .await?
                .items
                .iter()
                .any(|i| matches!(i, TranscriptItem::Subagent { .. }))
        );
        let chats = Conversations::load(db).await?;
        assert!(chats.repository.interrupted().await?.is_empty());
        let restored = chats.get(c.id).await?.unwrap();
        assert_eq!(restored.saved_run(id).await?.unwrap().status, Status::Interrupted);
        let status = restored.with(|s| s.status);
        assert_eq!(status.state, ConversationState::Idle);
        assert_eq!(status.outcome, Some(TurnOutcome::Completed));
        assert_eq!(status.result_seq, 2);
        assert!(
            !restored
                .open_socket(Window::Full)
                .await?
                .items
                .iter()
                .any(|item| matches!(item, TranscriptItem::Error { .. }))
        );
        assert!(
            restored
                .open_socket(Window::Full)
                .await?
                .items
                .iter()
                .any(|i| matches!(i, TranscriptItem::Request { state: RequestState::Cancelled, .. }))
        );
        Ok(())
    }

    #[tokio::test]
    async fn paused_queue_allows_report_without_promoting_user_or_cancelling_worker() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        let c = chats.create("a", None).await?;
        start(&c).await?;
        let (id, _, cancel) = register(&c, &Coordinator::default())?;
        c.queue_add(Uuid::new_v4(), "later".into(), vec![], vec![], SendMode::FollowUp, Uuid::nil()).await?;
        c.queue_change(Uuid::nil(), 1, unum_proto::client::QueueAction::Pause, None, None, None).await?;
        c.finish(Some(TurnOutcome::Completed)).await?;
        complete(&c, id);
        assert!(c.report_ready());
        {
            let guard = c.save.lock().await;
            prepare_locked(&c, &guard, None, false, None, None).await?;
        }
        let (_, _, other) = register(&c, &Coordinator::default())?;
        c.stop_queue().await?;
        assert!(!*other.borrow() && !*cancel.borrow());
        assert!(c.with(|st| st.queue.paused && st.queue.pending.len() == 1 && st.stored.reports.is_empty()));
        Ok(())
    }

    #[tokio::test]
    async fn suspension_stops_live_and_detached_work_and_blocks_cold_admission() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        let coordinator = Coordinator::default();
        let a = chats.create("a", None).await?;
        let b = chats.create("b", None).await?;
        start(&a).await?;
        start(&b).await?;
        let (_, _, detached) = register(&a, &coordinator)?;
        a.finish(Some(TurnOutcome::Completed)).await?;
        chats.suspend();
        assert!(*detached.borrow() && *b.stop_signal().borrow());
        assert!(register(&b, &coordinator).is_err());
        let cold = chats.create("cold", None).await?;
        assert!(start(&cold).await.is_err());
        chats.resume();
        assert!(*detached.borrow() && *b.stop_signal().borrow());
        start(&cold).await?;
        Ok(())
    }

    #[tokio::test]
    async fn stop_and_individual_cancel_do_not_wake_or_cross_conversations() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        let coordinator = Coordinator::default();
        let a = chats.create("a", None).await?;
        let b = chats.create("b", None).await?;
        start(&a).await?;
        start(&b).await?;
        let (first, _, rx) = register(&a, &coordinator)?;
        let (second, _, other) = register(&b, &coordinator)?;
        a.finish(Some(TurnOutcome::Completed)).await?;
        a.stop();
        assert!(*rx.borrow() && !*other.borrow());
        assert!(coordinator.cancel(second) && *other.borrow());
        complete(&a, first);
        complete(&b, second);
        assert!(!a.report_ready() && !b.apply_reports().await?);
        assert_eq!(a.inspect_run(first).unwrap().0.status, Status::Cancelled);
        assert_eq!(b.inspect_run(second).unwrap().0.status, Status::Cancelled);
        assert!(a.with(|s| s.stored.reports.is_empty()) && b.with(|s| s.stored.reports.is_empty()));
        Ok(())
    }
    async fn model() -> Result<((), TurnModel)> {
        Ok((
            (),
            TurnModel {
                agent_id: None,
                provider: Uuid::nil(),
                model: "mock".into(),
                context_window: None,
                effort: None,
            },
        ))
    }

    #[tokio::test]
    async fn cancelled_or_failed_delivery_keeps_order_and_cost_until_commit() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("parent", None).await?;
        start(&c).await?;
        let mut ids = vec![];
        for _ in 0..6 {
            ids.push(register(&c, &Coordinator::default())?.0);
        }
        c.commit_reply(&Message::assistant("foreground")).await?;
        for id in &ids[..5] {
            complete(&c, *id);
        }
        c.persist().await?;
        // Hold publication so the first delivery cannot commit. A worker may
        // still finish while the save is in flight, even if the caller drops it.
        let publication = c.sidebar.publication.write().await;
        {
            let delivery = c.apply_reports();
            tokio::pin!(delivery);
            assert!(futures::poll!(&mut delivery).is_pending());
            assert!(c.save.try_lock().is_err());
            complete(&c, ids[5]);
        }
        drop(publication);
        assert_eq!(c.active_history().2.len(), 2);
        let llm = LlmClient::new(String::new(), None, "test".into());
        let manager = crate::context::Manager::new(&llm, "system", &[])?;
        let (_, before, _) = manager.prepare(&c, None, false).await?;
        sqlx::query(
            "CREATE TRIGGER reject BEFORE INSERT ON conversation_entries
             FOR EACH ROW WHEN (NEW.stream = 'history') EXECUTE FUNCTION public.unum_test_fail('test')",
        )
        .execute(&db.pool)
        .await?;
        assert!(c.apply_reports().await.is_err());
        assert_eq!(c.usage().unwrap().history, before.history);
        assert_eq!(c.active_history().2.len(), 2);
        assert_eq!(c.with(|s| s.stored.reports.len()), 6);
        c.persist().await?;
        let saved: String = sqlx::query_scalar("SELECT background_reports FROM conversations WHERE id=$1")
            .bind(c.id.to_string())
            .fetch_one(&db.pool)
            .await?;
        let saved: Vec<Value> = serde_json::from_str(&saved)?;
        assert_eq!(saved.len(), ids.len());
        for (row, id) in saved.iter().zip(&ids) {
            assert_eq!(row["id"], id.to_string());
        }
        sqlx::query("DROP TRIGGER reject ON conversation_entries").execute(&db.pool).await?;
        assert!(c.apply_reports().await?);
        assert_eq!(c.with(|s| s.stored.reports.len()), 2);
        assert!(
            c.active_history().2[2].content.as_ref().unwrap().contains("0 active, 2 more reports queued")
        );
        assert_eq!(c.usage().unwrap().history, manager.estimate(&c).await?.history);
        c.finish(Some(TurnOutcome::Completed)).await?;
        assert_eq!(c.next_turn(model()).await?, Some(((), None)));
        c.finish(Some(TurnOutcome::Completed)).await?;
        let restored = Conversations::load(db).await?.get(c.id).await?.unwrap();
        let history = restored.active_history().2;
        assert_eq!(history.len(), 4);
        for (i, id) in ids.iter().enumerate() {
            assert!(history[2 + i / 4].content.as_ref().unwrap().contains(&id.to_string()));
            assert_eq!(serde_json::to_string(&history)?.matches(&id.to_string()).count(), 1);
        }
        assert!(restored.with(|s| s.stored.reports.is_empty()));
        Ok(())
    }

    #[tokio::test]
    async fn admission_errors_hold_wakes_and_archive_preserves_uncheckpointed_reports() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        for missing_model in [true, false] {
            let c = chats.create("parent", None).await?;
            start(&c).await?;
            let id = register(&c, &Coordinator::default())?.0;
            c.finish(Some(TurnOutcome::Completed)).await?;
            complete(&c, id);
            let mut events = c.open().events;
            if missing_model {
                assert!(c.next_turn::<()>(async { bail!("missing model") }).await.is_err());
            } else {
                sqlx::query(
                    "CREATE TRIGGER reject BEFORE UPDATE ON conversations
                     FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('test')",
                )
                .execute(&db.pool)
                .await?;
                assert!(c.next_turn(model()).await.is_err());
                sqlx::query("DROP TRIGGER reject ON conversations").execute(&db.pool).await?;
            }
            assert!(matches!(events.try_recv()?, CoreToClient::Error { .. }));
            assert_eq!(c.next_turn(model()).await?, None);
            assert!(!c.open().running && events.is_empty());
            assert_eq!(c.active_history().2.len(), 1);
            assert!(chats.archive(c.id).await?);
            assert!(chats.restore(c.id).await?);
            let restored = chats.get(c.id).await?.unwrap();
            assert_eq!(restored.saved_run(id).await?.unwrap().status, Status::Completed);
            assert_eq!(restored.with(|s| s.stored.reports[0]["id"].clone()), id.to_string());
            assert!(!restored.report_ready());
        }
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn competing_wakes_deliver_once_and_never_steal_a_queue_session() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        for i in 0..32 {
            let c = chats.create("parent", None).await?;
            start(&c).await?;
            let id = register(&c, &Coordinator::default())?.0;
            let session = Uuid::new_v4();
            let queued = i % 2 == 0;
            if queued {
                c.queue_add(Uuid::new_v4(), "first".into(), vec![], vec![], SendMode::FollowUp, session)
                    .await?;
            }
            let worker = c.clone();
            let (finished, saved) = tokio::join!(
                c.finish(Some(TurnOutcome::Completed)),
                tokio::spawn(async move {
                    complete(&worker, id);
                    worker.persist().await
                })
            );
            finished?;
            saved??;
            let mut tasks = tokio::task::JoinSet::new();
            for _ in 0..8 {
                let c = c.clone();
                tasks.spawn(async move { c.next_turn(model()).await });
            }
            let mut starts = vec![];
            while let Some(result) = tasks.join_next().await {
                if let Some(((), session)) = result?? {
                    starts.push(session);
                }
            }
            assert_eq!(starts, [queued.then_some(session)]);
            assert_eq!(entries::users(&c.open().items), 1 + usize::from(queued));
            if queued {
                assert!(!c.apply_reports().await?);
                c.commit_reply(&Message::assistant("queued first")).await?;
                assert!(c.apply_reports().await?);
            }
            assert!(!c.apply_reports().await?);
            assert_eq!(c.active_history().2.iter().filter(|m| m.role == "subagent_report").count(), 1);
            c.finish(Some(TurnOutcome::Completed)).await?;
            assert_eq!(c.next_turn(model()).await?, None);
        }
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn stop_racing_completion_and_turn_done_prevents_auto_restart() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        for i in 0..32 {
            let c = chats.create("parent", None).await?;
            start(&c).await?;
            let (id, _, cancel) = register(&c, &Coordinator::default())?;
            let worker = c.clone();
            let completion = tokio::spawn(async move {
                complete(&worker, id);
                worker.persist().await
            });
            if i % 2 == 0 {
                let (finish, stop) =
                    tokio::join!(biased; c.finish(Some(TurnOutcome::Completed)), c.stop_queue());
                finish?;
                stop?;
            } else {
                let (stop, finish) =
                    tokio::join!(biased; c.stop_queue(), c.finish(Some(TurnOutcome::Completed)));
                finish?;
                stop?;
            }
            completion.await??;
            assert!(!*cancel.borrow());
            assert_eq!(c.next_turn(model()).await?, None);
            assert_eq!(c.with(|s| s.stored.reports.len()), 1);
            start(&c).await?;
            c.error("mock model failure".into()).await;
            c.finish(Some(TurnOutcome::Failed)).await?;
            assert_eq!(c.next_turn(model()).await?, None);
            start(&c).await?;
            c.finish(Some(TurnOutcome::Completed)).await?;
            assert_eq!(c.next_turn(model()).await?, Some(((), None)));
            assert_eq!(c.next_turn(model()).await?, None);
        }
        Ok(())
    }

    #[tokio::test]
    async fn queue_pause_failure_cannot_strand_or_restart_the_turn() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("parent", None).await?;
        start(&c).await?;
        let id = register(&c, &Coordinator::default())?.0;
        c.queue_add(Uuid::new_v4(), "pending".into(), vec![], vec![], SendMode::FollowUp, Uuid::nil())
            .await?;
        sqlx::query(
            "CREATE TRIGGER reject BEFORE UPDATE ON conversation_queues
             FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('test')",
        )
        .execute(&db.pool)
        .await?;
        assert!(c.finish(Some(TurnOutcome::Failed)).await.is_err());
        complete(&c, id);
        c.persist().await?;
        assert!(!c.open().running);
        assert!(c.with(|s| s.queue.paused));
        assert_eq!(c.next_turn(model()).await?, None);
        assert_eq!(c.with(|s| s.status.outcome), Some(TurnOutcome::Failed));
        Ok(())
    }
    #[tokio::test]
    async fn disconnected_approvals_survive_stop_but_an_unsaved_decision_never_authorizes() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let tmp = tempfile::tempdir()?;
        let (vault, _) = Vault::open(tmp.path().to_owned(), None, None).await?;
        for fail in [false, true] {
            let c = chats.create("parent", None).await?;
            start(&c).await?;
            let (id, _, mut cancel) = register(&c, &Coordinator::default())?;
            let worker = c.clone();
            let mut events = c.open_socket(Window::Turns).await?.events;
            let ask = tokio::spawn(async move {
                let approval = RequestKind::Approval {
                    tool: "test".into(),
                    arguments: serde_json::json!({}),
                    summary: "review".into(),
                    action: None,
                    remember_chat: false,
                    remember_service: false,
                    subject: None,
                    remember_tool: false,
                };
                tokio::select! {
                    answer = worker.ask_for(approval, true) => answer,
                    _ = crate::agent::stopped(&mut cancel) => panic!("worker cancelled by foreground stop"),
                }
            });
            let CoreToClient::Request { id: request, .. } = events.recv().await? else { panic!() };
            drop(events);
            c.stop_queue().await?;
            c.finish(Some(TurnOutcome::Completed)).await?;
            assert_eq!(c.with(|s| s.status.state), ConversationState::Waiting);
            let cid = c.id;
            drop(c);
            let c = chats.get(cid).await?.unwrap();
            let mut opened = c.open_socket(Window::Turns).await?;
            assert!(!opened.running);
            assert!(opened.items.iter().any(|item| matches!(item, TranscriptItem::Request { id, state: RequestState::Pending, .. } if *id == request)));
            if fail {
                sqlx::query(
                    "CREATE TRIGGER reject BEFORE UPDATE ON conversations
                     FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('test')",
                )
                .execute(&db.pool)
                .await?;
            }
            let result = c.respond(&vault, request, RequestResponse::Approve).await;
            let answer = tokio::time::timeout(std::time::Duration::from_secs(3), ask).await??;
            let CoreToClient::RequestUpdated { id: updated, state } = opened.events.try_recv()? else {
                panic!()
            };
            assert_eq!(updated, request);
            if fail {
                assert!(result.is_err() && answer.is_none());
                assert!(matches!(state, RequestState::Cancelled));
                sqlx::query("DROP TRIGGER reject ON conversations").execute(&db.pool).await?;
            } else {
                result?;
                assert!(matches!(answer, Some(Answer::Approved)));
                assert!(matches!(state, RequestState::Approved));
            }
            assert!(c.respond(&vault, request, RequestResponse::Approve).await.is_err());
            assert!(c.with(|s| s.waiting.is_empty()));
            complete(&c, id);
            c.persist().await?;
            assert!(!c.report_ready());
            let fresh = Conversations::load(db.clone()).await?.get(cid).await?.unwrap();
            assert!(fresh.open().items.iter().any(|item| matches!(item, TranscriptItem::Request { id, state, .. } if *id == request && if fail { matches!(state, RequestState::Cancelled) } else { matches!(state, RequestState::Approved) })));
        }
        Ok(())
    }

    #[tokio::test]
    async fn failed_invocation_save_closes_each_call_and_blocks_unsafe_resume() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("parent", None).await?;
        start(&c).await?;
        let calls: Vec<_> = ["one", "two"]
            .into_iter()
            .map(|id| {
                serde_json::json!({
                    "id":id,"type":"function","function":{"name":"subagent_spawn","arguments":"{}"}
                })
            })
            .collect();
        let reply = serde_json::from_value(serde_json::json!({"role":"assistant","tool_calls":calls}))?;
        sqlx::query(
            "CREATE TRIGGER reject BEFORE INSERT ON conversation_entries
             FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('test')",
        )
        .execute(&db.pool)
        .await?;
        assert!(c.commit_reply(&reply).await.is_err());
        sqlx::query("DROP TRIGGER reject ON conversation_entries").execute(&db.pool).await?;
        c.error("failed invocation save".into()).await;
        c.finish(Some(TurnOutcome::Failed)).await?;
        let restored = Conversations::load(db).await?.get(c.id).await?.unwrap();
        assert!(!restored.with(|s| s.stored.resumable()));
        let history = restored.active_history().2;
        assert_eq!(history.len(), 4);
        for (msg, id) in history[2..].iter().zip(["one", "two"]) {
            assert_eq!(msg.tool_call_id.as_deref(), Some(id));
            assert_eq!(msg.content.as_deref(), Some(INTERRUPTED));
        }
        Ok(())
    }

    #[tokio::test]
    async fn failed_finish_closes_live_reply_without_publishing_a_false_success() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("parent", None).await?;
        start(&c).await?;
        let id = register(&c, &Coordinator::default())?.0;
        let mut events = c.open().events;
        sqlx::query(
            "CREATE TRIGGER reject BEFORE UPDATE ON conversations
             FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('test')",
        )
        .execute(&db.pool)
        .await?;
        assert!(c.finish(Some(TurnOutcome::Completed)).await.is_err());
        assert!(matches!(events.try_recv()?, CoreToClient::Error { .. }));
        assert!(matches!(events.try_recv()?, CoreToClient::TurnDone { result_seq: 0, stopped: true }));
        sqlx::query("DROP TRIGGER reject ON conversations").execute(&db.pool).await?;
        c.update_run(id, false, |run| {
            run.status = Status::Failed;
            run.result = Some("mock failure".into());
        });
        c.persist().await?;
        assert!(!c.open().running && !c.report_ready());
        let restored = Conversations::load(db).await?.get(c.id).await?.unwrap();
        let status = restored.with(|s| s.status);
        assert_eq!(status.state, ConversationState::Idle);
        assert_eq!(status.turn_id, None);
        assert_eq!(status.result_seq, 0);
        assert_eq!(restored.with(|s| s.stored.reports[0]["status"].clone()), "failed");
        Ok(())
    }
}
