use super::*;

pub(super) async fn list_devices(
    Extension(app): Extension<AppState>,
    _: Authed,
) -> Json<Vec<unum_proto::device::OnlineDevice>> {
    Json(app.devices.online())
}

pub(super) async fn request_device_update(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<unum_proto::device::DeviceUpdateResponse> {
    app.devices.request_update(id).map_err(|e| ApiError::new(StatusCode::CONFLICT, e))?;
    Ok(Json(unum_proto::device::DeviceUpdateResponse { ok: true }))
}

pub(super) async fn device_ws(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
    ws: WebSocketUpgrade,
) -> Response {
    ws.on_upgrade(move |socket| guarded(app.clone(), session.id, device_session(app, session, socket)))
}

/// One app connection offering device capabilities. The first message must
/// be `hello`; the connection is dropped when the session is revoked.
async fn device_session(app: AppState, session: Session, socket: WebSocket) {
    use unum_proto::device::{CoreToDevice, DeviceToCore};
    let (mut sink, mut stream) = socket.split();
    let hello = tokio::time::timeout(std::time::Duration::from_secs(10), stream.next()).await;
    let Ok(Some(Ok(Message::Text(text)))) = hello else { return };
    let Ok(DeviceToCore::Hello { platform, app_version, update_state, tools }) =
        serde_json::from_str::<DeviceToCore>(&text)
    else {
        return;
    };
    let (tx, mut rx) = mpsc::channel::<CoreToDevice>(32);
    // Only the device registry owns a strong sender. A heartbeat must not
    // keep the writer (and the revoked socket) alive after sign-out.
    let heartbeat = tx.downgrade();
    info!(device = %session.name, %platform, "device online");
    let id = app.devices.connect((session.id, &session.name), platform, app_version, update_state, tools, tx);
    app.store.db.changed("sessions");
    // A sign-out can race the initial hello after the HTTP upgrade.
    if !matches!(
        sqlx::query("SELECT 1 FROM sessions WHERE id=$1 AND owner_id=$2")
            .bind(session.id.to_string())
            .bind(app.owner.to_string())
            .fetch_optional(&app.store.db.pool)
            .await,
        Ok(Some(_))
    ) {
        app.devices.disconnect(id);
        return;
    }
    let devices = app.devices.clone();
    // The writer ends when the registry drops this connection (session
    // revoked, signed out); that ends the socket too.
    let mut writer = SocketTask::spawn(async move {
        while let Some(msg) = rx.recv().await {
            if !devices.may_send_capture(id, &msg) {
                continue;
            }
            let Ok(text) = serde_json::to_string(&msg) else { continue };
            if sink.send(Message::Text(text.into())).await.is_err() {
                break;
            }
        }
        let _ = sink.close().await;
    });
    loop {
        let msg = tokio::select! {
            m = stream.next() => m,
            _ = &mut writer.0 => break,
        };
        let Some(Ok(msg)) = msg else { break };
        let Message::Text(text) = msg else { continue };
        match serde_json::from_str::<DeviceToCore>(&text) {
            Ok(DeviceToCore::Ping) => {
                let Some(tx) = heartbeat.upgrade() else { break };
                let _ = tx.send(CoreToDevice::Pong).await;
            }
            Ok(DeviceToCore::UpdateHost { environment }) => {
                app.devices.set_update_host(id, environment);
                app.store.db.changed("sessions");
            }
            Ok(DeviceToCore::UpdateState { update_state }) => {
                app.devices.set_update_state(id, update_state);
                app.store.db.changed("sessions");
            }
            Ok(DeviceToCore::CaptureAvailable { enabled }) => app.devices.capture_available(id, enabled),
            Ok(DeviceToCore::CaptureRequest { id: call, packet }) => {
                app.devices.capture_request(id, call, packet)
            }
            Ok(DeviceToCore::CaptureResult { id: call, ok, jpeg, info }) => {
                app.devices.capture_result(id, call, ok, jpeg, info)
            }
            Ok(DeviceToCore::Tools { tools }) => app.devices.set_tools(id, tools),
            Ok(DeviceToCore::Result { id: call, ok, output }) => app.devices.result(id, call, ok, output),
            Ok(DeviceToCore::Hello { .. }) => {}
            Err(_) => warn!("bad device message"),
        }
    }
    app.devices.disconnect(id);
    app.store.db.changed("sessions");
    drop(writer);
    info!(device = %session.name, "device offline");
}
