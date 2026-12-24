use super::*;
use browser_hub::{HANDOFF_IDLE, Session as Tab};

// Also close on cancellation by guarded(), diagnostics revocation and failed hello.
struct OwnedTab(Arc<Tab>);
impl Drop for OwnedTab {
    fn drop(&mut self) {
        let tab = self.0.clone();
        tokio::spawn(async move { tab.close().await });
    }
}

pub(super) async fn open(
    Extension(app): Extension<AppState>,
    Authed(device): Authed,
    Path(profile): Path<String>,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    let mut enabled = app
        .diagnostics
        .watch(device.id)
        .ok_or_else(|| ApiError::new(StatusCode::FORBIDDEN, "Diagnostics disabled"))?;
    if !app.browsers.configured() {
        return Err(ApiError::new(StatusCode::SERVICE_UNAVAILABLE, "Browser disabled"));
    }
    let browsers = app.browsers.clone();
    Ok(ws.max_message_size(32 * 1024).on_upgrade(move |mut socket| {
        guarded(app, device.id, async move {
            let code = tokio::select! {
                biased;
                _ = enabled.changed() => 4001,
                result = relay(&mut socket, browsers, profile, device.id) => {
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
    profile: String,
    device: Uuid,
) -> anyhow::Result<()> {
    let tab = OwnedTab(browsers.direct(profile).await?);
    let key = tab.0.direct_control().await?;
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
        while tab.0.idle_for() < HANDOFF_IDLE {
            tokio::time::sleep(HANDOFF_IDLE.saturating_sub(tab.0.idle_for())).await;
        }
    };
    tokio::select! {
        _=receive=>(), _=send=>(), _=idle=>(),
        result=tab.0.stream(device,commands,out)=>{result?;}
    }
    Ok(())
}
