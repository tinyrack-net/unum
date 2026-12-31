//! Server-only adapter. No caller-selected URLs, roles, scopes, headers or payloads.
use super::{LIMIT, Relay, ServerIdentity, now};
use crate::{connect::push::jwe::DevicePushKey, store::connect::ConnectDevice};
use reqwest::{
    Method, RequestBuilder, Response,
    header::{AUTHORIZATION, HeaderValue, RETRY_AFTER},
};
use serde::Deserialize;
use std::time::Duration;
use unum_proto::connect::ConnectPushEvent;
use uuid::Uuid;

pub(crate) struct PushRelay<'a> {
    relay: &'a Relay,
    server: Uuid,
}

impl ServerIdentity {
    pub(crate) fn push_relay(&self) -> Option<PushRelay<'_>> {
        if !self.registration_allows_push() {
            return None;
        }
        Some(PushRelay { relay: self.active_relay()?, server: self.server_id })
    }
}

/// Persist the association server-side. Never accept the remote ID from a client.
#[derive(Clone, Copy)]
pub(crate) struct Binding {
    pub server: Uuid,
    pub session: Uuid,
    pub device: Uuid,
}

/// Only the device refresh secret is released, once, over the bound authenticated channel.
pub(crate) struct Registration {
    pub binding: Binding,
    pub refresh_bearer: String,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Failure {
    Denied,
    Invalid,
    Missing,
    Expired,
    Gone,
    Uncertain,
    RetryAfter(u64),
    CleanupRequired(Uuid),
}
use Failure::*;
type Result<T> = std::result::Result<T, Failure>;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Created {
    device_id: String,
    #[serde(default)]
    refresh_bearer: serde_json::Value,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Credential {
    credential_id: String,
    bearer: String,
    expires_at: u64,
}

fn id(raw: &str) -> Result<Uuid> {
    let id = Uuid::parse_str(raw).map_err(|_| Invalid)?;
    if id.get_version() != Some(uuid::Version::Random)
        || id.get_variant() != uuid::Variant::RFC4122
        || id.to_string() != raw
    {
        return Err(Invalid);
    }
    Ok(id)
}
fn secret(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit())
}

async fn request(builder: RequestBuilder, expected: u16, limit: Duration) -> Result<Response> {
    let response = builder.timeout(limit).send().await.map_err(|_| Uncertain)?;
    match response.status().as_u16() {
        n if n == expected => Ok(response),
        401 | 403 => Err(Denied),
        404 => Err(Missing),
        410 => Err(Gone),
        429 | 503 => {
            let mut values = response.headers().get_all(RETRY_AFTER).iter();
            let delay = match values.next() {
                None => 1,
                Some(v) => {
                    let s = v.to_str().map_err(|_| Invalid)?;
                    if values.next().is_some() || !s.bytes().all(|b| b.is_ascii_digit()) {
                        return Err(Invalid);
                    }
                    s.parse::<u64>().map_err(|_| Invalid)?.max(1)
                }
            };
            Err(RetryAfter(delay))
        }
        500..=599 => Err(Uncertain),
        _ => Err(Invalid),
    }
}
async fn created<T: serde::de::DeserializeOwned>(builder: RequestBuilder, limit: Duration) -> Result<T> {
    let mut response = request(builder, 201, limit).await?;
    let mut data = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| Uncertain)? {
        if data.len() + chunk.len() > 1024 {
            return Err(Invalid);
        }
        data.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&data).map_err(|_| Invalid)
}

impl PushRelay<'_> {
    fn independent(&self, token: &str) -> bool {
        secret(token) && self.relay.auth.as_bytes().get(7..) != Some(token.as_bytes())
    }
    fn manage(&self, method: Method, suffix: &str) -> RequestBuilder {
        self.relay
            .client
            .request(method, format!("{}/v1/servers/{}/devices{}", self.relay.origin, self.server, suffix))
            .header(AUTHORIZATION, self.relay.auth.clone())
    }
    fn check(&self, b: Binding, active: &ConnectDevice) -> Result<()> {
        if b.server != self.server || b.session != active.session || !active.push || b.device.is_nil() {
            return Err(Denied);
        }
        Ok(())
    }
    /// Pass a fresh, owner-scoped active session, not an invite or cached permission.
    pub(crate) async fn register(&self, active: &ConnectDevice) -> Result<Registration> {
        if !active.push || active.session.is_nil() {
            return Err(Denied);
        }
        let new: Created = created(self.manage(Method::POST, ""), LIMIT).await?;
        let device = id(&new.device_id)?;
        let binding = Binding { server: self.server, session: active.session, device };
        let setup = async {
            let serde_json::Value::String(refresh_bearer) = new.refresh_bearer else { return Err(Invalid) };
            if !self.independent(&refresh_bearer) {
                return Err(Invalid);
            }
            self.grant(binding, active).await?;
            Ok(Registration { binding, refresh_bearer })
        }
        .await;
        if setup.is_err() && self.remove(binding).await.is_err() {
            return Err(CleanupRequired(device));
        }
        setup
    }
    pub(crate) async fn grant(&self, b: Binding, active: &ConnectDevice) -> Result<()> {
        self.check(b, active)?;
        request(self.manage(Method::PUT, &format!("/{}/grants/push", b.device)), 204, LIMIT).await?;
        Ok(())
    }
    /// Still permitted after local withdrawal. Does not touch relay grants.
    #[cfg(test)]
    pub(crate) async fn revoke(&self, b: Binding) -> Result<()> {
        if b.server != self.server {
            return Err(Denied);
        }
        request(self.manage(Method::DELETE, &format!("/{}/grants/push", b.device)), 204, LIMIT).await?;
        Ok(())
    }
    /// Only for a dedicated, newly created device (including failed local persistence).
    pub(crate) async fn remove(&self, b: Binding) -> Result<()> {
        if b.server != self.server {
            return Err(Denied);
        }
        request(self.manage(Method::DELETE, &format!("/{}", b.device)), 204, LIMIT).await?;
        Ok(())
    }
    /// One attempt only. A retry must repeat authorization and retain the original event/deadline.
    pub(crate) async fn send(
        &self,
        b: Binding,
        active: &ConnectDevice,
        key: &DevicePushKey,
        event: &ConnectPushEvent,
    ) -> Result<()> {
        self.check(b, active)?;
        if event.server_id != self.server || event.session_id != b.session {
            return Err(Denied);
        }
        if event.issued_at > now() || event.expires_at > 9_007_199_254_740_991 {
            return Err(Invalid);
        }
        let expires = event.expires_at;
        let budget = |end: u64| {
            std::time::UNIX_EPOCH
                .checked_add(Duration::from_secs(end))
                .and_then(|time| time.duration_since(std::time::SystemTime::now()).ok())
                .filter(|s| !s.is_zero())
                .map(|s| s.min(LIMIT))
                .ok_or(Expired)
        };
        let attempt = async {
            let jwe = key.encrypt(event).map_err(|_| Invalid)?;
            if jwe.len() > 4096 {
                return Err(Invalid);
            }
            let c: Credential = created(
                self.manage(Method::POST, &format!("/{}/grants/push/credentials/server", b.device)),
                budget(expires)?,
            )
            .await?;
            id(&c.credential_id)?;
            if !self.independent(&c.bearer) || c.expires_at > now() + 120 {
                return Err(Invalid);
            }
            if c.expires_at <= now() {
                return Err(Expired);
            }
            let mut auth = HeaderValue::from_str(&format!("Bearer {}", c.bearer)).map_err(|_| Invalid)?;
            auth.set_sensitive(true);
            let send = self
                .relay
                .client
                .post(format!("{}/v1/push/{}/{}/send", self.relay.origin, self.server, b.device))
                .header(AUTHORIZATION, auth)
                .json(&serde_json::json!({"jwe":jwe,"expiresAt":expires}));
            request(send, 204, budget(expires.min(c.expires_at))?).await?;
            Ok(())
        };
        match tokio::time::timeout(budget(expires)?, attempt).await.unwrap_or(Err(Uncertain)) {
            Err(RetryAfter(s)) if now().saturating_add(s) >= expires => Err(Expired),
            Err(Uncertain) if now() >= expires => Err(Expired),
            result => result,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{
        Router,
        body::Bytes,
        http::{HeaderMap, StatusCode, Uri},
    };
    use rand::{RngCore, rngs::OsRng};
    use serde_json::{Value, json};
    use std::sync::{Arc, Mutex};
    use unum_proto::client::ActivityNotification;

    fn token() -> String {
        format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple())
    }
    struct Step {
        method: Method,
        path: String,
        auth: String,
        status: u16,
        reply: String,
        expires: Option<u64>,
    }
    struct Mock {
        relay: Relay,
        server: Uuid,
        device: Uuid,
        admin: String,
        short: String,
        steps: Arc<Mutex<std::collections::VecDeque<Step>>>,
    }
    impl Mock {
        async fn new() -> Self {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let origin = format!("http://{}", listener.local_addr().unwrap());
            let admin = token();
            let this = Self {
                relay: Relay::configured(&origin, &admin).unwrap(),
                server: Uuid::new_v4(),
                device: Uuid::new_v4(),
                admin,
                short: token(),
                steps: Default::default(),
            };
            let steps = this.steps.clone();
            let app =
                Router::new().fallback(move |method: Method, uri: Uri, headers: HeaderMap, body: Bytes| {
                    let steps = steps.clone();
                    async move {
                        let mut queue = steps.lock().unwrap();
                        let step = queue.front().expect("unexpected request");
                        assert!(method == step.method && uri.to_string() == step.path);
                        assert!(headers[AUTHORIZATION] == format!("Bearer {}", step.auth));
                        if let Some(expires) = step.expires {
                            let v: Value = serde_json::from_slice(&body).unwrap();
                            assert!(v.as_object().unwrap().len() == 2 && v["expiresAt"] == expires);
                            let jwe = v["jwe"].as_str().unwrap();
                            assert!(jwe.split('.').count() == 5 && jwe.contains("..") && !jwe.contains('{'));
                        } else {
                            assert!(body.is_empty())
                        }
                        let step = queue.pop_front().unwrap();
                        (
                            StatusCode::from_u16(step.status).unwrap(),
                            [("location", "/must-not-follow"), ("retry-after", "3")],
                            step.reply,
                        )
                    }
                });
            tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
            this
        }
        fn api(&self) -> PushRelay<'_> {
            PushRelay { relay: &self.relay, server: self.server }
        }
        fn expect(&self, method: Method, suffix: &str, status: u16, reply: String, expires: Option<u64>) {
            let (path, auth) = if expires.is_some() {
                (format!("/v1/push/{}/{}/send", self.server, self.device), self.short.clone())
            } else {
                let base = format!("/v1/servers/{}/devices", self.server);
                (
                    if suffix == "new" { base } else { format!("{base}/{}{suffix}", self.device) },
                    self.admin.clone(),
                )
            };
            self.steps.lock().unwrap().push_back(Step { method, path, auth, status, reply, expires });
        }
        fn issue(&self, expires: u64) {
            self.expect(
                Method::POST,
                "/grants/push/credentials/server",
                201,
                json!({"credentialId":Uuid::new_v4(),"bearer":self.short,"expiresAt":expires}).to_string(),
                None,
            )
        }
        fn done(&self) {
            assert!(self.steps.lock().unwrap().is_empty())
        }
    }
    fn active() -> ConnectDevice {
        ConnectDevice {
            session: Uuid::new_v4(),
            push: true,
            remote: false,
            name: String::new(),
            fingerprint: String::new(),
        }
    }
    #[tokio::test]
    async fn enrollment_and_withdrawal() {
        let m = Mock::new().await;
        let api = m.api();
        let mut a = active();
        let refresh = token();
        m.expect(
            Method::POST,
            "new",
            201,
            json!({"deviceId":m.device,"refreshBearer":refresh}).to_string(),
            None,
        );
        m.expect(Method::PUT, "/grants/push", 204, String::new(), None);
        let r = api.register(&a).await.unwrap();
        assert!(r.refresh_bearer == refresh && r.binding.device == m.device);
        a.push = false;
        assert!(matches!(api.register(&a).await, Err(Denied)));
        assert_eq!(api.grant(r.binding, &a).await, Err(Denied));
        m.expect(Method::DELETE, "/grants/push", 204, String::new(), None);
        api.revoke(r.binding).await.unwrap();
        m.done();
    }
    #[tokio::test]
    async fn rollback_only_new_device_and_reject_redirect() {
        let m = Mock::new().await;
        let api = m.api();
        for (refresh, status) in [(token(), 204), (m.admin.clone(), 503)] {
            m.expect(
                Method::POST,
                "new",
                201,
                json!({"deviceId":m.device,"refreshBearer":refresh}).to_string(),
                None,
            );
            if status == 204 {
                m.expect(Method::PUT, "/grants/push", 307, String::new(), None)
            }
            m.expect(Method::DELETE, "", status, String::new(), None);
            assert_eq!(
                api.register(&active()).await.err(),
                Some(if status == 204 { Invalid } else { CleanupRequired(m.device) })
            );
        }
        m.done();
    }
    #[tokio::test]
    async fn scoped_encrypted_send_and_deadlines() {
        let m = Mock::new().await;
        let api = m.api();
        let a = active();
        let b = Binding { server: m.server, session: a.session, device: m.device };
        let mut e = ConnectPushEvent {
            v: 1,
            event_id: Uuid::new_v4(),
            server_id: m.server,
            account_id: Uuid::new_v4(),
            session_id: a.session,
            conversation_id: Uuid::new_v4(),
            revision: 1,
            event: ActivityNotification::Completed,
            elapsed_ms: None,
            issued_at: now(),
            expires_at: now() + 60,
        };
        let mut bytes = [0; 32];
        OsRng.fill_bytes(&mut bytes);
        let key = DevicePushKey::new(m.server, e.account_id, a.session, &bytes).unwrap();
        assert_eq!(api.send(b, &active(), &key, &e).await, Err(Denied));
        m.issue(now());
        assert_eq!(api.send(b, &a, &key, &e).await, Err(Expired));
        m.issue(now() + 600);
        assert_eq!(api.send(b, &a, &key, &e).await, Err(Invalid));
        for (status, result) in [
            (204, Ok(())),
            (401, Err(Denied)),
            (404, Err(Missing)),
            (410, Err(Gone)),
            (503, Err(RetryAfter(3))),
            (502, Err(Uncertain)),
            (200, Err(Invalid)),
        ] {
            m.issue(now() + 120);
            m.expect(Method::POST, "", status, String::new(), Some(e.expires_at));
            assert_eq!(api.send(b, &a, &key, &e).await, result);
        }
        e.expires_at = now() + 3;
        m.issue(now() + 120);
        m.expect(Method::POST, "", 503, String::new(), Some(e.expires_at));
        assert_eq!(api.send(b, &a, &key, &e).await, Err(Expired));
        e.expires_at = now();
        assert_eq!(api.send(b, &a, &key, &e).await, Err(Expired));
        m.done();
    }
}
