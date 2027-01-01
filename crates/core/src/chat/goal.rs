//! The foreground turn owns the active goal. All changes serialize with turn
//! admission, stop and queue promotion under the conversation's save lock.
use super::*;
use anyhow::ensure;
use unum_proto::client::ChatCommand;

pub(crate) fn validate_objective(objective: &str) -> Result<(), &'static str> {
    if objective.trim().is_empty() || objective.chars().count() > 16_384 {
        return Err("A goal needs an objective of 1–16384 characters.");
    }
    Ok(())
}

fn new_goal(st: &State, objective: &str, confirmed: Option<&Goal>) -> Result<Goal> {
    validate_objective(objective).map_err(anyhow::Error::msg)?;
    let current = st.stored.goal.as_ref();
    if let Some(expected) = confirmed {
        ensure!(current == Some(expected), "Goal changed during confirmation");
    } else {
        ensure!(
            current.is_none_or(|g| g.status == GoalStatus::Completed),
            "Replacing an unfinished goal requires user confirmation"
        );
    }
    Ok(Goal {
        id: Some(Uuid::new_v4()),
        objective: objective.trim().to_owned(),
        status: GoalStatus::Active,
        continuations: 0,
        created_at: now(),
        reason: None,
    })
}

fn resumed(mut goal: Goal) -> Result<Goal> {
    ensure!(matches!(goal.status, GoalStatus::Paused | GoalStatus::Blocked), "Goal is not resumable");
    goal.status = GoalStatus::Active;
    goal.continuations = 0;
    goal.reason = None;
    Ok(goal)
}

// Stage the goal and its user message together; neither is visible on a failed write.
pub(super) fn admit(
    st: &State,
    command: Option<&ChatCommand>,
    direct: Option<&mut Direct>,
    scheduled: bool,
) -> Result<Option<Goal>> {
    let (goal, text) = match command {
        Some(ChatCommand::Goal { objective, replace_goal }) => {
            let goal = new_goal(st, objective, replace_goal.as_ref())?;
            let text = goal.objective.clone();
            (goal, text)
        }
        Some(ChatCommand::GoalResume) => {
            let goal = resumed(st.stored.goal.clone().context("No goal to resume")?)?;
            (goal, "/goal resume".into())
        }
        _ => return Ok(None),
    };
    let input = direct.context("Missing goal turn")?;
    ensure!(
        !scheduled && input.ids.is_empty() && input.refs.is_empty(),
        "Expected a foreground goal command"
    );
    input.text = text;
    Ok(Some(goal))
}

impl Conversation {
    pub(crate) fn current_goal(&self) -> Option<Goal> {
        self.with(|st| st.stored.goal.clone())
    }

    /// The first projection chooses a safe boundary. Later users, steering and
    /// worker reports must not move an unchanged snapshot through cached history.
    pub(crate) fn anchored_goal(&self) -> Option<(Goal, usize)> {
        self.with(|st| {
            let goal = st.stored.goal.clone()?;
            let at = *st.goal_anchor.get_or_insert_with(|| {
                let history = &st.stored.history;
                st.persisted.history_base
                    + history
                        .iter()
                        .rposition(|m| matches!(m.role.as_str(), "user" | "subagent_report"))
                        .unwrap_or(0)
            });
            Some((goal, at))
        })
    }

    // Resume in the requesting turn, never spawn a competing foreground task.
    pub(crate) async fn resume_goal(&self, expected: &Goal) -> Result<()> {
        let guard = self.save.lock().await;
        self.with(|st| {
            ensure!(
                st.activity.is_some() && !st.unattended && !*self.stop.borrow(),
                "No active foreground turn"
            );
            ensure!(st.queue.pending.is_empty(), "Messages are already queued");
            ensure!(st.stored.goal.as_ref() == Some(expected), "Goal changed during approval");
            Ok::<_, anyhow::Error>(())
        })?;
        self.write_goal(&guard, Some(resumed(expected.clone())?)).await
    }

    /// Replace an unfinished objective in one write, so a failure keeps the old goal.
    /// Returns whether the goal is active afterwards.
    pub(crate) async fn edit_goal(&self, expected: &Goal, objective: &str, resume: bool) -> Result<bool> {
        validate_objective(objective).map_err(anyhow::Error::msg)?;
        let guard = self.save.lock().await;
        let mut goal = expected.clone();
        ensure!(goal.status != GoalStatus::Completed, "Goal is completed; start a new goal instead");
        let resuming = resume && goal.status != GoalStatus::Active;
        self.with(|st| {
            ensure!(
                st.activity.is_some() && !st.unattended && !*self.stop.borrow(),
                "No active foreground turn"
            );
            ensure!(!resuming || st.queue.pending.is_empty(), "Messages are already queued");
            ensure!(st.stored.goal.as_ref() == Some(expected), "Goal changed during approval");
            Ok::<_, anyhow::Error>(())
        })?;
        goal.objective = objective.trim().to_owned();
        if resuming {
            goal = resumed(goal)?;
        }
        let active = goal.status == GoalStatus::Active;
        self.write_goal(&guard, Some(goal)).await?;
        Ok(active)
    }

    #[cfg(test)]
    pub(crate) fn set_goal_status(&self, status: GoalStatus) {
        self.with(|st| {
            let mut goal = new_goal(st, "test", st.stored.goal.clone().as_ref()).unwrap();
            goal.status = status;
            st.stored.goal = Some(goal);
        });
    }

    pub(crate) fn goal_status(&self) -> Option<GoalStatus> {
        self.with(|st| st.stored.goal.as_ref().map(|g| g.status))
    }

    // Convert the current turn, without adding a second user message or starting a task.
    pub(crate) async fn create_goal(&self, objective: &str) -> Result<()> {
        let guard = self.save.lock().await;
        let goal = self.with(|st| {
            ensure!(
                st.activity.is_some() && !st.unattended && !*self.stop.borrow(),
                "No active foreground turn"
            );
            new_goal(st, objective, None)
        })?;
        self.write_goal(&guard, Some(goal)).await
    }

    pub(crate) fn active_goal(&self) -> Option<Goal> {
        self.with(|st| st.stored.goal.as_ref().filter(|g| g.status == GoalStatus::Active).cloned())
    }

    pub(super) fn publish_goal(&self, st: &mut State, goal: Option<Goal>) {
        if st.stored.goal != goal {
            let (action, reason) = match (&st.stored.goal, &goal) {
                (_, None) => ("clear", "removed"),
                (None, Some(_)) => ("create", "new_goal"),
                (Some(prev), Some(next)) if prev.id != next.id => ("replace", "new_goal"),
                (Some(prev), Some(next)) if prev.status != next.status => match next.status {
                    GoalStatus::Active if prev.objective != next.objective => ("resume", "edited"),
                    GoalStatus::Active => ("resume", "reactivated"),
                    GoalStatus::Paused => ("pause", "paused"),
                    GoalStatus::Blocked => ("resolve", "blocked"),
                    GoalStatus::Completed => ("resolve", "completed"),
                },
                (Some(prev), Some(next)) if prev.continuations != next.continuations => {
                    ("advance", "continuation")
                }
                _ => ("edit", "objective_changed"),
            };
            // Continuation counts and reasons do not change the projected text.
            if st.stored.goal.as_ref().map(|g| (g.status, &g.objective))
                != goal.as_ref().map(|g| (g.status, &g.objective))
            {
                st.goal_anchor = None;
            }
            st.stored.goal = goal.clone();
            crate::turn_log::goal(self.id, action, reason);
            self.emit_locked(st, CoreToClient::GoalChanged { goal });
        }
    }

    async fn write_goal(&self, _guard: &tokio::sync::MutexGuard<'_, ()>, goal: Option<Goal>) -> Result<()> {
        ensure!(!self.with(|st| st.deleted), "Conversation deleted");
        let result = sqlx::query(
            "UPDATE conversations SET goal=$1 WHERE id=$2 AND owner_id=$3 AND archived_at IS NULL",
        )
        .bind(goal.as_ref().map(serde_json::to_string).transpose()?)
        .bind(self.id.to_string())
        .bind(self.db.owner.to_string())
        .execute(&self.db.pool)
        .await?;
        ensure!(result.rows_affected() == 1, "Conversation no longer available");
        self.with(|st| self.publish_goal(st, goal));
        Ok(())
    }

    pub(crate) async fn advance_goal(&self) -> Result<bool> {
        let guard = self.save.lock().await;
        let Some(mut goal) = self.active_goal() else { return Ok(false) };
        if *self.stop.borrow() {
            return Ok(false);
        }
        // Telemetry only: even a saturated counter must not end the run.
        goal.continuations = goal.continuations.saturating_add(1);
        self.write_goal(&guard, Some(goal)).await?;
        Ok(true)
    }

    pub(crate) async fn resolve_goal(&self, status: GoalStatus, reason: String) -> Result<()> {
        ensure!(matches!(status, GoalStatus::Completed | GoalStatus::Blocked), "Invalid goal resolution");
        let guard = self.save.lock().await;
        let Some(mut goal) = self.active_goal() else { return Ok(()) };
        if *self.stop.borrow() {
            return Ok(());
        }
        goal.status = status;
        goal.reason = Some(reason);
        self.write_goal(&guard, Some(goal)).await
    }

    pub(crate) async fn pause_goal(&self, reason: &str) -> Result<()> {
        let guard = self.save.lock().await;
        self.pause_goal_locked(&guard, reason).await
    }

    pub(super) async fn pause_goal_locked(
        &self,
        guard: &tokio::sync::MutexGuard<'_, ()>,
        reason: &str,
    ) -> Result<()> {
        let Some(mut goal) = self.active_goal() else { return Ok(()) };
        goal.status = GoalStatus::Paused;
        goal.reason = Some(reason.into());
        self.write_goal(guard, Some(goal)).await
    }

    pub(crate) async fn control_goal(&self, clear: bool) -> Result<()> {
        self.stop_or_clear_goal(clear, None).await
    }

    pub(crate) async fn stop_or_clear_goal(&self, clear: bool, expected: Option<&Goal>) -> Result<()> {
        let guard = self.save.lock().await;
        let goal = self.current_goal().context("No goal to change")?;
        if let Some(expected) = expected {
            ensure!(!*self.stop.borrow() && expected == &goal, "Goal changed during approval");
        }
        let status = goal.status;
        let stop = if status == GoalStatus::Active {
            self.stop_foreground_locked(&guard).await
        } else {
            ensure!(clear, "Goal is not active");
            Ok(())
        };
        if clear {
            self.write_goal(&guard, None).await?;
        } else {
            self.pause_goal_locked(&guard, "Paused by user").await?;
        }
        stop
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn route() -> TurnModel {
        TurnModel {
            agent_id: None,
            provider: Uuid::nil(),
            model: "mock".into(),
            context_window: None,
            effort: None,
        }
    }

    async fn command(c: &Conversation, cmd: ChatCommand) -> Result<()> {
        prepare_turn(c, String::new(), Some(&cmd), route(), false, vec![]).await
    }

    fn start() -> ChatCommand {
        ChatCommand::Goal { objective: "verify this".into(), replace_goal: None }
    }

    #[tokio::test]
    async fn completed_goals_can_be_replaced_by_user_or_agent() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let c = Conversations::load(db.clone()).await?.create("test", None).await?;
        command(&c, start()).await?;
        for by_agent in [false, true] {
            c.advance_goal().await?;
            c.resolve_goal(GoalStatus::Completed, "verified".into()).await?;
            c.finish(Some(TurnOutcome::Completed)).await?;
            let previous = c.current_goal().unwrap();
            if by_agent {
                prepare_turn(&c, "new request".into(), None, route(), false, vec![]).await?;
                c.create_goal("next").await?;
            } else {
                command(&c, start()).await?;
            }
            let next = c.active_goal().unwrap();
            assert!(next.id.is_some() && next.id != previous.id);
            assert_eq!((next.continuations, next.reason), (0, None));
        }
        assert_eq!(c.active_history().2.len(), 3);
        c.resolve_goal(GoalStatus::Completed, "verified".into()).await?;
        c.finish(Some(TurnOutcome::Completed)).await?;
        assert_eq!(Conversations::load(db).await?.get(c.id).await?.unwrap().current_goal(), c.current_goal());
        Ok(())
    }

    #[tokio::test]
    async fn unfinished_replacement_requires_the_exact_confirmed_snapshot() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let c = Conversations::load(db).await?.create("test", None).await?;
        let replace = |expected| ChatCommand::Goal { objective: "next".into(), replace_goal: Some(expected) };
        command(&c, start()).await?;
        for status in [GoalStatus::Paused, GoalStatus::Blocked] {
            if status == GoalStatus::Paused {
                c.pause_goal("paused").await?;
            } else {
                c.resolve_goal(status, "blocked".into()).await?;
            }
            assert!(c.create_goal("agent").await.is_err());
            c.finish(Some(TurnOutcome::Completed)).await?;
            let saved = c.current_goal().unwrap();
            assert_eq!(saved.status, status);
            let before = c.active_history().2.len();
            assert!(command(&c, start()).await.is_err());
            let mut stale = saved.clone();
            stale.id = Some(Uuid::new_v4());
            assert!(command(&c, replace(stale)).await.is_err());
            let mut changed = saved.clone();
            changed.continuations += 1;
            assert!(command(&c, replace(changed)).await.is_err());
            assert_eq!(c.current_goal().as_ref(), Some(&saved));
            assert_eq!(c.active_history().2.len(), before);
            command(&c, replace(saved)).await?;
            assert_eq!(c.active_goal().unwrap().objective, "next");
        }
        let stale = c.current_goal().unwrap();
        c.resolve_goal(GoalStatus::Completed, "verified".into()).await?;
        c.finish(Some(TurnOutcome::Completed)).await?;
        assert!(command(&c, replace(stale.clone())).await.is_err());
        c.control_goal(true).await?;
        assert!(command(&c, replace(stale)).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn creation_is_single_winner_and_never_publishes_failed_writes() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let c = Conversations::load(db.clone()).await?.create("test", None).await?;
        assert!(c.create_goal("idle").await.is_err());
        prepare_turn(&c, "keep going".into(), None, route(), false, vec![]).await?;
        let mut events = c.open().events;
        assert!(c.create_goal("  ").await.is_err());
        sqlx::query(
            "CREATE TRIGGER fail_goal BEFORE UPDATE OF goal ON conversations
             FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('test')",
        )
        .execute(&db.pool)
        .await?;
        assert!(c.create_goal("failed").await.is_err());
        assert!(c.goal_status().is_none() && events.try_recv().is_err());
        sqlx::query("DROP TRIGGER fail_goal ON conversations").execute(&db.pool).await?;
        let (a, b) = tokio::join!(c.create_goal("A"), c.create_goal("B"));
        assert_ne!(a.is_ok(), b.is_ok());
        let active = c.active_goal().unwrap();
        assert_eq!(active.objective, if a.is_ok() { "A" } else { "B" });
        assert!(matches!(events.try_recv()?, CoreToClient::GoalChanged { goal: Some(g) } if g == active));
        assert!(events.try_recv().is_err());
        assert_eq!(c.active_history().2.len(), 1);
        c.control_goal(true).await?;
        assert!(c.create_goal("late").await.is_err());
        assert!(c.goal_status().is_none());
        Ok(())
    }

    #[tokio::test]
    async fn racing_stop_cannot_leave_an_auto_created_goal_running() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let c = Conversations::load(db.clone()).await?.create("test", None).await?;
        prepare_turn(&c, "keep going".into(), None, route(), false, vec![]).await?;
        let (created, stopped) = tokio::join!(c.create_goal("A"), c.stop_queue());
        stopped?;
        assert_eq!(c.open().goal.map(|g| g.status), created.ok().map(|_| GoalStatus::Paused));
        c.finish(Some(TurnOutcome::Stopped)).await?;
        let restored = Conversations::load(db).await?.get(c.id).await?.unwrap();
        assert_eq!(restored.open().goal, c.open().goal);
        assert!(restored.active_goal().is_none());
        Ok(())
    }

    #[tokio::test]
    async fn approval_cannot_target_changed_goals_or_skip_the_queue() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let c = Conversations::load(db).await?.create("test", None).await?;
        command(&c, start()).await?;
        let stale = c.current_goal().unwrap();
        c.resolve_goal(GoalStatus::Blocked, "need input".into()).await?;
        assert!(c.stop_or_clear_goal(true, Some(&stale)).await.is_err());
        assert!(c.resume_goal(&stale).await.is_err());
        let blocked = c.current_goal().unwrap();
        c.queue_add(Uuid::new_v4(), "later".into(), vec![], vec![], SendMode::FollowUp, Uuid::nil()).await?;
        assert!(c.resume_goal(&blocked).await.is_err());
        assert_eq!(c.current_goal(), Some(blocked));
        Ok(())
    }

    #[tokio::test]
    async fn edits_are_atomic_and_resume_only_on_request() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let c = Conversations::load(db.clone()).await?.create("test", None).await?;
        command(&c, start()).await?;
        c.advance_goal().await?;
        let original = c.current_goal().unwrap();

        // An active goal keeps running in the same turn.
        assert!(c.edit_goal(&original, " second ", false).await?);
        let active = c.active_goal().unwrap();
        assert_eq!((active.objective.as_str(), active.id, active.continuations), ("second", original.id, 1));
        assert!(!*c.stop.borrow());
        assert!(c.edit_goal(&original, "stale", false).await.is_err());
        assert!(c.edit_goal(&active, "  ", false).await.is_err());

        c.resolve_goal(GoalStatus::Blocked, "need input".into()).await?;
        let blocked = c.current_goal().unwrap();
        assert!(!c.edit_goal(&blocked, "third", false).await?);
        let edited = c.current_goal().unwrap();
        assert_eq!((edited.objective.as_str(), edited.status), ("third", GoalStatus::Blocked));

        // A failed write or a waiting message leaves the saved goal untouched.
        sqlx::query(
            "CREATE TRIGGER fail_goal BEFORE UPDATE OF goal ON conversations
             FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('test')",
        )
        .execute(&db.pool)
        .await?;
        assert!(c.edit_goal(&edited, "lost", true).await.is_err());
        sqlx::query("DROP TRIGGER fail_goal ON conversations").execute(&db.pool).await?;
        assert_eq!(c.current_goal().as_ref(), Some(&edited));

        assert!(c.edit_goal(&edited, "fourth", true).await?);
        let resumed = c.active_goal().unwrap();
        assert_eq!(
            (resumed.objective.as_str(), resumed.continuations, &resumed.reason),
            ("fourth", 0, &None)
        );

        c.pause_goal("paused").await?;
        let paused = c.current_goal().unwrap();
        c.queue_add(Uuid::new_v4(), "later".into(), vec![], vec![], SendMode::FollowUp, Uuid::nil()).await?;
        assert!(c.edit_goal(&paused, "queued", true).await.is_err());
        assert_eq!(c.current_goal().as_ref(), Some(&paused));
        assert!(!c.edit_goal(&paused, "fifth", false).await?);

        c.set_goal_status(GoalStatus::Completed);
        let completed = c.current_goal().unwrap();
        assert!(c.edit_goal(&completed, "again", true).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn admission_is_atomic_and_stop_holds_queue() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let c = Conversations::load(db.clone()).await?.create("test", None).await?;
        assert!(command(&c, ChatCommand::GoalResume).await.is_err());
        assert!(command(&c, ChatCommand::Goal { objective: "  ".into(), replace_goal: None }).await.is_err());
        sqlx::query(
            "CREATE TRIGGER fail BEFORE INSERT ON conversation_entries
             FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('test')",
        )
        .execute(&db.pool)
        .await?;
        command(&c, start()).await.unwrap_err();
        assert!(c.open().goal.is_none() && c.open().items.is_empty() && !c.open().running);
        sqlx::query("DROP TRIGGER fail ON conversation_entries").execute(&db.pool).await?;
        let mut events = c.open().events;
        command(&c, start()).await?;
        assert!(
            matches!(events.try_recv()?, CoreToClient::GoalChanged { goal: Some(g) } if Some(&g)==c.active_goal().as_ref())
        );
        assert_eq!(c.active_history().2[0].content.as_deref(), Some("verify this"));
        assert!(command(&c, start()).await.is_err());
        c.queue_add(Uuid::new_v4(), "later".into(), vec![], vec![], SendMode::FollowUp, Uuid::nil()).await?;
        c.control_goal(false).await?;
        assert!(*c.stop.borrow());
        c.resolve_goal(GoalStatus::Completed, "late".into()).await?;
        c.finish(Some(TurnOutcome::Completed)).await?;
        assert!(matches!(c.open().queue, CoreToClient::QueueChanged { paused: true, .. }));
        assert_eq!(c.open().goal.unwrap().status, GoalStatus::Paused);
        assert!(command(&c, ChatCommand::GoalResume).await.is_err());
        c.control_goal(true).await?;
        assert!(Conversations::load(db).await?.get(c.id).await?.unwrap().open().goal.is_none());
        Ok(())
    }

    #[tokio::test]
    async fn restart_failure_stop_and_clear_never_reactivate_work() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let c = Conversations::load(db.clone()).await?.create("test", None).await?;
        command(&c, start()).await?;
        assert!(c.advance_goal().await?);
        let c = Conversations::load(db.clone()).await?.get(c.id).await?.unwrap();
        let paused = c.open().goal.unwrap();
        assert_eq!((paused.status, paused.continuations), (GoalStatus::Paused, 1));
        assert!(!c.open().running);
        command(&c, ChatCommand::GoalResume).await?;
        assert_eq!(c.active_goal().unwrap().continuations, 0);
        c.finish(Some(TurnOutcome::Failed)).await?;
        assert_eq!(c.open().goal.unwrap().status, GoalStatus::Paused);
        command(&c, ChatCommand::GoalResume).await?;
        c.stop_queue().await?;
        c.finish(Some(TurnOutcome::Stopped)).await?;
        assert_eq!(c.open().goal.unwrap().status, GoalStatus::Paused);
        command(&c, ChatCommand::GoalResume).await?;
        c.control_goal(true).await?;
        assert!(*c.stop.borrow());
        assert!(!c.advance_goal().await?);
        c.finish(Some(TurnOutcome::Stopped)).await?;
        assert!(c.open().goal.is_none());
        Ok(())
    }

    #[tokio::test]
    async fn continuations_do_not_pause_and_terminal_states_survive_reopen() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let c = Conversations::load(db.clone()).await?.create("test", None).await?;
        command(&c, start()).await?;
        for _ in 0..201 {
            assert!(c.advance_goal().await?);
        }
        assert_eq!(c.active_goal().unwrap().continuations, 201);
        for status in [GoalStatus::Blocked, GoalStatus::Completed] {
            if status == GoalStatus::Completed {
                command(&c, ChatCommand::GoalResume).await?;
            }
            c.resolve_goal(status, "evidence".into()).await?;
            c.finish(Some(TurnOutcome::Completed)).await?;
            assert_eq!(c.open().goal.unwrap().status, status);
            assert!(c.active_goal().is_none());
        }
        assert!(command(&c, ChatCommand::GoalResume).await.is_err());
        assert_eq!(Conversations::load(db).await?.get(c.id).await?.unwrap().open().goal, c.open().goal);
        Ok(())
    }
}
