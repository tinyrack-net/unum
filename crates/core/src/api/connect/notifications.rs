//! Both transports supply their own authenticated principal. No caller-selected
//! ID is accepted except the compare-and-swap value of a previous registration.
use super::{AppState, Authed, management_response};
use crate::{
    connect::push::broker::{self, Failure},
    store::Session,
};
use axum::{
    Extension, Json,
    body::to_bytes,
    extract::Request,
    http::{Method, StatusCode, header},
    response::{IntoResponse, Response},
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use rand::rngs::OsRng;
use rsa::{Oaep, RsaPublicKey, pkcs1::DecodeRsaPublicKey, traits::PublicKeyParts};
use sha2::Sha256;
use unum_proto::connect::http::{
    NotificationProvider, NotificationPut, NotificationRegistration, NotificationRequest, NotificationStatus,
    NotificationUnavailable,
};
use uuid::Uuid;
use zeroize::{Zeroize, Zeroizing};

fn reject(class: &'static str, code: StatusCode) -> StatusCode {
    tracing::debug!(class, status = code.as_u16(), "Connect notification request rejected");
    code
}

pub(super) async fn direct(
    Extension(app): Extension<AppState>,
    Authed(actor): Authed,
    req: Request,
) -> Result<Response, StatusCode> {
    let (parts, body) = req.into_parts();
    if parts.uri.query().is_some() {
        return Err(reject("query", StatusCode::BAD_REQUEST));
    }
    if parts.headers.get_all(header::AUTHORIZATION).iter().count() != 1 {
        return Err(reject("authorization_count", StatusCode::BAD_REQUEST));
    }
    // Only the authenticated session binds the request. Ignore incidental proxy headers.
    if ["x-session-id", "x-account-id", "x-owner-id", "x-device-id", "x-unum-owner-id"]
        .iter()
        .any(|h| parts.headers.contains_key(*h))
    {
        return Err(reject("identity_header", StatusCode::BAD_REQUEST));
    }
    let bytes = to_bytes(body, 8192).await.map_err(|_| reject("body_read", StatusCode::PAYLOAD_TOO_LARGE))?;
    let request = match parts.method {
        Method::GET if bytes.is_empty() => NotificationRequest::Get {},
        Method::DELETE if bytes.is_empty() => NotificationRequest::Delete {},
        Method::PUT => {
            let mut types = parts.headers.get_all(header::CONTENT_TYPE).iter();
            if !types.next().and_then(|v| v.to_str().ok()).is_some_and(|v| {
                v.split(';').next().unwrap_or_default().trim().eq_ignore_ascii_case("application/json")
            }) || types.next().is_some()
            {
                return Err(reject("content_type", StatusCode::UNSUPPORTED_MEDIA_TYPE));
            }
            if bytes.iter().find(|b| !b.is_ascii_whitespace()) != Some(&b'{') {
                return Err(reject("body_shape", StatusCode::BAD_REQUEST));
            }
            let body: NotificationPut =
                serde_json::from_slice(&bytes).map_err(|_| reject("body_schema", StatusCode::BAD_REQUEST))?;
            NotificationRequest::Put { body }
        }
        _ => return Err(reject("method_or_body", StatusCode::BAD_REQUEST)),
    };
    Ok(dispatch(app, &actor, None, request).await)
}

fn status(error: Failure) -> StatusCode {
    match error {
        Failure::Disabled => StatusCode::NOT_FOUND,
        Failure::Denied => StatusCode::FORBIDDEN,
        Failure::Busy => StatusCode::CONFLICT,
        Failure::Invalid => StatusCode::BAD_REQUEST,
        Failure::Local => StatusCode::SERVICE_UNAVAILABLE,
        Failure::Central => StatusCode::BAD_GATEWAY,
    }
}

pub(crate) async fn dispatch(
    app: AppState,
    actor: &Session,
    fingerprint: Option<String>,
    request: NotificationRequest,
) -> Response {
    if app.owner != actor.owner || !app.is_active() {
        return management_response(StatusCode::UNAUTHORIZED.into_response()).await;
    }
    let session = actor.id;
    let work = execute(app, session, fingerprint, request);
    // A cancelled HTTP request or dropped mux channel must not interrupt a
    // reserved registration. Only this response owns the wrapped handoff.
    let result = tokio::spawn(work).await.unwrap_or(Err(StatusCode::SERVICE_UNAVAILABLE));
    if let Err(code) = &result {
        tracing::debug!(status = code.as_u16(), "Connect notification operation failed");
    }
    management_response(result.into_response()).await
}

async fn allowed(app: &AppState, session: Uuid, fingerprint: Option<&str>) -> Result<bool, StatusCode> {
    // NULL fingerprint means an ordinary login, not a fallback for a missing
    // mTLS device. No direct session is ever inserted into connect_devices.
    let blocked = sqlx::query_scalar::<_, i64>(
        "SELECT COALESCE(d.push_blocked,0) FROM sessions s
        JOIN accounts a ON a.id=s.owner_id AND a.status='active'
        LEFT JOIN connect_devices d ON d.session_id=s.id AND d.owner_id=s.owner_id
        WHERE s.owner_id=$1 AND s.id=$2 AND ((CAST($3 AS TEXT) IS NULL AND d.session_id IS NULL) OR d.fingerprint=$3)",
    )
    .bind(app.owner.to_string())
    .bind(session.to_string())
    .bind(fingerprint)
    .fetch_optional(&app.store.db.pool)
    .await
    .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?
    .ok_or(StatusCode::UNAUTHORIZED)?;
    Ok(blocked == 0)
}

async fn execute(
    app: AppState,
    session: Uuid,
    fingerprint: Option<String>,
    request: NotificationRequest,
) -> Result<Response, StatusCode> {
    let available = allowed(&app, session, fingerprint.as_deref()).await?;
    let store = &app.store;
    if matches!(request, NotificationRequest::Delete {}) {
        broker::disable(store, session).await.map_err(status)?;
        return Ok(StatusCode::NO_CONTENT.into_response());
    }
    let controller = &app.args.connect;
    // Keep the current generation leased until the transaction and handoff
    // finish. A mux job must never wait behind the writer draining its session.
    let generation = if fingerprint.is_some() {
        controller.try_identity().ok_or(StatusCode::SERVICE_UNAVAILABLE)?
    } else {
        controller.identity().await
    };
    let Some(identity) = generation.as_ref().filter(|i| i.post_pair_push_enabled()) else {
        if !matches!(request, NotificationRequest::Get {}) {
            return Err(StatusCode::NOT_FOUND);
        }
        let reason =
            controller.notification_reason(store, generation.as_deref()).await.map_err(super::unavailable)?;
        return Ok(Json(NotificationUnavailable { available: false, reason }).into_response());
    };
    let server_id = identity.server_id;
    let NotificationRequest::Put { body } = request else {
        let current = broker::status(store, session).await.map_err(status)?;
        let pending = broker::pending(store, session).await.map_err(status)?;
        return Ok(Json(NotificationStatus {
            available,
            pending,
            server_id,
            account_id: app.owner,
            session_id: session,
            device_id: current.map(|r| r.0),
            expires_at: current.map(|r| r.1),
        })
        .into_response());
    };
    if !available {
        return Err(StatusCode::FORBIDDEN);
    }
    let public = public_key(&body.public_key).ok_or(StatusCode::BAD_REQUEST)?;
    let provider = match body.provider {
        NotificationProvider::Fcm => "fcm",
        NotificationProvider::Apns => "apns",
    };
    let mut registered = broker::register(identity, store, session, provider, &body.token, body.previous)
        .await
        .map_err(status)?;
    let key = Zeroizing::new(registered.key);
    registered.key.zeroize();
    let device_id = registered.device;
    let expires_at = registered.expires_at;
    let ids = [server_id, app.owner, session, device_id];
    let wrapped_key = tokio::task::spawn_blocking(move || wrap(&public, ids, &key))
        .await
        .ok()
        .flatten()
        .ok_or(StatusCode::SERVICE_UNAVAILABLE)?;
    if !app.is_active()
        || !allowed(&app, session, fingerprint.as_deref()).await?
        || broker::status(store, session).await.map_err(status)? != Some((device_id, expires_at))
    {
        return Err(StatusCode::FORBIDDEN);
    }
    Ok((StatusCode::CREATED, Json(NotificationRegistration { device_id, expires_at, wrapped_key }))
        .into_response())
}

fn public_key(encoded: &str) -> Option<RsaPublicKey> {
    // Exactly one canonical PKCS#1 RSAPublicKey: a positive 2048-bit
    // modulus (including DER sign padding) and e=65537. Bound before parsing.
    if encoded.len() != 360 {
        return None;
    }
    let der = URL_SAFE_NO_PAD.decode(encoded).ok()?;
    if !der.starts_with(&[0x30, 0x82, 1, 10, 2, 0x82, 1, 1, 0]) || !der.ends_with(&[2, 3, 1, 0, 1]) {
        return None;
    }
    let public = RsaPublicKey::from_pkcs1_der(&der).ok()?;
    (public.n().bits() == 2048 && public.e() == &rsa::BigUint::from(65537u32)).then_some(public)
}

fn wrap(public: &RsaPublicKey, ids: [Uuid; 4], key: &[u8; 32]) -> Option<String> {
    let mut bytes = Zeroizing::new([0u8; 96]);
    for (slot, id) in bytes[..64].as_chunks_mut::<16>().0.iter_mut().zip(ids) {
        slot.copy_from_slice(id.as_bytes());
    }
    bytes[64..].copy_from_slice(key);
    let ciphertext = public.encrypt(&mut OsRng, Oaep::new::<Sha256>(), bytes.as_ref()).ok()?;
    Some(URL_SAFE_NO_PAD.encode(ciphertext))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{body::Body, handler::Handler, routing::any_service};
    use rsa::{RsaPrivateKey, pkcs1::EncodeRsaPublicKey};

    #[test]
    fn notifications_wrap_exact_context_and_reject_non_profile_keys() -> anyhow::Result<()> {
        let private = RsaPrivateKey::new(&mut OsRng, 2048)?;
        let der = private.to_public_key().to_pkcs1_der()?;
        let encoded = URL_SAFE_NO_PAD.encode(der.as_bytes());
        let public = public_key(&encoded).unwrap();
        let ids = std::array::from_fn(|_| Uuid::new_v4());
        let wrapped = wrap(&public, ids, &[7; 32]).unwrap();
        assert_eq!(wrapped.len(), 342);
        let decrypted = private
            .decrypt(Oaep::new_with_mgf_hash::<Sha256, Sha256>(), &URL_SAFE_NO_PAD.decode(wrapped)?)?;
        let mut expected = ids.into_iter().flat_map(|id| *id.as_bytes()).collect::<Vec<_>>();
        expected.extend_from_slice(&[7; 32]);
        assert!(decrypted == expected);
        assert!(public_key(&(encoded.clone() + "=")).is_none());
        assert!(public_key(&encoded[..359]).is_none());
        for (byte, value) in [(0, 0x31), (8, 1), (9, 1), (269, 3)] {
            let mut bad = der.as_bytes().to_vec();
            bad[byte] = value;
            assert!(public_key(&URL_SAFE_NO_PAD.encode(bad)).is_none());
        }
        Ok(())
    }

    #[tokio::test]
    async fn notifications_direct_auth_scope_and_no_connect_device() -> anyhow::Result<()> {
        let test = crate::test_app::TestApp::new().await?;
        let store = &test.app.store;
        sqlx::query("UPDATE accounts SET status='active'").execute(&store.db.pool).await?;
        let (actor, token) = store.create_session("mobile", None).await?;
        let api = crate::api::router(test.root.clone());
        let send = |method: &str, extra: Option<&'static str>, body: &'static str| {
            let mut req = Request::builder()
                .uri("/api/connect/notifications")
                .method(method)
                .header(header::AUTHORIZATION, format!("Bearer {token}"))
                .header(header::CONTENT_TYPE, "application/json")
                .header("sec-fetch-user", "?1")
                .header("device-memory", "4")
                .header("priority", "u=3")
                .header("sec-fetch-mode", "cors")
                .header("user-agent", "test")
                .header("x-client-version", "test")
                .header("traceparent", "test")
                .header("x-forwarded-server", "edge")
                .header("x-forwarded-prefix", "/")
                .header("cf-ray", "opaque")
                .header("via", "proxy");
            if let Some(name) = extra {
                req = req.header(name, "synthetic");
            }
            any_service(api.clone()).call(req.body(Body::from(body)).unwrap(), ())
        };
        for (method, extra, body, expected) in [
            ("GET", None, "", 200),
            ("DELETE", Some("x-session-id"), "", 400),
            ("GET", Some("X-Unum-Owner-Id"), "", 400),
            ("GET", Some("x-device-id"), "", 400),
            ("GET", Some("x-forwarded-user"), "", 200),
            ("GET", Some("x-auth-token"), "", 200),
            ("GET", Some("authorization"), "", 400),
            ("PUT", Some("content-type"), "{}", 415),
            ("GET", None, "{}", 400),
            (
                "PUT",
                None,
                r#"{"provider":"fcm","token":"synthetic","public_key":"example","previous":null,"consent":"push-v2","account_id":"x"}"#,
                400,
            ),
            ("DELETE", None, "", 204),
        ] {
            let response = send(method, extra, body).await;
            assert_eq!(response.status(), expected);
            assert_eq!(response.headers()[header::CACHE_CONTROL], "no-store");
            if expected == 200 {
                let status: serde_json::Value =
                    serde_json::from_slice(&to_bytes(response.into_body(), 256).await?)?;
                let reason = if option_env!("UNUM_CONNECT_PUSH") == Some("0") {
                    "unsupported"
                } else {
                    "disabled_by_admin"
                };
                assert_eq!(status, serde_json::json!({"available":false,"reason":reason}));
            }
        }
        let session = store.resolve(&token).await?.unwrap();
        assert_eq!((session.owner, session.id), (actor.owner, actor.id));
        assert!(store.connect_devices(actor.id).await?.is_empty());
        store.delete_session(actor.id).await?;
        let denied = send("GET", None, "").await;
        assert_eq!(denied.status(), 401);
        assert_eq!(denied.headers()[header::CACHE_CONTROL], "no-store");
        Ok(())
    }
}
