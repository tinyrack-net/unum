//! Foreground-only controls. Never resolve model-provided IDs through the global coordinator.
use super::*;
use crate::subagents::{MAX_IDS, MAX_TIMEOUT_MS};
use anyhow::ensure;
use serde_json::{Value, json};
use tokio::time::{Duration, Instant};

const RECENT: usize = 20;

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum Mode {
    Any,
    All,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Wait {
    ids: Vec<Uuid>,
    mode: Mode,
    #[serde(default = "default_timeout")]
    timeout_ms: u64,
}
fn default_timeout() -> u64 {
    30_000
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Cancel {
    ids: Vec<Uuid>,
}

fn validate(ids: &[Uuid]) -> Result<()> {
    ensure!(
        (1..=MAX_IDS).contains(&ids.len()) && ids.iter().enumerate().all(|(i, id)| !ids[..i].contains(id)),
        "Expected 1 to {MAX_IDS} distinct run IDs"
    );
    Ok(())
}

fn metadata(r: &Run) -> Value {
    json!({"id":r.id,"batch":r.batch,"title":r.task.title,"status":r.status,"steps":r.steps})
}

fn runs(st: &State) -> impl Iterator<Item = &Run> {
    st.stored.items.iter().rev().filter_map(|item| match item {
        TranscriptItem::Subagent { run } => Some(run),
        _ => None,
    })
}

impl Wait {
    fn snapshot(
        &self,
        st: &State,
        saved: &HashMap<Uuid, Value>,
        deadline: Instant,
    ) -> Result<Option<(Value, Vec<Uuid>)>> {
        let mut finished = 0;
        let mut rows = Vec::new();
        for id in &self.ids {
            if let Some(row) = saved.get(id) {
                finished += 1;
                rows.push(row.clone());
            } else {
                let run = runs(st).find(|r| r.id == *id).context("Unknown run in this conversation")?;
                if run.status.active() {
                    ensure!(st.background.contains_key(id), "Not a background run");
                } else {
                    finished += 1;
                }
                rows.push(metadata(run));
            }
        }
        let ready = match self.mode {
            Mode::Any => finished > 0,
            Mode::All => finished == self.ids.len(),
        };
        let interrupted = !st.queue.paused && st.queue.pending.iter().any(|m| m.steer);
        if !ready && !interrupted && Instant::now() < deadline {
            return Ok(None);
        }
        // Only copy undelivered summaries, never run.result or the private transcript.
        let mut delivered = vec![];
        let mut reports = vec![];
        for report in &st.stored.reports {
            if let Some(id) = report["id"].as_str().and_then(|s| s.parse::<Uuid>().ok())
                && self.ids.contains(&id)
            {
                delivered.push(id);
                reports.push(report.clone());
            }
        }
        Ok(Some((
            json!({"runs":rows,"reports":reports,"timed_out":!ready && !interrupted,"interrupted":interrupted}),
            delivered,
        )))
    }
}

impl Conversation {
    // A profile can be opted out while a detached job is still running.
    pub(crate) fn has_background_work(&self) -> bool {
        self.with(|st| !st.background.is_empty() || !st.stored.reports.is_empty())
    }

    pub(crate) async fn control(&self, name: &str, args: &Value) -> Result<(String, Vec<Uuid>)> {
        ensure!(args.is_object() && !self.ephemeral && !self.unattended(), "Invalid subagent control");
        let output = match name {
            "subagent_list" => {
                ensure!(args == &json!({}), "Expected no arguments");
                self.list_runs().await?
            }
            "subagent_cancel" => {
                let Cancel { ids } = serde_json::from_value(args.clone())?;
                validate(&ids)?;
                self.with(|st| -> Result<Value> {
                    ensure!(
                        !st.deleted && st.activity.is_some() && !*self.stop.borrow(),
                        "Conversation stopped"
                    );
                    // Validate the complete batch before signalling any worker. A terminal
                    // update cannot remove a handle between this check and the signal.
                    ensure!(
                        ids.iter().all(|id| st.background.contains_key(id)),
                        "Expected live background runs in this conversation"
                    );
                    for id in &ids {
                        st.background[id].send_replace(true);
                    }
                    Ok(json!({"cancel_requested":ids}))
                })?
            }
            "subagent_wait" => {
                let wait: Wait = serde_json::from_value(args.clone())?;
                validate(&wait.ids)?;
                ensure!(wait.timeout_ms <= MAX_TIMEOUT_MS, "timeout_ms must not exceed {MAX_TIMEOUT_MS}");
                return self.wait_runs(wait).await;
            }
            _ => bail!("Unknown subagent control"),
        };
        Ok((output.to_string(), vec![]))
    }

    async fn list_runs(&self) -> Result<Value> {
        let (mut rows, base, count) = self.with(|st| {
            let mut rows = Vec::new();
            let mut count = 0;
            for r in runs(st) {
                if !r.status.active() {
                    if count == RECENT {
                        continue;
                    }
                    count += 1;
                }
                rows.push(metadata(r));
            }
            (rows, st.persisted.item_base, count)
        });
        // The in-memory transcript can be a short suffix after a reconnect.
        if base > 0 && count < RECENT {
            use futures::TryStreamExt;
            let mut saved = sqlx::query_scalar::<_,String>("SELECT payload FROM conversation_entries WHERE conversation_id=$1 AND owner_id=$4 AND stream='items' AND run_id IS NOT NULL AND position<$2 ORDER BY position DESC LIMIT $3")
                .bind(self.id.to_string()).bind(base as i64).bind((RECENT-count) as i64).bind(self.db.owner.to_string()).fetch(&self.db.pool);
            while let Some(payload) = saved.try_next().await? {
                if let TranscriptItem::Subagent { run } = serde_json::from_str(&payload)?
                    && !run.status.active()
                {
                    rows.push(metadata(&run));
                }
            }
        }
        Ok(json!({"runs":rows}))
    }

    async fn wait_runs(&self, wait: Wait) -> Result<(String, Vec<Uuid>)> {
        let deadline = Instant::now() + Duration::from_millis(wait.timeout_ms);
        let mut stop = self.stop_signal();
        // Subscribe before inspecting. Lag is equivalent to a wake: terminal state,
        // pending steering and reports are durable until the next model boundary.
        let mut events = self.events.subscribe();
        let mut saved = HashMap::new();
        for id in &wait.ids {
            if !self.with(|st| runs(st).any(|r| r.id == *id)) {
                let run = self.saved_run(*id).await?.context("Unknown run in this conversation")?;
                saved.insert(*id, metadata(&run));
            }
        }
        loop {
            let result = self.with(|st| {
                ensure!(!st.deleted && st.activity.is_some() && !*stop.borrow(), "Conversation stopped");
                wait.snapshot(st, &saved, deadline)
            })?;
            if let Some((output, ids)) = result {
                return Ok((self.report_output(output), ids));
            }
            loop {
                tokio::select! {
                    biased;
                    _ = crate::agent::stopped(&mut stop) => bail!("Conversation stopped"),
                    _ = tokio::time::sleep_until(deadline) => break,
                    event = events.recv() => match event {
                        Ok(CoreToClient::Subagent {run}) if !run.status.active() && wait.ids.contains(&run.id) => break,
                        Ok(CoreToClient::QueueChanged {..}) | Err(_) => break,
                        _ => continue,
                    }
                }
            }
        }
    }

    // Wait is cancellation-safe until the runner accepts its result. Serialize
    // the inbox acknowledgement and history append against every checkpoint,
    // including worker persistence and automatic idle admission.
    pub(crate) async fn finish_wait(
        &self,
        id: Uuid,
        call_id: &str,
        output: String,
        delivered: &[Uuid],
    ) -> Result<()> {
        let (message, cost) = self.priced(Message::tool(call_id, output.clone())).await;
        let guard = self.save.lock().await;
        let delivery = background::Delivery {
            ack: background::Ack::Wait { ids: delivered.to_vec(), tool: id, output },
            message,
            cost,
        };
        if let Err(e) = self.save_staged(&guard, None, &[], None, None, Some(delivery)).await {
            // The runner closes outstanding provider calls on error. Keep the
            // inbox intact and close the UI activity without exposing results.
            self.finish_activity(id, None, false, "Could not save wait result".into());
            return Err(e);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::subagents::{Coordinator, Job};
    use unum_proto::subagents::{Status, Task};

    async fn start(chats: &Conversations) -> Result<Arc<Conversation>> {
        let c = chats.create("test", None).await?;
        prepare_turn(
            &c,
            "owner".into(),
            None,
            TurnModel {
                agent_id: None,
                provider: Uuid::nil(),
                model: "mock".into(),
                context_window: None,
                effort: None,
            },
            false,
            vec![],
        )
        .await?;
        Ok(c)
    }
    fn run() -> Run {
        Run {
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
        }
    }
    fn register(c: &Conversation) -> Result<Job> {
        Ok(c.register_background(vec![run()], &Coordinator::default())?.pop().unwrap())
    }
    fn complete(c: &Conversation, id: Uuid) {
        c.update_run(id, false, |r| {
            r.status = Status::Completed;
            r.result = Some("evidence".into());
        });
    }
    #[tokio::test]
    async fn result_budget_tracks_the_model_and_remaining_history_space() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        let c = start(&chats).await?;
        let input =
            json!({"results":[{"id":Uuid::new_v4(),"summary":"hello world ".repeat(600)}]}).to_string();
        for (window, near_limit, omitted) in [(4096, false, true), (32768, false, false), (32768, true, true)]
        {
            let llm = LlmClient::new(String::new(), None, "mock".into()).with_window(Some(window));
            let manager = crate::context::Manager::new(&llm, "system", &[])?;
            let mut usage = manager.estimate(&c).await?;
            if near_limit {
                usage.history = usage.budget - 500;
            }
            c.set_usage(usage);
            let output = c.budget_results(input.clone());
            assert_eq!(output.contains("subagent_read"), omitted);
            if !omitted {
                assert_eq!(output, input);
            }
        }
        Ok(())
    }

    #[tokio::test]
    async fn large_results_are_projected_for_sync_wait_and_inbox_without_losing_originals() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = start(&chats).await?;
        let a = register(&c)?.0;
        let b = register(&c)?.0;
        let text = "한🙂".repeat(20_000);
        for id in [a, b] {
            c.update_run(id, false, |r| {
                r.status = Status::Completed;
                r.result = Some(text.clone());
            });
        }
        let sync = json!({"results":[{"id":a,"summary":text},{"id":b,"summary":"short"}]});
        let output: Value = serde_json::from_str(&c.budget_results(sync.to_string()))?;
        assert_eq!(output["results"][0]["id"], json!(a));
        assert_eq!(output["results"][0]["chars"], 40_000);
        assert_eq!(output["results"][0]["bytes"], text.len());
        assert_eq!(output["results"][1], sync["results"][1]);
        let args = json!({"ids":[a],"mode":"all"});
        let tool = Uuid::new_v4();
        c.tool_started(tool, "subagent_wait", &args);
        let (out, ids) = c.control("subagent_wait", &args).await?;
        assert_eq!(ids, [a]);
        assert!(out.contains("subagent_read({id,offset,limit})") && !out.contains("한🙂"));
        assert_eq!(c.with(|st| st.stored.reports[0]["summary"].clone()), text);
        c.finish_wait(tool, "wait", out, &ids).await?;
        assert!(c.apply_reports().await?);
        let history = c.active_history().2;
        let body = history.last().unwrap().content.as_deref().unwrap();
        assert!(
            body.contains(&b.to_string()) && body.contains("Unicode characters") && !body.contains("한🙂")
        );
        c.finish(Some(TurnOutcome::Completed)).await?;
        let restored = Conversations::load(db).await?.get(c.id).await?.unwrap();
        for id in [a, b] {
            assert_eq!(restored.saved_run(id).await?.unwrap().result.as_deref(), Some(text.as_str()));
        }
        Ok(())
    }

    #[tokio::test]
    async fn dropped_wait_commit_keeps_selection_and_concurrent_completion() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = start(&chats).await?;
        assert!(!c.has_background_work());
        let a = register(&c)?.0;
        assert!(c.has_background_work());
        let b = register(&c)?.0;
        let d = register(&c)?.0;
        complete(&c, a);
        complete(&c, b);
        let args = json!({"ids":[b],"mode":"all"});
        let tool = Uuid::new_v4();
        c.tool_started(tool, "subagent_wait", &args);
        c.persist().await?;
        let (out, ids) = c.control("subagent_wait", &args).await?;
        let publication = c.sidebar.publication.write().await;
        {
            let save = c.finish_wait(tool, "wait", out.clone(), &ids);
            tokio::pin!(save);
            assert!(futures::poll!(&mut save).is_pending());
            assert!(c.save.try_lock().is_err());
            complete(&c, d);
        }
        drop(publication);
        assert_eq!(c.with(|s| s.stored.reports.len()), 3);
        c.finish_wait(tool, "wait", out, &ids).await?;
        c.finish(Some(TurnOutcome::Completed)).await?;
        let restored = Conversations::load(db).await?.get(c.id).await?.unwrap();
        let pending = restored.with(|s| s.stored.reports.clone());
        assert_eq!(pending.len(), 2);
        assert_eq!(pending[0]["id"], json!(a));
        assert_eq!(pending[1]["id"], json!(d));
        let history = serde_json::to_string(&restored.active_history().2)?;
        assert_eq!(history.matches("evidence").count(), 1);
        Ok(())
    }

    #[tokio::test]
    async fn wait_save_failure_does_not_publish_success_or_consume_reports() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = start(&chats).await?;
        let a = register(&c)?.0;
        let b = register(&c)?.0;
        complete(&c, a);
        complete(&c, b);
        let args = json!({"ids":[b],"mode":"all"});
        let tool = Uuid::new_v4();
        c.tool_started(tool, "subagent_wait", &args);
        c.persist().await?;
        let mut events = c.open().events;
        let (out, ids) = c.control("subagent_wait", &args).await?;
        sqlx::query(
            "CREATE TRIGGER reject BEFORE INSERT ON conversation_entries
             FOR EACH ROW WHEN (NEW.stream = 'history') EXECUTE FUNCTION public.unum_test_fail('test')",
        )
        .execute(&db.pool)
        .await?;
        assert!(c.finish_wait(tool, "wait", out, &ids).await.is_err());
        assert_eq!(c.with(|s| s.stored.reports.len()), 2);
        while let Ok(event) = events.try_recv() {
            assert!(!matches!(event, CoreToClient::ToolResult { ok: true, .. }));
        }
        sqlx::query("DROP TRIGGER reject ON conversation_entries").execute(&db.pool).await?;
        c.finish(Some(TurnOutcome::Failed)).await?;
        let restored = Conversations::load(db).await?.get(c.id).await?.unwrap();
        assert_eq!(restored.with(|s| s.stored.reports.len()), 2);
        assert!(!serde_json::to_string(&restored.active_history().2)?.contains("evidence"));
        Ok(())
    }

    #[tokio::test]
    async fn repeated_poll_and_invalid_ids_preserve_all_workers() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        let c = start(&chats).await?;
        let jobs = (0..100).map(|_| register(&c)).collect::<Result<Vec<_>>>()?;
        let ids = jobs.iter().map(|j| j.0).collect::<Vec<_>>();
        for bad in [
            json!([ids[0], "invalid"]),
            json!([ids[0], Uuid::new_v4()]),
            json!(ids[..17]),
            json!([ids[0], ids[0]]),
        ] {
            assert!(c.control("subagent_cancel", &json!({"ids":bad})).await.is_err());
            assert!(
                c.control("subagent_wait", &json!({"ids":bad,"mode":"all","timeout_ms":0})).await.is_err()
            );
        }
        let before = c.active_history().2.len();
        for _ in 0..100 {
            let (list, _) = c.control("subagent_list", &json!({})).await?;
            assert_eq!(serde_json::from_str::<Value>(&list)?["runs"].as_array().unwrap().len(), 100);
            let (out, reports) =
                c.control("subagent_wait", &json!({"ids":ids[..16],"mode":"any","timeout_ms":0})).await?;
            assert!(reports.is_empty() && serde_json::from_str::<Value>(&out)?["timed_out"] == true);
        }
        assert_eq!(c.active_history().2.len(), before);
        assert!(jobs.iter().all(|j| !*j.2.borrow()));
        for id in &ids {
            complete(&c, *id);
        }
        let (list, _) = c.control("subagent_list", &json!({})).await?;
        assert_eq!(serde_json::from_str::<Value>(&list)?["runs"].as_array().unwrap().len(), RECENT);
        assert_eq!(c.with(|s| s.stored.reports.len()), 100);
        Ok(())
    }

    #[tokio::test]
    async fn wait_wakes_once_preserves_unselected_and_never_replays() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = start(&chats).await?;
        let (a, _, _rx) = register(&c)?;
        let (b, _, _ry) = register(&c)?;
        let args = json!({"ids":[a,b],"mode":"any"});
        let tool = Uuid::new_v4();
        c.tool_started(tool, "subagent_wait", &args);
        let wait = c.control("subagent_wait", &args);
        tokio::pin!(wait);
        assert!(futures::poll!(&mut wait).is_pending());
        complete(&c, b);
        let (out, ids) = tokio::time::timeout(Duration::from_secs(1), wait).await??;
        assert_eq!(ids, [b]);
        assert!(out.contains("evidence") && !out.contains("private"));
        let (partial, _) =
            c.control("subagent_wait", &json!({"ids":[a,b],"mode":"all","timeout_ms":0})).await?;
        assert_eq!(serde_json::from_str::<Value>(&partial)?["timed_out"], true);
        // A second worker finishes between snapshot and tool-result publication.
        complete(&c, a);
        c.finish_wait(tool, "wait", out, &ids).await?;
        let (out, ids) = c.control("subagent_wait", &json!({"ids":[a,b],"mode":"all"})).await?;
        assert_eq!(ids, [a]);
        assert_eq!(serde_json::from_str::<Value>(&out)?["timed_out"], false);
        assert!(c.apply_reports().await?);
        assert!(!c.apply_reports().await?);
        let (out, ids) = c.control("subagent_wait", &args).await?;
        assert!(ids.is_empty() && !out.contains("evidence"));
        c.finish(Some(TurnOutcome::Completed)).await?;
        assert!(!c.report_ready());
        let restored = Conversations::load(db).await?.get(c.id).await?.unwrap();
        assert!(restored.with(|st| st.stored.reports.is_empty()));
        assert_eq!(
            restored
                .active_history()
                .2
                .iter()
                .filter(|m| m.content.as_deref().is_some_and(|s| s.contains("evidence")))
                .count(),
            2
        );
        Ok(())
    }
    #[tokio::test]
    async fn controls_are_scoped_and_invalid_batches_never_partially_cancel() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        let c = start(&chats).await?;
        let other = start(&chats).await?;
        let (a, _, rx) = register(&c)?;
        let (b, _, ry) = register(&other)?;
        let sync = run();
        c.register_runs(vec![sync.clone()]);
        let (list, _) = c.control("subagent_list", &json!({})).await?;
        assert!(list.contains(&a.to_string()) && !list.contains(&b.to_string()) && !list.contains("private"));
        for args in [
            json!({"ids":[a,b]}),
            json!({"ids":[a,sync.id]}),
            json!({"ids":[a,a]}),
            json!({"ids":[]}),
            json!({"ids":[a],"extra":true}),
        ] {
            assert!(c.control("subagent_cancel", &args).await.is_err());
        }
        for args in [
            json!({"ids":[b],"mode":"any"}),
            json!({"ids":[sync.id],"mode":"all"}),
            json!({"ids":[a],"mode":"other"}),
            json!({"ids":[a],"mode":"all","timeout_ms":MAX_TIMEOUT_MS+1}),
        ] {
            assert!(c.control("subagent_wait", &args).await.is_err());
        }
        assert!(!*rx.borrow() && !*ry.borrow());
        c.control("subagent_cancel", &json!({"ids":[a]})).await?;
        assert!(*rx.borrow() && !*ry.borrow());
        complete(&c, a); // Completion racing a successful cancellation must lose.
        assert_eq!(c.inspect_run(a).unwrap().0.status, Status::Cancelled);
        assert!(c.control("subagent_cancel", &json!({"ids":[a]})).await.is_err());
        assert!(c.with(|s| s.stored.reports.is_empty()));
        Ok(())
    }
    #[tokio::test]
    async fn lagged_wait_and_paged_history_preserve_status_without_replay() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = start(&chats).await?;
        let (id, _, _rx) = register(&c)?;
        let args = json!({"ids":[id],"mode":"all"});
        let tool = Uuid::new_v4();
        c.tool_started(tool, "subagent_wait", &args);
        c.persist().await?;
        let wait = c.control("subagent_wait", &args);
        tokio::pin!(wait);
        assert!(futures::poll!(&mut wait).is_pending());
        complete(&c, id);
        for _ in 0..=EVENT_BUFFER {
            c.notify(CoreToClient::QueueError { message: String::new() });
        }
        let (out, ids) = tokio::time::timeout(Duration::from_secs(1), wait).await??;
        assert_eq!(ids, [id]);
        c.finish_wait(tool, "call", out, &ids).await?;
        let saved: String = sqlx::query_scalar("SELECT payload FROM conversation_entries WHERE conversation_id=$1 AND stream='items' ORDER BY position DESC LIMIT 1").bind(c.id.to_string()).fetch_one(&db.pool).await?;
        assert!(
            matches!(serde_json::from_str::<TranscriptItem>(&saved)?, TranscriptItem::Tool {id,ok:Some(true),output:Some(text),..} if id==tool && text.contains("evidence"))
        );
        assert!(!c.apply_reports().await?);
        c.with(|st| {
            st.stored.items.push(TranscriptItem::User {
                text: "next".into(),
                attachments: vec![],
                route: None,
            });
            st.stored.items.extend((0..120).map(|seconds| TranscriptItem::Thought { seconds }));
        });
        c.finish(Some(TurnOutcome::Completed)).await?;
        assert!(!c.report_ready());
        let restored = Conversations::load(db).await?.get(c.id).await?.unwrap();
        assert!(restored.inspect_run(id).is_none());
        let (out, _) = restored.control("subagent_list", &json!({})).await?;
        assert!(out.contains(&id.to_string()) && !out.contains("evidence"));
        Ok(())
    }

    #[tokio::test]
    async fn steering_and_stop_interrupt_without_cancelling_worker() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        let c = start(&chats).await?;
        let (id, _, rx) = register(&c)?;
        let args = json!({"ids":[id],"mode":"all"});
        let wait = c.control("subagent_wait", &args);
        tokio::pin!(wait);
        assert!(futures::poll!(&mut wait).is_pending());
        c.queue_add(Uuid::new_v4(), "steer".into(), vec![], vec![], SendMode::Steer, Uuid::nil()).await?;
        let (out, _) = tokio::time::timeout(Duration::from_secs(1), wait).await??;
        assert_eq!(serde_json::from_str::<Value>(&out)?["interrupted"], true);
        assert!(c.apply_steering().await?);
        let wait = c.control("subagent_wait", &args);
        tokio::pin!(wait);
        assert!(futures::poll!(&mut wait).is_pending());
        c.stop_queue().await?;
        assert!(tokio::time::timeout(Duration::from_secs(1), wait).await?.is_err());
        assert!(!*rx.borrow());
        Ok(())
    }
}
