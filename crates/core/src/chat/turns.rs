use super::*;

pub async fn start_turn(
    conv: Arc<Conversation>,
    deps: TurnDeps,
    text: String,
    command: Option<unum_proto::client::ChatCommand>,
    route: TurnModel,
    ids: Vec<Uuid>,
    refs: Vec<Uuid>,
) -> Result<()> {
    anyhow::ensure!(conv.db.owner == deps.server.owner, "Conversation unavailable");
    let active = deps.server.active.subscribe();
    anyhow::ensure!(*active.borrow(), "Account disabled");
    prepare_input(&conv, command.as_ref(), false, Direct { text, route, ids, refs }).await?;
    if active.has_changed()? {
        conv.stop();
    }
    tokio::spawn(async move {
        let _ = execute_turn(conv, deps, command, None).await;
    });
    Ok(())
}
pub(super) fn user_message(text: &str, attachments: &[unum_proto::client::Attachment]) -> Result<Message> {
    let mut message = Message::user(text);
    if !attachments.is_empty() {
        let metadata = serde_json::to_string(&attachments)?;
        let files = reference::fill(reference::attachments::FILES, &[("attachments", &metadata)]);
        message.content = Some(format!("{text}\n\n{files}"));
        message.media = attachments
            .iter()
            .filter_map(|a| {
                Some(crate::llm::MediaPart {
                    source: Default::default(),
                    attachment: a.id,
                    mime: a.mime.clone(),
                    width: a.metadata.width?,
                    height: a.metadata.height?,
                    data: None,
                })
            })
            .collect();
    }
    Ok(message)
}

impl Regeneration<'_> {
    pub fn route(&self) -> Option<TurnModel> {
        match self.stored.items.last() {
            Some(TranscriptItem::User { route, .. }) => route.clone(),
            _ => None,
        }
    }

    pub async fn start(mut self, model: TurnModel) -> Result<()> {
        let conv = self.source;
        let Some(TranscriptItem::User { text, route, attachments }) = self.stored.items.last_mut() else {
            bail!("Missing user turn");
        };
        *route = Some(model);
        *self.stored.history.last_mut().context("Missing prompt")? = user_message(text, attachments)?;
        let previous = conv.with(|st| -> Result<_> {
            anyhow::ensure!(!st.deleted && st.activity.is_none(), "Conversation unavailable or busy");
            anyhow::ensure!(st.queue.pending.is_empty(), "Messages are already queued");
            let progress = st.persisted.replacement(&self.stored);
            Ok((
                std::mem::replace(&mut st.stored, self.stored),
                std::mem::replace(&mut st.persisted, progress),
                std::mem::take(&mut st.costs),
            ))
        })?;
        if let Err(err) = prepare_locked(conv, &self.guard, None, false, None, None).await {
            conv.with(|st| (st.stored, st.persisted, st.costs) = previous);
            return Err(err);
        }
        Ok(())
    }
}

pub async fn prepare_turn(
    conv: &Conversation,
    text: String,
    command: Option<&unum_proto::client::ChatCommand>,
    route: TurnModel,
    scheduled: bool,
    ids: Vec<Uuid>,
) -> Result<()> {
    prepare_input(conv, command, scheduled, Direct { text, route, ids, refs: vec![] }).await
}

pub(super) async fn prepare_input(
    conv: &Conversation,
    command: Option<&unum_proto::client::ChatCommand>,
    scheduled: bool,
    input: Direct,
) -> Result<()> {
    use unum_proto::client::ChatCommand;
    let direct = match command {
        None | Some(ChatCommand::Goal { .. } | ChatCommand::GoalResume) => Some(input),
        Some(ChatCommand::GoalPause | ChatCommand::GoalClear) => bail!("Not a turn command"),
        _ => None,
    };
    let guard = conv.save.lock().await;
    prepare_locked(conv, &guard, command, scheduled, direct, None).await
}

pub(super) async fn prepare_locked(
    conv: &Conversation,
    guard: &tokio::sync::MutexGuard<'_, ()>,
    command: Option<&unum_proto::client::ChatCommand>,
    scheduled: bool,
    direct: Option<Direct>,
    promotion: Option<queue::Promotion>,
) -> Result<()> {
    let mut direct = direct;
    let (previous, delivery, goal) = conv.with(|st| {
        // Check under the same lock that stop() takes, before resetting its signal.
        anyhow::ensure!(
            !conv.runtime.as_ref().is_some_and(|r| r.suspended(conv.db.owner)),
            "Account disabled"
        );
        if st.deleted {
            bail!("Conversation deleted");
        }
        if st.activity.is_some() {
            bail!("a reply is still in progress");
        }

        if matches!(command, Some(unum_proto::client::ChatCommand::Resume)) {
            anyhow::ensure!(st.stored.resumable(), NO_RESUME);
        }
        let time = now();
        let activity = Activity { phase: Phase::Preparing, tool: None, started_at: time, updated_at: time };
        // An idle report wake has no user input. Consume the first envelope
        // atomically with admission so a later queue add can never cause an
        // empty generation or a replay of the previous user request.
        let inbox = if direct.is_none() && promotion.is_none() && command.is_none() && !st.persisted.replacing
        {
            anyhow::ensure!(
                !st.hold_reports && !*conv.stop.borrow() && !st.stored.reports.is_empty(),
                "No report ready"
            );
            Some(background::Pending::new(st))
        } else {
            None
        };
        anyhow::ensure!(
            promotion.is_some() || st.queue.pending.is_empty() || (inbox.is_some() && st.queue.paused),
            "Messages are already queued"
        );
        let goal = goal::admit(st, command, direct.as_mut(), scheduled)?;
        let previous = (
            st.status,
            st.stored.summary.updated_at,
            st.stored.scheduled,
            st.stored.usage.clone(),
            st.persisted.replacing,
        );
        st.begin();
        use unum_proto::client::ChatCommand;
        st.turn_trigger = match command {
            Some(ChatCommand::Resume | ChatCommand::GoalResume) => "resume",
            Some(ChatCommand::Goal { .. }) => "goal_start",
            Some(_) => "command",
            None if scheduled => "scheduled",
            None if promotion.is_some() => "queue",
            None if inbox.is_some() => "subagent",
            None if st.persisted.replacing => "regenerate",
            None => "user",
        };
        st.unattended = scheduled;
        st.attention = false;
        st.stored.scheduled = scheduled;
        // A new route or user record invalidates the previous projection.
        st.stored.usage = None;
        st.stream = StreamCost::default();
        st.revision += 1;
        st.activity = Some(activity);

        st.partial = None;
        st.displayed = 0;
        st.stored.summary.updated_at = now();
        conv.stop.send_replace(false);
        Ok((previous, inbox, goal))
    })?;
    let input = direct
        .map(|d| UserInput::Direct(Box::new(d), goal))
        .or_else(|| promotion.map(Box::new).map(UserInput::Queued));
    let delivery = delivery.map(background::Pending::render);
    if let Err(e) = conv.save_staged(guard, None, &[], None, input, delivery).await {
        conv.with(|st| {
            st.activity = None;
            st.status = previous.0;
            st.stored.summary.updated_at = previous.1;
            st.stored.scheduled = previous.2;
            st.stored.usage = previous.3;
            conv.publish_usage(st);
        });
        return Err(e);
    }
    if previous.4 {
        // Replace the old answer on every open device before the first new delta.
        let opened = conv.snapshot(Window::Turns);
        let _ = conv.events.send(CoreToClient::Opened {
            id: Some(conv.id),
            request_id: None,
            revision: opened.revision,
            usage: None,
            item_start: opened.item_start,
            turn_start: opened.turn_start,
            latest_route: None,
            pending_requests: vec![],
            active_runs: vec![],
            pending_delegations: vec![],
            items: opened.items,
            running: true,
            result_seq: opened.result_seq,
            activity: opened.activity,
            goal: opened.goal,
        });
    } else {
        conv.with(|st| {
            conv.emit_locked(st, CoreToClient::Activity { activity: st.activity.clone().unwrap() })
        });
    }
    Ok(())
}
pub async fn execute_turn(
    conv: Arc<Conversation>,
    deps: TurnDeps,
    command: Option<unum_proto::client::ChatCommand>,
    capsule: Option<(String, Option<String>, serde_json::Value, String)>,
) -> Result<bool> {
    anyhow::ensure!(conv.db.owner == deps.server.owner, "Conversation unavailable");
    let (id, trigger) = conv.with(|s| (s.status.turn_id, s.turn_trigger));
    crate::turn_log::scope(conv.id, id.unwrap_or_else(Uuid::new_v4), trigger, async move {
        crate::turn_log::start();
        let outcome = execute_logged(conv, deps, command, capsule).await;
        crate::turn_log::end(match outcome {
            Ok(true) => "cancelled",
            Ok(false) => "completed",
            Err(_) => "failed",
        });
        outcome
    })
    .await
}
async fn execute_logged(
    conv: Arc<Conversation>,
    deps: TurnDeps,
    command: Option<unum_proto::client::ChatCommand>,
    capsule: Option<(String, Option<String>, serde_json::Value, String)>,
) -> Result<bool> {
    let turn = deps.turn(&conv);

    let mut active = deps.server.active.subscribe();
    let outcome = if !*active.borrow() {
        conv.stop();
        Ok(true)
    } else if let Some((name, tool, args, digest)) = capsule {
        let mut stop = conv.stop_signal();
        tokio::select! {
          biased;
          _=crate::agent::stopped(&mut stop)=>Ok(true),
          r=crate::agent::scheduled(&turn,&name,tool,args,&digest)=>match r{Ok(output)=>{conv.on_text(&output);conv.commit_partial().await;Ok(false)},Err(e)=>Err(e)},
        }
    } else {
        use unum_proto::client::ChatCommand;
        let normal = matches!(command, Some(ChatCommand::Goal { .. } | ChatCommand::GoalResume));
        crate::agent::run(&turn, if normal { None } else { command.as_ref() }).await
    };
    // Also covers a stop between retries, outside the streaming select.
    conv.commit_partial().await;
    if let Err(e) = &outcome {
        conv.error(format!("{e:#}")).await;
    }
    // A stop may win even before the first projection, e.g. during MCP
    // discovery. Don't leave a previous turn's estimate on the new transcript.
    if (conv.usage().is_none()
        || !matches!(outcome, Ok(false))
        || matches!(command, Some(unum_proto::client::ChatCommand::Resume)))
        && *active.borrow()
        && let Ok(Ok(usage)) = tokio::select! {
            biased;
            _ = active.changed() => Err(()),
            result = tokio::time::timeout(std::time::Duration::from_secs(2), crate::agent::usage(&turn)) => result.map_err(|_| ()),
        }
    {
        conv.set_usage(usage);
    }
    let result = match &outcome {
        Ok(true) => Some(TurnOutcome::Stopped),
        // Manual compaction can be a no-op. It is not a new assistant reply.
        Ok(false)
            if matches!(
                command,
                Some(unum_proto::client::ChatCommand::Compact { .. } | unum_proto::client::ChatCommand::Help)
            ) =>
        {
            None
        }
        Ok(false) => Some(TurnOutcome::Completed),
        Err(_) => Some(TurnOutcome::Failed),
    };
    if let Err(e) = conv.finish(result).await {
        warn!(id=%conv.id,"saving turn outcome failed: {e:#}");
        return Err(e);
    }
    if !active.has_changed().unwrap_or(true) {
        conv.wake_queue(&deps.server);
    }
    outcome
}
