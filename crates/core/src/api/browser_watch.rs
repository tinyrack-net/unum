use super::*;

pub(super) async fn open(
    Extension(app): Extension<AppState>,
    Authed(device): Authed,
    Path((conversation, tab)): Path<(Uuid, Uuid)>,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    let browser = app.browsers.by_id(conversation, tab)?;
    Ok(ws.max_message_size(1024).on_upgrade(move |socket| {
        guarded(app, device.id, async move {
            let (mut sink, mut source) = socket.split();
            let (input, commands) = mpsc::channel(2);
            let (out, mut events) = mpsc::channel::<Vec<u8>>(1);
            let receive = async move {
                while let Some(Ok(message)) = source.next().await {
                    match message {
                        Message::Binary(data) => {
                            if input.send(data.to_vec()).await.is_err() {
                                break;
                            }
                        }
                        Message::Ping(_) | Message::Pong(_) => (),
                        _ => break,
                    }
                }
            };
            // A slow writer must not keep the subscription alive after handoff.
            let send = async {
                while let Some(data) = events.recv().await {
                    if sink.send(Message::Binary(data.into())).await.is_err() {
                        break;
                    }
                }
                std::future::pending::<()>().await;
            };
            let result = tokio::select! {
                result = browser.observe(commands, out) => result,
                _ = receive => return,
                _ = send => return,
            };
            let code = if result.is_ok() { 4001 } else { 4003 };
            let close = axum::extract::ws::CloseFrame { code, reason: "".into() };
            let _ =
                tokio::time::timeout(Duration::from_secs(2), sink.send(Message::Close(Some(close)))).await;
        })
    }))
}
