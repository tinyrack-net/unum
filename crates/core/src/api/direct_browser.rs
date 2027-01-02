use super::*;
use browser_hub::HANDOFF_IDLE;

/// Both or neither: sign in again for a capsule whose refresh the owner approved.
#[derive(serde::Deserialize)]
pub(super) struct SignIn {
    capsule: Option<String>,
    revision: Option<i64>,
}

pub(super) async fn open(
    Extension(app): Extension<AppState>,
    Authed(device): Authed,
    Path(profile): Path<Uuid>,
    axum::extract::Query(query): axum::extract::Query<SignIn>,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    let refresh = match (query.capsule, query.revision) {
        (Some(id), Some(revision)) => {
            let approval = app.runtime.refresh_approval(&id, revision).await.map_err(capsule_error)?;
            if !approval.uses_profile(profile) {
                return Err(ApiError::new(StatusCode::FORBIDDEN, "Profile not approved"));
            }
            Some((id, revision))
        }
        (None, None) => None,
        _ => return Err(ApiError::new(StatusCode::BAD_REQUEST, "expected capsule and revision")),
    };
    // Owner control is an authenticated client operation, not an agent tool
    // or a developer diagnostic. Recheck ownership in direct_tab under its
    // reset barrier too. Never substitute a different profile on deletion.
    app.browsers
        .select(&serde_json::json!({"profile":profile}))
        .await
        .map_err(|_| ApiError::new(StatusCode::NOT_FOUND, "Browser profile unavailable"))?;
    if !app.browsers.configured() {
        return Err(ApiError::new(StatusCode::SERVICE_UNAVAILABLE, "Browser disabled"));
    }
    let browsers = app.browsers.clone();
    let runtime = app.runtime.clone();
    // Dropping the relay registers the closing tab before the socket closes.
    let standalone = refresh.is_none();
    let revoked = async move {
        match refresh {
            Some((id, revision)) => runtime.refresh_revoked(&id, revision).await,
            None => std::future::pending::<()>().await,
        }
    };
    Ok(ws.max_message_size(32 * 1024).on_upgrade(move |mut socket| {
        guarded(app, device.id, async move {
            let code = tokio::select! {
                biased;
                _ = revoked => 4001,
                result = relay(&mut socket, browsers, profile, device.id, standalone) => {
                    if let Err(e) = &result {
                        tracing::debug!("direct browser ended: {e:#}");
                    }
                    if result.is_ok() { 4001 } else { 4003 }
                }
            };
            let close = axum::extract::ws::CloseFrame { code, reason: "".into() };
            let _ =
                tokio::time::timeout(Duration::from_secs(2), socket.send(Message::Close(Some(close)))).await;
        })
    }))
}

async fn relay(
    socket: &mut WebSocket,
    browsers: crate::browser::Browsers,
    profile: Uuid,
    device: Uuid,
    standalone: bool,
) -> anyhow::Result<()> {
    let tab = browsers.direct_tab(profile).await?;
    let key = if standalone { tab.direct_control().await? } else { tab.sign_in_control().await? };
    socket.send(Message::Binary(key.to_vec().into())).await?;
    let (mut sink, mut source) = socket.split();
    let (input, commands) = mpsc::channel(64);
    let (out, mut events) = mpsc::channel::<Vec<u8>>(4);
    let receive = async move {
        while let Some(Ok(message)) = source.next().await {
            match message {
                Message::Binary(bytes) => {
                    if input.send(bytes.to_vec()).await.is_err() {
                        break;
                    }
                }
                Message::Ping(_) | Message::Pong(_) => (),
                _ => break,
            }
        }
    };
    let send = async {
        while let Some(bytes) = events.recv().await {
            if sink.send(Message::Binary(bytes.into())).await.is_err() {
                break;
            }
        }
    };
    let idle = async {
        while tab.idle_for() < HANDOFF_IDLE {
            tokio::time::sleep(HANDOFF_IDLE.saturating_sub(tab.idle_for())).await;
        }
    };
    tokio::select! {
        _=receive=>(), _=send=>(), _=idle=>(),
        result=tab.stream(device,commands,out)=>{result?;}
    }
    Ok(())
}
