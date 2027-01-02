use super::*;

use unum_proto::browser::{BrowserTab, NewProfile, ProfileInfo, ResetProfile, Screenshot, UpdateProfile};
pub(super) async fn update_browser_profile(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(body): Json<UpdateProfile>,
) -> Result<StatusCode, ApiError> {
    app.browsers.update_profile(id, &body).await?;
    // Capsules that refresh with this profile show its name.
    app.runtime.changed();
    Ok(StatusCode::NO_CONTENT)
}
pub(super) async fn unlink_browser_login(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path((profile, id)): Path<(Uuid, Uuid)>,
) -> Result<StatusCode, ApiError> {
    app.browsers.unlink_login(profile, id).await?;
    Ok(StatusCode::NO_CONTENT)
}
pub(super) async fn reset_browser_profile(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(body): Json<ResetProfile>,
) -> Result<StatusCode, ApiError> {
    tokio::spawn(async move { app.browsers.reset_profile(id, body.unlink).await })
        .await
        .map_err(|_| ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "profile reset failed"))??;
    Ok(StatusCode::NO_CONTENT)
}
pub(super) async fn remove_browser_profile(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    tokio::spawn(async move {
        app.browsers.remove_profile(id).await?;
        // Stops refreshes and sign-in viewers approved for it.
        app.runtime.changed();
        Ok::<_, ApiError>(())
    })
    .await
    .map_err(|_| ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "profile removal failed"))??;
    Ok(StatusCode::NO_CONTENT)
}
pub(super) async fn browser_profiles(
    Extension(app): Extension<AppState>,
    _: Authed,
) -> ApiResult<Vec<ProfileInfo>> {
    Ok(Json(app.browsers.profile_settings(&app.vault).await?))
}
pub(super) async fn add_browser_profile(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(body): Json<NewProfile>,
) -> ApiResult<ProfileInfo> {
    Ok(Json(app.browsers.add_profile(body).await?))
}
pub(super) async fn browser_tabs(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<Vec<BrowserTab>> {
    Ok(Json(app.browsers.tabs(id).await))
}
pub(super) async fn browser_preview(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path((id, tab)): Path<(Uuid, Uuid)>,
) -> Result<Response, ApiError> {
    let shot: Screenshot = app
        .browsers
        .by_id(id, tab)?
        .preview()
        .await
        .map_err(|_| ApiError::new(StatusCode::CONFLICT, "protected page"))?;
    Ok(([("cache-control", "private, no-store")], Json(shot)).into_response())
}
pub(super) async fn take_browser(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path((id, tab)): Path<(Uuid, Uuid)>,
) -> Result<StatusCode, ApiError> {
    let conv =
        app.conversations.current(id).ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not open"))?;
    app.browsers.take(conv, tab).await?;
    Ok(StatusCode::NO_CONTENT)
}
pub(super) async fn reset_browser(
    Extension(app): Extension<AppState>,
    _: Authed,
) -> Result<StatusCode, ApiError> {
    // A disconnected client must not interrupt disposal or the final deletion.
    tokio::spawn(async move { app.browsers.reset().await })
        .await
        .map_err(|_| ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "browser reset failed"))??;
    Ok(StatusCode::NO_CONTENT)
}

pub(super) async fn viewer(
    Extension(app): Extension<AppState>,
    Authed(device): Authed,
    Path((id, request)): Path<(Uuid, Uuid)>,
    Json(packet): Json<unum_proto::browser::ViewerPacket>,
) -> ApiResult<unum_proto::browser::ViewerReply> {
    let conv = app
        .conversations
        .current(id)
        .filter(|c| c.browser_pending(request))
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "browser request ended"))?;
    let reply = app
        .browsers
        .controller(&conv, request)
        .await?
        .viewer(device.id, packet)
        .await
        .map_err(|e| ApiError::new(StatusCode::CONFLICT, e))?;
    if reply.returned {
        conv.browser_returned(request)?;
        conv.persist_logged().await;
    }
    Ok(Json(reply))
}

/// Relays sealed frames and input. The server process outside browser-hub
/// never holds the key. Closing the socket keeps the page paused for the user.
pub(super) async fn browser_ws(
    Extension(app): Extension<AppState>,
    Authed(device): Authed,
    Path((id, request)): Path<(Uuid, Uuid)>,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    let conv = app
        .conversations
        .current(id)
        .filter(|c| c.browser_pending(request))
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "browser request ended"))?;
    let browser = app.browsers.controller(&conv, request).await?;
    let guard = app.clone();
    Ok(ws.max_message_size(32 * 1024).on_upgrade(move |socket| {
        guarded(guard, device.id, async move {
            let (mut sink, mut source) = socket.split();
            let (input, commands) = mpsc::channel(64);
            let (out, mut events) = mpsc::channel::<Vec<u8>>(4);
            let receive = async move {
                while let Some(Ok(message)) = source.next().await {
                    match message {
                        Message::Binary(data) => {
                            if input.send(data.to_vec()).await.is_err() {
                                break;
                            }
                        }
                        Message::Close(_) => break,
                        _ => {}
                    }
                }
            };
            let send = async {
                while let Some(data) = events.recv().await {
                    if sink.send(Message::Binary(data.into())).await.is_err() {
                        break;
                    }
                }
            };
            // Dropping `input` ends the stream, which then releases the screencast.
            let run = async {
                let result = browser.stream(device.id, commands, out).await;
                if matches!(result, Ok(true)) && conv.browser_returned(request).is_ok() {
                    conv.persist_logged().await;
                }
                result
            };
            // A replacement can revoke a quiet viewer without another input packet.
            let (finished, done) = tokio::sync::oneshot::channel();
            let read = async {
                tokio::select! {
                    _ = receive_until(receive, &conv, request) => (),
                    _ = done => (),
                }
            };
            let run = async {
                let result = run.await;
                let _ = finished.send(());
                result
            };
            let ((), (), result) = tokio::join!(read, send, run);
            // Codes tell the app whether to reconnect. Reasons stay generic.
            let code = match result {
                Ok(true) => 4000,
                _ if !conv.browser_pending(request) => 4001,
                Err(e) if e.to_string().contains("another device") || e.to_string().contains("elsewhere") => {
                    4002
                }
                _ => 4003,
            };
            let frame = axum::extract::ws::CloseFrame { code, reason: "".into() };
            let _ = sink.send(Message::Close(Some(frame))).await;
        })
    }))
}

/// Stops taking input once the request is answered elsewhere.
async fn receive_until(receive: impl Future<Output = ()>, conv: &Conversation, request: Uuid) {
    tokio::pin!(receive);
    loop {
        tokio::select! {
            _ = &mut receive => return,
            _ = tokio::time::sleep(Duration::from_secs(1)) => {
                if !conv.browser_pending(request) { return; }
            }
        }
    }
}
