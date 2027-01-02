use super::*;

struct EditLease(Uuid, Option<std::sync::Weak<Conversation>>);
impl Drop for EditLease {
    fn drop(&mut self) {
        if let Some(c) = self.1.as_ref().and_then(std::sync::Weak::upgrade) {
            c.release_queue_edit(self.0);
        }
    }
}

/// A projection is private to the socket (a model choice may still be unsent).
/// Rebuild the fixed prompt from current tools and instructions, reusing the
/// conversation's tokenized history. Never hold up Stop or publish a projection
/// that raced with a turn.
fn preview_context(
    app: AppState,
    out: mpsc::Sender<CoreToClient>,
    conv: Option<Arc<Conversation>>,
    project: Option<Uuid>,
    selection: Option<ModelSelection>,
    request_id: Option<u64>,
    revision: u64,
) -> SocketTask {
    SocketTask::spawn(async move {
        let result = match resolve_model(&app, conv.as_deref(), selection).await {
            Ok((llm_for, route)) => {
                estimate_usage(&app, conv.as_deref(), project, route.agent_id, llm_for).await
            }
            Err(e) => Err(e),
        };
        if conv.as_ref().is_some_and(|c| c.context_revision() != revision) {
            return;
        }
        let msg = match result {
            Ok(usage) => CoreToClient::ContextUsage { usage, id: conv.map(|c| c.id), revision, request_id },
            Err(message) if request_id.is_none() => CoreToClient::Error { message },
            // A background projection is not a chat turn (e.g. first setup).
            Err(_) => return,
        };
        let _ = out.send(msg).await;
    })
}

/// Read-only inspector. A dropped socket never cancels work or answers a request.
pub(super) async fn subagent_ws(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
    Path((conversation, id)): Path<(Uuid, Uuid)>,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    let missing = || ApiError::new(StatusCode::NOT_FOUND, "no such run");
    let conv = app.conversations.get(conversation).await?.ok_or_else(missing)?;
    let mut snapshot = match conv.inspect_run(id) {
        Some(live) => live,
        None => (conv.saved_run(id).await?.ok_or_else(missing)?, tokio::sync::watch::channel(()).1),
    };
    let guard = app.clone();
    Ok(ws.on_upgrade(move |mut socket| {
        guarded(guard, session.id, async move {
            loop {
                let (run, mut changes) = snapshot;
                let Ok(text) = serde_json::to_string(&run) else { break };
                if socket.send(Message::Text(text.into())).await.is_err() || !run.status.active() {
                    break;
                }
                loop {
                    tokio::select! {
                        message = socket.recv() => match message {
                            Some(Ok(Message::Ping(_) | Message::Pong(_))) => continue,
                            _ => return,
                        },
                        changed = changes.changed() => {
                            if changed.is_err() { return; }
                            break;
                        }
                    }
                }
                // Bound serialization frequency even for providers streaming one character at a time.
                tokio::time::sleep(Duration::from_millis(75)).await;
                let Some(next) = conv.inspect_run(id) else { break };
                snapshot = next;
            }
            let _ = socket.close().await;
        })
    }))
}

/// Browsers cannot set headers on WebSocket requests, so the token may also
/// come from the `token` query parameter (see [`bearer`]).
pub(super) async fn activity_events(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
    axum::extract::Query(options): axum::extract::Query<unum_proto::client::ActivityOptions>,
    ws: WebSocketUpgrade,
) -> Response {
    ws.on_upgrade(move |socket| {
        guarded(app.clone(), session.id, activity_session(app, AppStream::Direct(socket.split()), options))
    })
}

pub(super) enum AppStream {
    Direct((futures::stream::SplitSink<WebSocket, Message>, futures::stream::SplitStream<WebSocket>)),
    Connect(mpsc::Receiver<String>, mpsc::Sender<String>),
}

enum TextSink {
    Direct(futures::stream::SplitSink<WebSocket, Message>),
    Connect(mpsc::Sender<String>),
}

impl TextSink {
    async fn send(&mut self, text: String) -> Result<(), ()> {
        match self {
            Self::Direct(sink) => sink.send(Message::Text(text.into())).await.map_err(|_| ()),
            Self::Connect(tx) => tx.send(text).await.map_err(|_| ()),
        }
    }
}

impl AppStream {
    fn split(self) -> (TextSink, impl futures::Stream<Item = Result<Message, axum::Error>> + Unpin) {
        match self {
            Self::Direct((sink, stream)) => (TextSink::Direct(sink), stream.left_stream()),
            Self::Connect(mut rx, tx) => {
                let stream = futures::stream::poll_fn(move |cx| rx.poll_recv(cx))
                    .map(|text| Ok(Message::Text(text.into())));
                (TextSink::Connect(tx), stream.right_stream())
            }
        }
    }
}

pub(super) async fn activity_session(
    app: AppState,
    socket: AppStream,
    options: unum_proto::client::ActivityOptions,
) {
    let (mut sink, mut stream) = socket.split();
    let sidebar = &app.conversations.sidebar;
    let period = Duration::from_secs(20);
    let mut heartbeat = tokio::time::interval_at(tokio::time::Instant::now() + period, period);
    heartbeat.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    'resync: loop {
        let Ok((mut event, mut events)) = sidebar.subscribe(options.sparse).await else {
            warn!("activity snapshot unavailable");
            return;
        };
        loop {
            let Ok(text) = serde_json::to_string(&event) else { return };
            if sink.send(text).await.is_err() {
                return;
            }
            event = loop {
                tokio::select! {
                    _ = heartbeat.tick() => break sidebar.heartbeat(),
                    frame = stream.next() => match frame {
                        None | Some(Err(_) | Ok(Message::Close(_))) => return,
                        _ => continue,
                    },
                    result = events.recv() => match result {
                        Ok(change) => break change,
                        Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue 'resync,
                        Err(_) => return,
                    }
                }
            };
        }
    }
}

pub(super) async fn ws_handler(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
    axum::extract::Query(options): axum::extract::Query<ChatOptions>,
    ws: WebSocketUpgrade,
) -> Response {
    let changes = app.archives().subscribe();
    let context_updates = app.context_updates().clone();
    ws.on_upgrade(move |socket| {
        guarded(
            app.clone(),
            session.id,
            chat_session(
                app,
                session.id,
                AppStream::Direct(socket.split()),
                changes,
                context_updates.subscribe(),
                options,
            ),
        )
    })
}

// Replacements end in a user message and require an idle conversation:
// there are no pending controls to carry across this boundary.
fn bound_replacement(event: &mut CoreToClient, lazy: bool) {
    if let CoreToClient::Opened { items, item_start, turn_start, latest_route, .. } = event
        && let Some(TranscriptItem::User { route, .. }) = items.last()
    {
        latest_route.clone_from(route);
        if lazy {
            let (cut, projected) = chat::lazy_tail(items, *item_start, chat::PAGE);
            *item_start += cut;
            *turn_start += items[..cut].iter().filter(|i| matches!(i, TranscriptItem::User { .. })).count();
            *items = projected;
            return;
        }
        let cut = items.len().saturating_sub(chat::PAGE);
        *item_start += cut;
        *turn_start += items.drain(..cut).filter(|i| matches!(i, TranscriptItem::User { .. })).count();
    }
}

/// Strip duplicated delegation payloads only on the display transport. Never
/// modify an approval request, a failed tool's diagnostic or provider history.
#[derive(Default)]
pub(super) struct CompactChat {
    pub(super) pending: std::collections::HashSet<Uuid>,
}

impl CompactChat {
    pub(super) fn compact_items(&mut self, items: &mut [TranscriptItem]) {
        for item in items {
            match item {
                TranscriptItem::Subagent { run } => *run = run.compact(),
                TranscriptItem::Tool { id, name, arguments, ok, output, .. }
                    if chat::delegation_tool(name) =>
                {
                    *arguments = serde_json::json!({});
                    match ok {
                        None => {
                            self.pending.insert(*id);
                        }
                        Some(true) => *output = Some(String::new()),
                        Some(false) => {}
                    }
                }
                _ => {}
            }
        }
    }

    pub(super) fn project(&mut self, event: &mut CoreToClient) {
        match event {
            CoreToClient::Opened { items, active_runs, pending_delegations, .. } => {
                self.pending.clear();
                self.pending.extend(pending_delegations.drain(..));
                for run in active_runs {
                    *run = run.compact();
                }
                self.compact_items(items);
            }
            CoreToClient::ToolCall { id, name, arguments, .. } if chat::delegation_tool(name) => {
                self.pending.insert(*id);
                *arguments = serde_json::json!({});
            }
            CoreToClient::ToolResult { id, ok, output } if self.pending.remove(id) && *ok => output.clear(),
            CoreToClient::SubagentBatch { runs } => {
                for run in runs {
                    *run = run.compact();
                }
            }
            CoreToClient::Subagent { run } => *run = run.compact(),
            _ => {}
        }
    }
}

/// One stream follows one conversation at a time. Turns run in their own
/// task (see [`chat`]), so closing the socket does not cancel a reply.
pub(super) async fn chat_session(
    app: AppState,
    session: Uuid,
    socket: AppStream,
    mut archive_changes: broadcast::Receiver<()>,
    mut changes: tokio::sync::watch::Receiver<()>,
    options: ChatOptions,
) {
    let window = if options.bounded_items {
        chat::Window::page(true, options.lazy_tools)
    } else if options.paged_items {
        chat::Window::Turns
    } else {
        chat::Window::Full
    };
    let mut subscribed = false;
    let (mut sink, mut stream) = socket.split();
    let (out_tx, mut out_rx) = mpsc::channel::<CoreToClient>(256);
    let mut writer = SocketTask::spawn(async move {
        let mut projection = CompactChat::default();
        loop {
            let mut msg = tokio::select! {
                msg = out_rx.recv() => match msg { Some(msg) => msg, None => break },
                change = archive_changes.recv() => match change {
                    Ok(()) => CoreToClient::ConversationsChanged {},
                    // Only the latest invalidation matters; it is still queued.
                    Err(broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(broadcast::error::RecvError::Closed) => break,
                },
            };
            // Regeneration broadcasts one legacy, whole-turn snapshot to all
            // subscribers. Apply the negotiated cap here too, before serialization.
            if options.bounded_items {
                bound_replacement(&mut msg, options.lazy_tools);
            }
            if options.compact_runs {
                projection.project(&mut msg);
            } else if !options.bounded_items
                && let CoreToClient::SubagentBatch { runs } = msg
            {
                // Existing clients expect individual run events.
                for run in runs {
                    let Ok(text) = serde_json::to_string(&CoreToClient::Subagent { run }) else { continue };
                    if sink.send(text).await.is_err() {
                        return;
                    }
                }
                continue;
            }
            let Ok(text) = serde_json::to_string(&msg) else { continue };
            if sink.send(text).await.is_err() {
                break;
            }
        }
    });

    let edit_owner = Uuid::new_v4();
    let mut edit_lease = EditLease(edit_owner, None);
    let release_edit = |c: &Arc<Conversation>| {
        if c.release_queue_edit(edit_owner) {
            c.wake_queue(&app);
        }
    };
    let mut current: Option<Arc<Conversation>> = None;
    // A failed Open must not turn a queued follow-up into a new global chat.
    let mut open_failed = false;
    // The project a new conversation (opened with id None) will belong to.
    let mut new_project: Option<Uuid> = None;
    let mut forward: Option<SocketTask> = None;
    let mut preview: Option<SocketTask> = None;
    let (lagged, mut resync) = mpsc::channel(1);
    loop {
        let Some(Ok(msg)) = (tokio::select! {
            _ = resync.recv() => break,
            result = changes.changed(), if subscribed => {
                if result.is_err() { break; }
                if out_tx.send(CoreToClient::ContextChanged).await.is_err() { break; }
                continue;
            },
            msg = stream.next() => msg,
        }) else {
            break;
        };
        let Message::Text(text) = msg else { continue };
        let send_error = |message: String| {
            let out = out_tx.clone();
            async move {
                let _ = out.send(CoreToClient::Error { message }).await;
            }
        };
        let input = serde_json::from_str::<ClientToCore>(&text);
        if matches!(input, Ok(ClientToCore::Open { .. } | ClientToCore::Usage { .. }))
            && let Some(task) = preview.take()
        {
            drop(task);
        }
        match input {
            Ok(ClientToCore::Ping) => {
                let _ = out_tx.send(CoreToClient::Pong).await;
            }
            Ok(ClientToCore::Open { id, project, request_id, selection, queue }) => {
                changes.borrow_and_update();
                subscribed = request_id.is_some();
                if let Some(f) = forward.take() {
                    drop(f);
                }
                if let Some(c) = current.take() {
                    release_edit(&c);
                }
                open_failed = true;
                new_project = None;
                let Some(id) = id else {
                    if let Some(pid) = project {
                        match app.projects.get(pid).await {
                            Ok(Some(_)) => new_project = Some(pid),
                            _ => {
                                send_error("This project no longer exists.".into()).await;
                                continue;
                            }
                        }
                    }
                    open_failed = false;
                    let _ = out_tx
                        .send(CoreToClient::Opened {
                            id: None,
                            request_id,
                            revision: 0,
                            usage: None,
                            item_start: 0,
                            turn_start: 0,
                            latest_route: None,
                            active_runs: vec![],
                            pending_requests: vec![],
                            pending_delegations: vec![],
                            items: vec![],
                            running: false,
                            result_seq: 0,
                            activity: None,
                            goal: None,
                        })
                        .await;
                    if queue {
                        let _ = out_tx
                            .send(CoreToClient::QueueChanged { revision: 0, paused: false, pending: vec![] })
                            .await;
                    }
                    if request_id.is_some() {
                        preview = Some(preview_context(
                            app.clone(),
                            out_tx.clone(),
                            None,
                            new_project,
                            selection,
                            request_id,
                            0,
                        ));
                    }
                    continue;
                };
                let Ok(result) = app.conversations.get(id).await else {
                    send_error("Could not load this conversation.".into()).await;
                    continue;
                };
                let Some(conv) = result else {
                    send_error("This conversation no longer exists.".into()).await;
                    continue;
                };
                let Ok(mut opened) = conv.open_socket(window).await else {
                    send_error("Could not load the transcript.".into()).await;
                    continue;
                };
                if let Err(e) = app.attachments.mark_removed(id, &mut opened.items).await {
                    send_error(e.to_string()).await;
                    continue;
                }
                // Commands can run under a temporary model. Don't restore a
                // different model's snapshot as the next input after a reopen.
                if !opened.running
                    && let Some(saved) = &opened.usage
                {
                    let route = conv.route();
                    // A settings edit or fresh discovery can change the window or just its source.
                    let settings = app.store.llm().await.ok();
                    let current = settings.as_ref().and_then(|s| s.route(route.as_ref()));
                    if current.is_none_or(|(p, model, configured)| {
                        route.as_ref().is_none_or(|r| r.provider != p.id)
                            || model != saved.model
                            || app.models.for_provider(p, &model, configured)
                                != (saved.window, saved.window_source)
                    }) {
                        opened.usage = None;
                    }
                }
                let needs_projection = !opened.running || opened.usage.is_none();
                let _ = out_tx
                    .send(CoreToClient::Opened {
                        id: Some(id),
                        request_id,
                        revision: opened.revision,
                        usage: if opened.running || selection.is_none() { opened.usage } else { None },
                        item_start: opened.item_start,
                        turn_start: opened.turn_start,
                        latest_route: opened.latest_route,
                        active_runs: opened.active_runs,
                        pending_requests: opened.pending_requests,
                        pending_delegations: opened.pending_delegations,
                        items: opened.items,
                        running: opened.running,
                        result_seq: opened.result_seq,
                        activity: opened.activity,
                        goal: opened.goal,
                    })
                    .await;
                if queue {
                    let _ = out_tx.send(opened.queue).await;
                }
                forward = Some(follow(opened.events, out_tx.clone(), lagged.clone()));
                if request_id.is_some() && needs_projection {
                    preview = Some(preview_context(
                        app.clone(),
                        out_tx.clone(),
                        Some(conv.clone()),
                        None,
                        if opened.running { None } else { selection },
                        request_id,
                        opened.revision,
                    ));
                }
                edit_lease.1 = Some(Arc::downgrade(&conv));
                current = Some(conv);
                open_failed = false;
            }
            Ok(ClientToCore::QueueAdd { id, text, attachments, attachment_refs, steer, interrupt }) => {
                let mode = if interrupt {
                    SendMode::Interrupt
                } else if steer {
                    SendMode::Steer
                } else {
                    SendMode::FollowUp
                };
                let message = match &current {
                    Some(c) => c
                        .queue_add(id, text, attachments, attachment_refs, mode, session)
                        .await
                        .err()
                        .map(|e| e.to_string()),
                    None => Some("No conversation is open.".into()),
                };
                if message.is_none()
                    && let Some(c) = &current
                {
                    c.wake_queue(&app);
                }
                let _ = out_tx.send(CoreToClient::QueueAck { id, message }).await;
            }
            Ok(ClientToCore::QueueChange { revision, action, id, text, index }) => {
                let result = match &current {
                    Some(c) => c.queue_change(edit_owner, revision, action, id, text, index).await,
                    None => Err(anyhow::anyhow!("No conversation is open.")),
                };
                match result {
                    Err(e) => {
                        let _ = out_tx.send(CoreToClient::QueueError { message: e.to_string() }).await;
                    }
                    Ok(()) => {
                        if matches!(action, unum_proto::client::QueueAction::BeginEdit)
                            && let Some(id) = id
                        {
                            let _ = out_tx.send(CoreToClient::QueueEditing { id }).await;
                        }
                        if let Some(c) = &current {
                            c.wake_queue(&app);
                        }
                    }
                }
            }
            Ok(input @ (ClientToCore::UserMessage { .. } | ClientToCore::ExecuteCommand { .. })) => {
                use unum_proto::client::ChatCommand;
                if open_failed {
                    send_error("Open a conversation before sending a message.".into()).await;
                    continue;
                }
                // Archive/restore can replace the live object while this socket
                // still holds the old one. Require a fresh Open in that case.
                if let Some(conv) = &current
                    && !app.conversations.current(conv.id).is_some_and(|live| Arc::ptr_eq(&live, conv))
                {
                    send_error("This conversation is no longer open.".into()).await;
                    continue;
                }
                let (text, command, selection, attachments, attachment_refs) = match input {
                    ClientToCore::UserMessage { text, selection, attachments, attachment_refs } => {
                        (text, None, selection, attachments, attachment_refs)
                    }
                    ClientToCore::ExecuteCommand { command, selection } => {
                        if matches!(command, ChatCommand::GoalPause | ChatCommand::GoalClear) {
                            let Some(conv) = &current else {
                                send_error("No goal to change.".into()).await;
                                continue;
                            };
                            if let Err(e) = conv.control_goal(matches!(command, ChatCommand::GoalClear)).await
                            {
                                send_error(e.to_string()).await;
                            }
                            continue;
                        }
                        if current.is_none()
                            && matches!(command, ChatCommand::Goal { replace_goal: Some(_), .. })
                        {
                            send_error("Goal changed during confirmation".into()).await;
                            continue;
                        }
                        let notice = match &command {
                            ChatCommand::Goal { objective, .. } => chat::validate_objective(objective).err(),
                            ChatCommand::GoalResume if current.is_none() => Some("No goal to resume."),
                            ChatCommand::Help => Some(
                                "/goal <objective> — start a goal\n/goal pause | resume | clear — manage the goal\n/compact [focus] — summarize older messages\n/resume — Continue an interrupted chat from saved results\n/help — list commands\n// — send a literal slash",
                            ),
                            ChatCommand::Resume if current.is_none() => Some(chat::NO_RESUME),
                            _ if current.is_none() => Some("No conversation to compact yet."),
                            _ => None,
                        };
                        if let Some(text) = notice {
                            let _ = out_tx.send(CoreToClient::CommandResult { text: text.into() }).await;
                            continue;
                        }
                        let title = match &command {
                            ChatCommand::Goal { objective, .. } => objective.trim().to_owned(),
                            _ => String::new(),
                        };
                        (title, Some(command), selection, vec![], vec![])
                    }
                    _ => unreachable!(),
                };
                if let Some(task) = preview.take() {
                    drop(task);
                }
                let (llm_for, route) = match resolve_model(&app, current.as_deref(), selection).await {
                    Ok(r) => r,
                    Err(message) => {
                        send_error(message).await;
                        continue;
                    }
                };
                if current.is_none() && !attachment_refs.is_empty() {
                    send_error("No such attachment in this conversation".into()).await;
                    continue;
                }
                let conv = match current.clone() {
                    Some(c) => c,
                    None => match app.conversations.create(&text, new_project).await {
                        Ok(c) => {
                            let _ = out_tx.send(CoreToClient::Created { conversation: c.summary() }).await;
                            forward = Some(follow(c.open().events, out_tx.clone(), lagged.clone()));
                            edit_lease.1 = Some(Arc::downgrade(&c));
                            current = Some(c.clone());
                            c
                        }
                        Err(e) => {
                            send_error(format!("{e:#}")).await;
                            continue;
                        }
                    },
                };
                let llm = llm_for(conv.id);
                let mut deps = match turn_deps(&app, &conv, llm, route.agent_id).await {
                    Ok(d) => d,
                    Err(e) => {
                        send_error(e.to_string()).await;
                        continue;
                    }
                };
                deps.session = Some(session);
                if let Err(e) =
                    chat::start_turn(conv, deps, text, command, route, attachments, attachment_refs).await
                {
                    send_error(format!("{e:#}")).await;
                }
            }
            Ok(ClientToCore::Usage { selection, request_id }) => {
                let revision = current.as_ref().map_or(0, |c| c.context_revision());
                preview = Some(preview_context(
                    app.clone(),
                    out_tx.clone(),
                    current.clone(),
                    new_project,
                    selection,
                    request_id,
                    revision,
                ));
            }
            Ok(ClientToCore::Stop) => {
                if let Some(c) = &current
                    && let Err(e) = c.stop_queue().await
                {
                    let _ = out_tx.send(CoreToClient::QueueError { message: e.to_string() }).await;
                }
            }
            Ok(ClientToCore::Respond { request, response }) => {
                let Some(c) = &current else {
                    send_error("No conversation is open.".into()).await;
                    continue;
                };
                // The answer (including credential values) is handled by the
                // conversation and never echoed back.
                if let Err(e) = c.respond(&app.vault, request, response).await {
                    send_error(format!("{e:#}")).await;
                }
            }
            Err(e) => {
                // Invalid action/index or attachment IDs are queue failures,
                // not turn errors. Preserve the add correlation ID if valid.
                let frame = serde_json::from_str::<serde_json::Value>(&text).unwrap_or_default();
                let error = match frame["type"].as_str() {
                    Some("queue_change") => {
                        CoreToClient::QueueError { message: "Invalid queue change".into() }
                    }
                    Some("queue_add") => match frame["id"].as_str().and_then(|id| id.parse().ok()) {
                        Some(id) => {
                            CoreToClient::QueueAck { id, message: Some("Invalid queued message".into()) }
                        }
                        None => CoreToClient::QueueError { message: "Invalid message ID".into() },
                    },
                    _ => CoreToClient::Error { message: format!("bad message: {e}") },
                };
                let _ = out_tx.send(error).await;
            }
        }
    }
    if let Some(c) = current {
        release_edit(&c);
    }
    if let Some(f) = forward.take() {
        drop(f);
    }
    if let Some(task) = preview {
        drop(task);
    }
    drop(out_tx);
    let _ = (&mut writer.0).await;
}

/// Forwards a conversation's live events to one socket.
fn follow(
    mut events: tokio::sync::broadcast::Receiver<CoreToClient>,
    out: mpsc::Sender<CoreToClient>,
    lagged: mpsc::Sender<()>,
) -> SocketTask {
    SocketTask::spawn(async move {
        loop {
            match events.recv().await {
                Ok(ev) => {
                    if out.send(ev).await.is_err() {
                        break;
                    }
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(n)) => {
                    warn!("chat listener lagged by {n} events");
                    // Force a new atomic open rather than appending deltas to a corrupt snapshot.
                    let _ = lagged.try_send(());
                    break;
                }
                Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
            }
        }
    })
}
