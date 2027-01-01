//! Management and notifications. Identity and owner scope come from the existing auth middleware.
pub(crate) mod notifications;

use axum::{
    Extension, Json, Router,
    extract::Path,
    http::{HeaderValue, StatusCode, header::CACHE_CONTROL},
    middleware::map_response,
    response::{IntoResponse, Response},
    routing::{delete, get, post},
};
use unum_proto::connect::{
    ApproveConnectInvite, ConnectCapabilities, ConnectDeviceView, ConnectInvite, ConnectInviteStatus,
    ConnectSettings, ConnectSettingsState, IssueConnectInvite, IssuedConnectInvite, PatchConnectDevice,
    UpdateConnectSettings, connect_server_name,
};
use uuid::Uuid;

use super::{ApiError, AppState, Authed};
use crate::connect::{ServerIdentity, invite_link};

pub(super) fn routes() -> Router {
    Router::new()
        .route(
            "/connect/notifications",
            get(notifications::direct).put(notifications::direct).delete(notifications::direct),
        )
        .route("/connect/capabilities", get(capabilities))
        .route("/connect/settings", get(settings).put(update_settings))
        .route("/connect/origin", axum::routing::put(change_origin))
        .route("/connect/devices", get(devices))
        .route("/connect/devices/{id}", delete(revoke).patch(patch_device))
        .route("/connect/invites", post(issue))
        .route("/connect/invites/{id}", get(status).delete(cancel))
        .route("/connect/invites/{id}/approve", post(approve))
        .layer(map_response(management_response))
}

async fn management_response(mut response: Response) -> Response {
    // Axum path and JSON rejections can quote arbitrary request data.
    let code = response.status();
    if code.is_client_error() || code.is_server_error() {
        response = ApiError::new(code, "connect request failed").into_response();
    }
    response.headers_mut().insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}

fn unavailable(_: anyhow::Error) -> StatusCode {
    StatusCode::SERVICE_UNAVAILABLE
}

// Direct HTTP router only. Never merge this route into connect_read_routes.
async fn capabilities(
    Extension(app): Extension<AppState>,
    Authed(actor): Authed,
) -> Result<Json<ConnectCapabilities>, StatusCode> {
    super::accounts::authorize_direct(&app, actor, false).await?;
    Ok(Json(app.args.connect.capabilities().await))
}

async fn settings(
    Extension(app): Extension<AppState>,
    Authed(actor): Authed,
) -> Result<Json<ConnectSettings>, StatusCode> {
    super::accounts::authorize_direct(&app, actor, true).await?;
    app.args.connect.settings().await.map(Json).map_err(unavailable)
}

async fn change_origin(
    Extension(app): Extension<AppState>,
    Authed(actor): Authed,
    Json(body): Json<unum_proto::connect::ChangeConnectOrigin>,
) -> Result<Json<ConnectSettings>, StatusCode> {
    let requester = (actor.owner, actor.id);
    super::accounts::authorize_direct(&app, actor, true).await?;
    if !crate::connect::valid_origin(&body.origin)
        || body.policy != crate::store::connect::settings::POLICY
        || body.revision < 0
        || body.revision == i64::MAX
    {
        return Err(StatusCode::BAD_REQUEST);
    }
    let controller = app.args.connect.clone();
    if controller.setup_offer().is_none() {
        return Err(StatusCode::FORBIDDEN);
    }
    tokio::spawn(async move {
        controller.change_origin(body.revision, body.origin.trim_end_matches('/'), requester).await
    })
    .await
    .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?
    .map_err(unavailable)?
    .map(Json)
    .ok_or(StatusCode::CONFLICT)
}

fn check_update(current: &ConnectSettings, body: &UpdateConnectSettings) -> Result<(), StatusCode> {
    if matches!(current.state, ConnectSettingsState::Managed | ConnectSettingsState::Unavailable) {
        return Err(StatusCode::FORBIDDEN);
    }
    if body.enabled != (body.remote_access_enabled || body.mobile_notifications_enabled)
        || (body.mobile_notifications_enabled && !current.push_supported)
        || body.policy != crate::store::connect::settings::POLICY
        || current.origin.as_deref() != Some(body.origin.as_str())
        || body.origin.is_empty()
    {
        return Err(StatusCode::BAD_REQUEST);
    }
    if body.revision != current.revision {
        return Err(StatusCode::CONFLICT);
    }
    Ok(())
}

async fn update_settings(
    Extension(app): Extension<AppState>,
    Authed(actor): Authed,
    Json(body): Json<UpdateConnectSettings>,
) -> Result<Json<ConnectSettings>, StatusCode> {
    let controller = &app.args.connect;
    let requester = (actor.owner, actor.id);
    super::accounts::authorize_direct(&app, actor, true).await?;
    let current = controller.settings().await.map_err(unavailable)?;
    check_update(&current, &body)?;
    controller
        .update_mode(
            body.remote_access_enabled,
            body.revision,
            body.origin,
            body.policy,
            requester,
            body.mobile_notifications_enabled,
        )
        .await
        .map_err(unavailable)?
        .map(Json)
        .ok_or(StatusCode::CONFLICT)
}

async fn devices(
    Extension(app): Extension<AppState>,
    Authed(actor): Authed,
) -> Result<Json<Vec<ConnectDeviceView>>, StatusCode> {
    let rows = app.store.connect_devices(actor.id).await.map_err(unavailable)?;
    Ok(Json(
        rows.into_iter()
            .map(|d| ConnectDeviceView {
                id: d.session,
                current: d.session == actor.id,
                name: d.name,
                created_at: Some(d.created_at),
                last_seen: Some(d.last_seen),
                platform: d.platform,
                fingerprint: d.fingerprint,
                push: d.push,
                remote: d.remote,
            })
            .collect(),
    ))
}

async fn patch_device(
    Extension(app): Extension<AppState>,
    Authed(actor): Authed,
    Path(id): Path<Uuid>,
    Json(body): Json<PatchConnectDevice>,
) -> Result<StatusCode, StatusCode> {
    if actor.owner != app.owner {
        return Err(StatusCode::FORBIDDEN);
    }
    if matches!(&body, PatchConnectDevice::Name(name) if unum_proto::connect::connect_device_name(name).is_none())
    {
        return Err(StatusCode::BAD_REQUEST);
    }
    if !app.store.patch_connect_device(actor.id, id, body).await.map_err(unavailable)? {
        return Err(StatusCode::NOT_FOUND);
    }
    Ok(StatusCode::NO_CONTENT)
}

async fn revoke(
    Extension(app): Extension<AppState>,
    Authed(actor): Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, StatusCode> {
    if !app.store.revoke_connect_device(actor.id, id).await.map_err(unavailable)? {
        return Err(StatusCode::NOT_FOUND);
    }
    app.diagnostics.set(id, false);
    app.devices.drop_session(id);
    Ok(StatusCode::NO_CONTENT)
}

async fn issue(
    Extension(app): Extension<AppState>,
    Authed(actor): Authed,
    Json(body): Json<IssueConnectInvite>,
) -> Result<(StatusCode, Json<IssuedConnectInvite>), StatusCode> {
    let guard = app.args.connect.identity().await;
    let identity = guard.as_deref().ok_or(StatusCode::SERVICE_UNAVAILABLE)?;
    issue_with_name(&app.store, actor.id, identity, body, &app.args.server_name).await
}

#[cfg(test)]
async fn issue_for(
    store: &crate::store::Store,
    actor: Uuid,
    identity: &ServerIdentity,
    body: IssueConnectInvite,
) -> Result<(StatusCode, Json<IssuedConnectInvite>), StatusCode> {
    issue_with_name(store, actor, identity, body, "").await
}

async fn issue_with_name(
    store: &crate::store::Store,
    actor: Uuid,
    identity: &ServerIdentity,
    IssueConnectInvite { include_server_name, push, remote }: IssueConnectInvite,
    server_name: &str,
) -> Result<(StatusCode, Json<IssuedConnectInvite>), StatusCode> {
    if identity.push_only() {
        return Err(StatusCode::FORBIDDEN);
    }
    if !push && !remote {
        return Err(StatusCode::BAD_REQUEST);
    }
    if (remote && identity.relay_origin().is_none())
        || (!remote && identity.direct_url.is_none())
        || (push && !identity.registration_allows_push())
    {
        return Err(StatusCode::FORBIDDEN);
    }
    let row = store
        .issue_connect_invite(actor, crate::store::now() + 120, push, remote)
        .await
        .map_err(unavailable)?
        .ok_or(StatusCode::FORBIDDEN)?;
    let invite = ConnectInvite {
        v: 1,
        server_id: identity.server_id,
        server_name: connect_server_name(server_name).filter(|_| include_server_name).map(str::to_owned),
        invite_id: row.id,
        secret: row.secret,
        fingerprint: identity.fingerprint.clone(),
        expires_at: row.expires_at as i64,
        direct_url: identity.direct_url.clone(),
        relay_url: if remote { identity.relay_origin().map(str::to_owned) } else { None },
        remote,
        push,
    };
    let ready = !remote || identity.start_remote(store, row.id, row.expires_at, push).await;
    let Some(link) = invite_link(&invite, crate::store::now() as i64).filter(|_| ready) else {
        let _ = store.cancel_connect_invite(actor, row.id).await;
        if remote {
            identity.cancel_remote(row.id).await;
        }
        return Err(StatusCode::SERVICE_UNAVAILABLE);
    };
    Ok((StatusCode::CREATED, Json(IssuedConnectInvite { id: row.id, expires_at: row.expires_at, link })))
}

async fn status(
    Extension(app): Extension<AppState>,
    Authed(actor): Authed,
    Path(id): Path<Uuid>,
) -> Result<Json<ConnectInviteStatus>, StatusCode> {
    let row =
        app.store.connect_invite(actor.id, id).await.map_err(unavailable)?.ok_or(StatusCode::NOT_FOUND)?;
    Ok(Json(ConnectInviteStatus {
        id: row.id,
        expires_at: row.expires_at,
        push: row.push,
        remote: row.remote,
        name: row.name,
        fingerprint: row.fingerprint,
        approved: row.approved,
    }))
}

async fn cancel(
    Extension(app): Extension<AppState>,
    Authed(actor): Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, StatusCode> {
    let guard = app.args.connect.identity().await;
    cancel_for(&app.store, actor.id, id, guard.as_deref()).await
}

async fn cancel_for(
    store: &crate::store::Store,
    actor: Uuid,
    id: Uuid,
    identity: Option<&ServerIdentity>,
) -> Result<StatusCode, StatusCode> {
    let remote =
        store.take_connect_invite(actor, id).await.map_err(unavailable)?.ok_or(StatusCode::NOT_FOUND)?;
    if remote && !identity.ok_or(StatusCode::SERVICE_UNAVAILABLE)?.cancel_remote(id).await {
        return Err(StatusCode::SERVICE_UNAVAILABLE);
    }
    Ok(StatusCode::NO_CONTENT)
}

async fn approve(
    Extension(app): Extension<AppState>,
    Authed(actor): Authed,
    Path(id): Path<Uuid>,
    Json(body): Json<ApproveConnectInvite>,
) -> Result<StatusCode, StatusCode> {
    let guard = app.args.connect.identity().await;
    guard.as_ref().ok_or(StatusCode::SERVICE_UNAVAILABLE)?;
    approve_for(&app.store, actor.id, id, body).await
}

async fn approve_for(
    store: &crate::store::Store,
    actor: Uuid,
    id: Uuid,
    body: ApproveConnectInvite,
) -> Result<StatusCode, StatusCode> {
    // Compare the exact reviewed fingerprint atomically; never infer it from the current claim.
    if !store.approve_connect_invite(actor, id, &body.fingerprint).await.map_err(unavailable)? {
        return Err(StatusCode::NOT_FOUND);
    }
    Ok(StatusCode::NO_CONTENT)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{store::now, test_app::TestApp};

    #[test]
    fn settings_accept_only_exact_current_consent() {
        let origin = "https://relay.example.invalid".to_owned();
        let mut current = ConnectSettings {
            state: ConnectSettingsState::Disabled,
            push_supported: false,
            mobile_notifications_enabled: false,
            remote_access_enabled: false,
            origin: Some(origin.clone()),
            default_origin: Some(origin.clone()),
            enabled: false,
            revision: 4,
        };
        let mut request = UpdateConnectSettings {
            mobile_notifications_enabled: false,
            remote_access_enabled: true,
            enabled: true,
            origin: origin.clone(),
            revision: 4,
            policy: 1,
        };
        assert_eq!(check_update(&current, &request), Ok(()));
        request.mobile_notifications_enabled = true;
        assert_eq!(check_update(&current, &request), Err(StatusCode::BAD_REQUEST));
        current.push_supported = true;
        assert_eq!(check_update(&current, &request), Ok(()));
        request.enabled = false;
        assert_eq!(check_update(&current, &request), Err(StatusCode::BAD_REQUEST));
        request.enabled = true;
        for suffix in ["/", ".invalid", " ", "?x"] {
            request.origin = format!("{origin}{suffix}");
            assert_eq!(check_update(&current, &request), Err(StatusCode::BAD_REQUEST));
        }
        request.origin = origin;
        request.policy = 2;
        assert_eq!(check_update(&current, &request), Err(StatusCode::BAD_REQUEST));
        request.policy = 1;
        request.revision = 3;
        assert_eq!(check_update(&current, &request), Err(StatusCode::CONFLICT));
        request.revision = 4;
        for state in [ConnectSettingsState::Managed, ConnectSettingsState::Unavailable] {
            current.state = state;
            assert_eq!(check_update(&current, &request), Err(StatusCode::FORBIDDEN));
        }
    }

    #[tokio::test]
    async fn settings_recheck_admin_and_session_and_exclude_remote_mux() -> anyhow::Result<()> {
        use axum::{
            body::Body,
            extract::Request,
            handler::Handler,
            routing::{get_service, put_service},
        };
        let test = TestApp::new().await?;
        let store = &test.app.store;
        let actor = store.create_session("desktop", None).await?.0;
        let req = |method: &str, path: &str| {
            let mut req = Request::builder()
                .method(method)
                .uri(path)
                .header("content-type", "application/json")
                .body(Body::from(
                    r#"{"enabled":true,"remote_access_enabled":true,"mobile_notifications_enabled":false,"origin":"https://relay.example.invalid","revision":0,"policy":1}"#,
                ))
                .unwrap();
            req.extensions_mut().insert(test.app.clone());
            req.extensions_mut().insert(actor.clone());
            req
        };
        let caps = || get_service(routes()).call(req("GET", "/connect/capabilities"), ());
        assert_eq!(
            get_service(crate::api::connect_read_routes())
                .call(req("GET", "/api/connect/capabilities"), ())
                .await
                .status(),
            StatusCode::NOT_FOUND
        );
        let read = || get_service(routes()).call(req("GET", "/connect/settings"), ());
        let write = || put_service(routes()).call(req("PUT", "/connect/settings"), ());
        let response = read().await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers()[CACHE_CONTROL], "no-store");
        assert_eq!(write().await.status(), StatusCode::FORBIDDEN);
        let remote = get_service(crate::api::connect_read_routes())
            .call(req("GET", "/api/connect/settings"), ())
            .await;
        assert_eq!(remote.status(), StatusCode::NOT_FOUND);
        let remote = put_service(crate::api::connect_read_routes())
            .call(req("PUT", "/api/connect/settings"), ())
            .await;
        assert_eq!(remote.status(), StatusCode::NOT_FOUND);
        let mut legacy = req("PUT", "/connect/settings");
        *legacy.body_mut() = Body::from(
            r#"{"enabled":true,"origin":"https://relay.example.invalid","revision":0,"policy":1}"#,
        );
        assert_eq!(put_service(routes()).call(legacy, ()).await.status(), StatusCode::UNPROCESSABLE_ENTITY);
        let mut extra = req("PUT", "/connect/settings");
        *extra.body_mut() = Body::from(
            r#"{"enabled":true,"remote_access_enabled":true,"mobile_notifications_enabled":false,"origin":"https://relay.example.invalid","revision":0,"policy":1,"role":"admin"}"#,
        );
        let rejected = put_service(routes()).call(extra, ()).await;
        assert_eq!(rejected.status(), StatusCode::UNPROCESSABLE_ENTITY);
        assert_eq!(rejected.headers()[CACHE_CONTROL], "no-store");
        for (role, status) in [("user", "active"), ("admin", "disabled")] {
            sqlx::query("UPDATE accounts SET role=$1,status=$2")
                .bind(role)
                .bind(status)
                .execute(&store.db.pool)
                .await?;
            let response = caps().await;
            if role == "user" {
                assert_eq!(response.status(), 200);
                assert_eq!(response.headers()[CACHE_CONTROL], "no-store");
                let json: serde_json::Value =
                    serde_json::from_slice(&axum::body::to_bytes(response.into_body(), 512).await?)?;
                assert_eq!(
                    json,
                    serde_json::json!({"remote_access_enabled":false,"mobile_notifications_enabled":false})
                );
            } else {
                assert_eq!(response.status(), 403);
            }
            assert_eq!(read().await.status(), StatusCode::FORBIDDEN);
            assert_eq!(write().await.status(), StatusCode::FORBIDDEN);
        }
        sqlx::query("UPDATE accounts SET status='active'").execute(&store.db.pool).await?;
        assert!(store.register_connect_device(actor.id, &"A".repeat(43), true, true).await?);
        assert_eq!(read().await.status(), StatusCode::FORBIDDEN);
        assert_eq!(write().await.status(), StatusCode::FORBIDDEN);
        assert_eq!(caps().await.status(), 403);
        assert!(store.revoke_connect_device(actor.id, actor.id).await?);
        assert_eq!(caps().await.status(), 401);
        assert_eq!(read().await.status(), StatusCode::UNAUTHORIZED);
        assert_eq!(write().await.status(), StatusCode::UNAUTHORIZED);
        assert_eq!(store.connect_settings().await?.revision, 0);
        Ok(())
    }

    struct Mock {
        events: tokio::sync::mpsc::UnboundedReceiver<String>,
        gate: std::sync::Arc<tokio::sync::Notify>,
        token: String,
    }

    async fn mock(identity: &mut ServerIdentity, block: bool) -> anyhow::Result<Mock> {
        use axum::{
            extract::ws::WebSocketUpgrade,
            http::{HeaderMap, Method, Uri},
        };
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let token = format!("{:032x}{:032x}", rand::random::<u128>(), rand::random::<u128>());
        identity.mock_relay(listener.local_addr()?, &token)?;
        let auth = format!("Bearer {token}");
        let (tx, events) = tokio::sync::mpsc::unbounded_channel();
        let gate = std::sync::Arc::new(tokio::sync::Notify::new());
        let wait = gate.clone();
        let router = Router::new()
            .route(
                "/v1/servers/{server}/pairings/{id}",
                post(|| async { StatusCode::CREATED }).delete(|| async { StatusCode::NO_CONTENT }),
            )
            .route(
                "/v1/pair/{server}/{id}/server",
                get(move |ws: WebSocketUpgrade| async move {
                    if block {
                        wait.notified().await;
                        return StatusCode::CONFLICT.into_response();
                    }
                    ws.on_upgrade(|mut socket| async move {
                        let _ = socket.recv().await;
                    })
                }),
            )
            .layer(axum::middleware::from_fn(
                move |method: Method,
                      uri: Uri,
                      headers: HeaderMap,
                      req: axum::extract::Request,
                      next: axum::middleware::Next| {
                    let tx = tx.clone();
                    let auth = auth.clone();
                    async move {
                        if !headers.get("authorization").is_some_and(|v| v == auth.as_str())
                            || uri.query().is_some()
                        {
                            return StatusCode::UNAUTHORIZED.into_response();
                        }
                        let _ = tx.send(format!("{method} {uri}"));
                        next.run(req).await
                    }
                },
            ));
        tokio::spawn(async move {
            let _ = axum::serve(listener, router).await;
        });
        Ok(Mock { events, gate, token })
    }

    #[tokio::test]
    async fn remote_registration_upgrade_and_authorized_cancellation() -> anyhow::Result<()> {
        use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
        let test = TestApp::new().await?;
        let store = &test.app.store;
        let actor = store.create_session("desktop", None).await?.0.id;
        let mut identity = crate::connect::test_identity()?.with_test_push_key()?;
        let mut mock = mock(&mut identity, false).await?;
        let (_, Json(issued)) = issue_for(
            store,
            actor,
            &identity,
            IssueConnectInvite { include_server_name: false, push: false, remote: true },
        )
        .await
        .unwrap();
        let qr = URL_SAFE_NO_PAD.decode(issued.link.split_once('#').unwrap().1)?;
        assert!(!String::from_utf8(qr)?.contains(&mock.token));
        assert!(!format!("{identity:?}").contains(&mock.token));
        let server = identity.server_id;
        let id = issued.id;
        let path = format!("/v1/servers/{server}/pairings/{id}");
        assert!(mock.events.try_recv()? == format!("POST {path}"));
        assert!(mock.events.try_recv()? == format!("GET /v1/pair/{server}/{id}/server"));
        assert_eq!(cancel_for(store, Uuid::new_v4(), id, Some(&identity)).await, Err(StatusCode::NOT_FOUND));
        assert!(mock.events.try_recv().is_err());
        assert_eq!(cancel_for(store, actor, id, Some(&identity)).await, Ok(StatusCode::NO_CONTENT));
        assert!(mock.events.try_recv()? == format!("DELETE {path}"));
        assert!(store.connect_invite(actor, id).await?.is_none());
        Ok(())
    }

    #[tokio::test]
    async fn no_qr_before_upgrade_and_failed_upgrade_rolls_back() -> anyhow::Result<()> {
        let test = TestApp::new().await?;
        let store = &test.app.store;
        let actor = store.create_session("desktop", None).await?.0.id;
        let mut identity = crate::connect::test_identity()?.with_test_push_key()?;
        let mut mock = mock(&mut identity, true).await?;
        let mut issue = Box::pin(issue_for(
            store,
            actor,
            &identity,
            IssueConnectInvite { include_server_name: false, push: true, remote: true },
        ));
        let path = tokio::select! {
            _=&mut issue=>panic!("response before upgrade"),
            path=async {let post=mock.events.recv().await.unwrap();mock.events.recv().await.unwrap();post}=>path,
        };
        let id = Uuid::parse_str(path.rsplit('/').next().unwrap())?;
        mock.gate.notify_one();
        assert!(matches!(issue.await, Err(StatusCode::SERVICE_UNAVAILABLE)));
        assert!(mock.events.try_recv()? == path.replacen("POST", "DELETE", 1));
        assert!(store.connect_invite(actor, id).await?.is_none());
        Ok(())
    }

    #[tokio::test]
    async fn issuance_requires_opt_in_and_valid_grants() -> anyhow::Result<()> {
        use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
        let test = TestApp::new().await?;
        let store = &test.app.store;
        let (actor, _) = store.create_session("desktop", None).await?;
        let direct = || IssueConnectInvite { include_server_name: false, push: true, remote: false };
        assert!(matches!(
            issue(Extension(test.app.clone()), Authed(actor.clone()), Json(direct())).await,
            Err(StatusCode::SERVICE_UNAVAILABLE)
        ));
        for input in [r#"{}"#, r#"{"push":true,"remote":false,"expires_at":1}"#] {
            assert!(serde_json::from_str::<IssueConnectInvite>(input).is_err());
        }
        let mut identity = crate::connect::test_identity()?.with_test_push_key()?;
        assert!(matches!(
            issue_for(
                store,
                actor.id,
                &identity,
                IssueConnectInvite { include_server_name: false, push: false, remote: false }
            )
            .await,
            Err(StatusCode::BAD_REQUEST)
        ));
        assert!(matches!(
            issue_for(store, Uuid::new_v4(), &identity, direct()).await,
            Err(StatusCode::FORBIDDEN)
        ));
        let remote = || IssueConnectInvite { include_server_name: false, push: false, remote: true };
        assert!(matches!(issue_for(store, actor.id, &identity, remote()).await, Err(StatusCode::FORBIDDEN)));
        let _mock = mock(&mut identity, false).await?;
        for (enabled, name, expected) in [
            (false, "Example", None),
            (true, "   ", None),
            (true, "bad\n", None),
            (true, " Example ", Some("Example")),
        ] {
            let body = IssueConnectInvite { include_server_name: enabled, ..direct() };
            let (_, Json(created)) = issue_with_name(store, actor.id, &identity, body, name).await.unwrap();
            let payload = created.link.strip_prefix("unum://connect/v1#").unwrap();
            let qr: ConnectInvite = serde_json::from_slice(&URL_SAFE_NO_PAD.decode(payload)?)?;
            assert_eq!(qr.server_name.as_deref(), expected);
            assert!(store.cancel_connect_invite(actor.id, created.id).await?);
        }
        for grant in [direct(), remote()] {
            let before = now();
            let flags = (grant.push, grant.remote);
            let (code, Json(created)) = issue_for(store, actor.id, &identity, grant).await.unwrap();
            assert_eq!(code, StatusCode::CREATED);
            assert!((before + 120..=now() + 120).contains(&created.expires_at));
            let payload = created.link.strip_prefix("unum://connect/v1#").unwrap();
            let qr: ConnectInvite = serde_json::from_slice(&URL_SAFE_NO_PAD.decode(payload)?)?;
            assert_eq!(qr.server_id, identity.server_id);
            assert_eq!(qr.fingerprint, identity.fingerprint);
            assert_eq!(qr.invite_id, created.id);
            assert_eq!(qr.expires_at, created.expires_at as i64);
            assert_eq!((qr.push, qr.remote), flags);
            assert_eq!(qr.relay_url.is_some(), qr.remote);
            let pending =
                status(Extension(test.app.clone()), Authed(actor.clone()), Path(created.id)).await.unwrap().0;
            let wire = serde_json::to_string(&pending)?;
            assert!(!wire.contains(&qr.secret) && !wire.contains(&created.link));
            assert!(store.claim_connect_invite(created.id, &qr.secret, "phone", &"A".repeat(43)).await?);
        }
        Ok(())
    }

    #[tokio::test]
    async fn patch_only_from_live_direct_login() -> anyhow::Result<()> {
        let test = TestApp::new().await?;
        let app = Extension(test.app.clone());
        let store = &test.app.store;
        let (actor, _) = store.create_session("desktop", None).await?;
        let (phone, token) = store.create_session("iOS", None).await?;
        assert!(store.register_connect_device(phone.id, &"A".repeat(43), true, true).await?);
        let rename = |actor, id, name: &str| {
            patch_device(app.clone(), Authed(actor), Path(id), Json(PatchConnectDevice::Name(name.into())))
        };
        assert_eq!(rename(phone.clone(), phone.id, "self").await, Err(StatusCode::NOT_FOUND));
        assert_eq!(rename(actor.clone(), actor.id, "desktop").await, Err(StatusCode::NOT_FOUND));
        assert_eq!(rename(actor.clone(), phone.id, "bad\n").await, Err(StatusCode::BAD_REQUEST));
        assert_eq!(rename(actor.clone(), phone.id, " Android ").await, Ok(StatusCode::NO_CONTENT));
        let Json(list) = devices(app.clone(), Authed(actor.clone())).await.unwrap();
        assert_eq!(list[0].platform.as_deref(), Some("ios"));
        assert_eq!(list[0].name, "Android");
        assert_eq!(list[0].created_at, Some(phone.created_at));
        assert_eq!(list[0].last_seen, Some(phone.last_seen));
        assert_eq!(store.authenticate(&token).await?.unwrap().name, "Android");
        assert!(store.delete_session(actor.id).await?);
        assert_eq!(rename(actor, phone.id, "stale").await, Err(StatusCode::NOT_FOUND));
        Ok(())
    }

    #[tokio::test]
    async fn revoke_only_connect_sessions() -> anyhow::Result<()> {
        let test = TestApp::new().await?;
        let app = Extension(test.app.clone());
        let store = &test.app.store;
        let (actor, _) = store.create_session("desktop", None).await?;
        let (phone, token) = store.create_session("phone", None).await?;
        assert!(store.register_connect_device(phone.id, &"A".repeat(43), true, false).await?);
        test.app.diagnostics.set(phone.id, true);
        let Json(list) = devices(app.clone(), Authed(actor.clone())).await.unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].id, phone.id);
        assert!(!list[0].current && list[0].push && !list[0].remote);
        assert_eq!(
            revoke(app.clone(), Authed(actor.clone()), Path(actor.id)).await,
            Err(StatusCode::NOT_FOUND)
        );
        assert_eq!(
            revoke(app.clone(), Authed(actor.clone()), Path(phone.id)).await,
            Ok(StatusCode::NO_CONTENT)
        );
        assert!(test.app.diagnostics.watch(phone.id).is_none());
        assert!(store.authenticate(&token).await?.is_none());
        assert!(devices(app, Authed(actor)).await.unwrap().0.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn only_issuer_can_review_approve_and_cancel() -> anyhow::Result<()> {
        let test = TestApp::new().await?;
        let app = Extension(test.app.clone());
        let store = &test.app.store;
        let (actor, _) = store.create_session("desktop", None).await?;
        let (other, _) = store.create_session("other", None).await?;
        let invite = store.issue_connect_invite(actor.id, now() + 300, false, true).await?.unwrap();
        let id = invite.id;
        let pending = status(app.clone(), Authed(actor.clone()), Path(id)).await.unwrap().0;
        assert!(pending.fingerprint.is_none() && !pending.approved);
        assert!(!serde_json::to_string(&pending)?.contains(&invite.secret));
        let fp = "A".repeat(43);
        assert!(store.claim_connect_invite(id, &invite.secret, "phone", &fp).await?);
        assert_eq!(
            approve(
                app.clone(),
                Authed(actor.clone()),
                Path(id),
                Json(ApproveConnectInvite { fingerprint: fp.clone() })
            )
            .await,
            Err(StatusCode::SERVICE_UNAVAILABLE)
        );
        let review = |session: crate::store::Session, fingerprint: &str| {
            approve_for(store, session.id, id, ApproveConnectInvite { fingerprint: fingerprint.into() })
        };
        assert!(matches!(
            status(app.clone(), Authed(other.clone()), Path(id)).await,
            Err(StatusCode::NOT_FOUND)
        ));
        assert_eq!(review(other.clone(), &fp).await, Err(StatusCode::NOT_FOUND));
        assert_eq!(cancel(app.clone(), Authed(other), Path(id)).await, Err(StatusCode::NOT_FOUND));
        assert_eq!(review(actor.clone(), &"E".repeat(43)).await, Err(StatusCode::NOT_FOUND));
        assert_eq!(review(actor.clone(), &fp).await, Ok(StatusCode::NO_CONTENT));
        assert_eq!(review(actor.clone(), &fp).await, Err(StatusCode::NOT_FOUND));
        let approved = status(app.clone(), Authed(actor.clone()), Path(id)).await.unwrap().0;
        assert!(approved.approved && approved.remote && !approved.push);
        assert_eq!(approved.fingerprint.as_deref(), Some(fp.as_str()));
        let mut identity = crate::connect::test_identity()?.with_test_push_key()?;
        let _mock = mock(&mut identity, false).await?;
        assert_eq!(cancel_for(store, actor.id, id, Some(&identity)).await, Ok(StatusCode::NO_CONTENT));
        assert!(matches!(status(app, Authed(actor), Path(id)).await, Err(StatusCode::NOT_FOUND)));
        Ok(())
    }

    #[tokio::test]
    async fn strict_approval_and_uncached_redacted_responses() {
        use axum::{body::to_bytes, extract::Request, handler::Handler};
        let test = TestApp::new().await.unwrap();
        let mut req = Request::new(axum::body::Body::empty());
        req.extensions_mut().insert(test.app.clone());
        let response = devices.call(req, ()).await;
        assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
        for input in [r#"{}"#, r#"{"fingerprint":"reviewed","remote":true}"#] {
            assert!(serde_json::from_str::<ApproveConnectInvite>(input).is_err());
        }
        let rejected = (StatusCode::BAD_REQUEST, "untrusted input").into_response();
        let response = management_response(rejected).await;
        assert_eq!(response.headers()[CACHE_CONTROL], "no-store");
        let body = to_bytes(response.into_body(), 1024).await.unwrap();
        assert!(!std::str::from_utf8(&body).unwrap().contains("untrusted input"));
        let success = management_response(StatusCode::NO_CONTENT.into_response()).await;
        assert_eq!(success.headers()[CACHE_CONTROL], "no-store");
    }
}

#[cfg(test)]
async fn automatic_relay_only(
    store: &crate::store::Store,
    local: bool,
) -> anyhow::Result<std::sync::Arc<ServerIdentity>> {
    use std::io::Write;
    let dir = tempfile::tempdir()?;
    let key = if local {
        None
    } else {
        let mut file = tempfile::NamedTempFile::new_in(dir.path())?;
        file.write_all(&[19; 32])?;
        Some(file)
    };
    let vault = dir.path().join("unused");
    let boot = |consent: Option<&'static str>, relay: Option<&'static str>, direct: Option<&'static str>| {
        let path = key.as_ref().map(|file| file.path().as_os_str().to_owned());
        crate::connect::startup_with_storage(
            &store.db.pool,
            move |name| match name {
                "CORE_CONNECT_ENABLED" | "CORE_CONNECT_AUTO_IDENTITY" => Some("true".into()),
                "CORE_CONNECT_IDENTITY_KEY_FILE" => path.clone(),
                "CORE_CONNECT_LOCAL_KEYS" if local => Some("true".into()),
                "CORE_CONNECT_REGISTER" => consent.map(Into::into),
                "CORE_CONNECT_RELAY_URL" => relay.map(Into::into),
                "CORE_CONNECT_DIRECT_URL" => direct.map(Into::into),
                _ => None,
            },
            &vault,
            local.then_some(dir.path()),
        )
    };
    let origin = Some("https://relay.invalid/");
    let yes = Some("true");
    for (consent, relay, direct) in [
        (None, None, None),
        (None, origin, None),
        (Some("false"), origin, None),
        (yes, None, None),
        (yes, Some("http://relay.invalid"), None),
        (yes, Some("https://relay.invalid/path"), None),
        (yes, origin, Some("")),
        (yes, origin, Some("http://direct.invalid")),
    ] {
        assert!(boot(consent, relay, direct).await.is_none());
    }
    sqlx::query("SELECT 1 FROM connect_identity WHERE state='fresh'").fetch_one(&store.db.pool).await?;
    let identity = boot(yes, origin, None).await.ok_or_else(|| anyhow::anyhow!("automatic startup"))?;
    assert!(identity.direct_url.is_none() && identity.relay_origin().is_none());
    Ok(identity)
}

#[cfg(test)]
#[tokio::test]
async fn relay_only_requires_consent_origin_and_confirmation() -> anyhow::Result<()> {
    let store = crate::store::Store::new(crate::db::Db::connect("sqlite::memory:").await?);
    let actor = store.create_session("desktop", None).await?.0.id;
    let identity = automatic_relay_only(&store, false).await?;
    for (push, remote) in [(false, true), (true, true), (true, false)] {
        let result = issue_for(
            &store,
            actor,
            &identity,
            IssueConnectInvite { include_server_name: false, push, remote },
        )
        .await;
        assert!(matches!(result, Err(StatusCode::FORBIDDEN)));
    }
    assert!(!identity.start_remote(&store, Uuid::new_v4(), crate::store::now() + 300, false).await);
    assert!(sqlx::query("SELECT 1 FROM connect_invites").fetch_optional(&store.db.pool).await?.is_none());
    Ok(())
}

#[cfg(test)]
#[tokio::test]
#[ignore = "requires sibling unum-connect with local Miniflare and isolated temporary D1"]
async fn miniflare_remote_qr_contract() -> anyhow::Result<()> {
    remote_qr_contract(None).await
}

#[cfg(test)]
#[tokio::test]
#[ignore = "requires sibling unum-connect with local Miniflare and isolated temporary D1"]
async fn miniflare_automatic_relay_only_qr_contract() -> anyhow::Result<()> {
    remote_qr_contract(Some(false)).await
}

#[cfg(test)]
#[tokio::test]
#[ignore = "requires sibling unum-connect with local Miniflare and isolated temporary D1"]
async fn miniflare_local_keys_relay_only_qr_contract() -> anyhow::Result<()> {
    remote_qr_contract(Some(true)).await
}

#[cfg(test)]
async fn remote_qr_contract(automatic_local_keys: Option<bool>) -> anyhow::Result<()> {
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    use std::process::Stdio;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    let mut child = tokio::process::Command::new("node")
        .current_dir(concat!(env!("CARGO_MANIFEST_DIR"), "/../../../unum-connect"))
        .arg("tests/rust-contract.mjs")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .kill_on_drop(true)
        .spawn()?;
    tokio::time::timeout(std::time::Duration::from_secs(35), async {
        let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
        let port = lines.next_line().await?.ok_or_else(|| anyhow::anyhow!("Miniflare not ready"))?.parse()?;
        let store = crate::store::Store::new(crate::db::Db::connect("sqlite::memory:").await?);
        let actor = store.create_session("desktop", None).await?.0.id;
        let (identity, leaf) = if let Some(local) = automatic_local_keys {
            let id = automatic_relay_only(&store, local).await?;
            assert!(!id.registration_allows_push());
            let leaf = id.confirm_loopback(&store.db.pool, port).await?;
            assert_eq!(id.relay_origin(), Some("https://relay.invalid"));
            assert!(!id.registration_allows_push());
            ((*id).clone(), leaf)
        } else {
            ServerIdentity::miniflare(port).await?
        };
        let (status, Json(issued)) = issue_for(
            &store,
            actor,
            &identity,
            IssueConnectInvite { include_server_name: false, push: false, remote: true },
        )
        .await
        .map_err(|code| anyhow::anyhow!("remote issue: {code}"))?;
        assert_eq!(status, StatusCode::CREATED);
        let payload = URL_SAFE_NO_PAD.decode(issued.link.strip_prefix("unum://connect/v1#").unwrap())?;
        let qr: ConnectInvite = serde_json::from_slice(&payload)?;
        assert!(qr.server_id == identity.server_id && qr.invite_id == issued.id);
        crate::connect::transport::tests::miniflare_device(port, store, actor, qr, leaf).await?;
        child.stdin.take().unwrap().write_all(b"verify").await?;
        anyhow::ensure!(child.wait().await?.success(), "D1 verification failed");
        Ok(())
    })
    .await?
}

#[cfg(test)]
#[tokio::test]
#[ignore = "requires sibling unum-connect with local Miniflare and isolated temporary D1"]
async fn miniflare_remote_push_qr_contract() -> anyhow::Result<()> {
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    use std::process::Stdio;
    use tokio::io::{AsyncBufReadExt, BufReader};

    let mut child = tokio::process::Command::new("node")
        .current_dir(concat!(env!("CARGO_MANIFEST_DIR"), "/../../../unum-connect"))
        .args(["tests/rust-contract.mjs", "remote-push"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .kill_on_drop(true)
        .spawn()?;
    tokio::time::timeout(std::time::Duration::from_secs(35), async {
        let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
        let port = lines.next_line().await?.ok_or_else(|| anyhow::anyhow!("Miniflare not ready"))?.parse()?;
        let (identity, leaf) = ServerIdentity::miniflare(port).await?;
        let identity = identity.with_test_push_key()?;
        let store = crate::store::Store::new(crate::db::Db::connect("sqlite::memory:").await?);
        let actor = store.create_session("desktop", None).await?.0.id;
        let (status, Json(issued)) = issue_for(
            &store,
            actor,
            &identity,
            IssueConnectInvite { include_server_name: false, push: true, remote: true },
        )
        .await
        .map_err(|code| anyhow::anyhow!("remote+push issue: {code}"))?;
        assert_eq!(status, StatusCode::CREATED);
        let payload = URL_SAFE_NO_PAD.decode(issued.link.strip_prefix("unum://connect/v1#").unwrap())?;
        let qr: ConnectInvite = serde_json::from_slice(&payload)?;
        assert!(qr.server_id == identity.server_id && qr.invite_id == issued.id);
        crate::connect::transport::tests::miniflare_remote_push_device(
            port,
            store,
            actor,
            qr,
            leaf,
            identity,
            (child.stdin.take().unwrap(), lines),
        )
        .await?;
        anyhow::ensure!(child.wait().await?.success(), "D1 verification failed");
        Ok(())
    })
    .await?
}
