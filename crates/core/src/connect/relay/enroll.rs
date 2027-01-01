//! Initial remote enrollment. Drive to completion even on disconnect; never
//! replay a POST or move a handoff to a replacement connection.
#![allow(dead_code)] // Protected channel dispatch and scheduling are separate.
use super::{LIMIT, Relay, ServerIdentity, Store};
use crate::connect::activation::Active;
use reqwest::{Method, StatusCode, header::AUTHORIZATION};
use serde::Deserialize;
use uuid::Uuid;

#[derive(Debug)]
pub(in crate::connect) enum Failure {
    Disabled,
    Denied,
    AlreadyRegistered,
    Local,
    Central,
    Invalid,
    CleanupPending,
    CleanupRequired(Uuid),
}
use Failure::*;

#[must_use]
pub(in crate::connect) struct Handoff {
    store: Store,
    session: Uuid,
    server: Uuid,
    device: Uuid,
    refresh: String,
}

impl Handoff {
    /// Only the original protected writer. Continue monitoring Active::revoked
    /// through the write. A failed write consumes the handoff too.
    pub(in crate::connect) async fn deliver_once(
        self,
        write: impl AsyncFnOnce(Uuid, &str) -> std::io::Result<()>,
    ) -> std::io::Result<()> {
        if !self.store.connect_remote_active(self.server, self.session, self.device).await.unwrap_or(false) {
            return Err(std::io::ErrorKind::PermissionDenied.into());
        }
        write(self.device, &self.refresh).await
    }
}

/// Retain the TLS VerifiedPeer fingerprint before activation. Never take IDs,
/// fingerprint, endpoint or grant from a request.
pub(in crate::connect) async fn enroll(
    identity: &ServerIdentity,
    store: &Store,
    active: &Active,
    fingerprint: &str,
) -> Result<Handoff, Failure> {
    let (owner, session) = active.ids();
    CentralDevice::new(identity)?.register(&store.scoped(owner), session, fingerprint).await
}

/// Only after consume on the original mTLS channel. Both session and
/// fingerprint must come from the server, not the request body.
pub(in crate::connect) async fn after_pair(
    identity: &ServerIdentity,
    store: &Store,
    session: &crate::store::Session,
    fingerprint: &str,
) -> Result<Handoff, Failure> {
    CentralDevice::new(identity)?.register(&store.scoped(session.owner), session.id, fingerprint).await
}

/// One pass for the supplied owner's durable queue. Stop on unconfirmed DELETE.
pub(in crate::connect) async fn revoke_pending(
    identity: &ServerIdentity,
    store: &Store,
) -> Result<usize, Failure> {
    CentralDevice::new(identity)?.drain(store).await
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Created {
    device_id: String,
    #[serde(default)]
    refresh_bearer: serde_json::Value,
    #[serde(flatten)]
    extra: serde_json::Map<String, serde_json::Value>,
}

struct CentralDevice<'a> {
    relay: &'a Relay,
    server: Uuid,
}
impl<'a> CentralDevice<'a> {
    fn new(identity: &'a ServerIdentity) -> Result<Self, Failure> {
        if identity.push_only() {
            return Err(Disabled);
        }
        Ok(Self { relay: identity.active_relay().ok_or(Disabled)?, server: identity.server_id })
    }
    fn manage(&self, method: Method, suffix: &str) -> reqwest::RequestBuilder {
        self.relay
            .client
            .request(method, format!("{}/v1/servers/{}/devices{}", self.relay.origin, self.server, suffix))
            .header(AUTHORIZATION, self.relay.auth.clone())
            .timeout(LIMIT)
    }
    async fn create(&self) -> Result<(Uuid, Created), Failure> {
        let mut response = self.manage(Method::POST, "").send().await.map_err(|_| Central)?;
        if response.status() != StatusCode::CREATED {
            return Err(Central);
        }
        let mut data = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|_| Central)? {
            if data.len() + chunk.len() > 1024 {
                return Err(Invalid);
            }
            data.extend_from_slice(&chunk);
        }
        let created: Created = serde_json::from_slice(&data).map_err(|_| Invalid)?;
        let id = Uuid::parse_str(&created.device_id).map_err(|_| Invalid)?;
        if id.get_version() != Some(uuid::Version::Random)
            || id.get_variant() != uuid::Variant::RFC4122
            || id.to_string() != created.device_id
        {
            return Err(Invalid);
        }
        Ok((id, created))
    }
    async fn remove(&self, device: Uuid) -> Result<(), Failure> {
        match self.manage(Method::DELETE, &format!("/{device}")).send().await.map_err(|_| Central)?.status() {
            StatusCode::NO_CONTENT | StatusCode::NOT_FOUND | StatusCode::GONE => Ok(()),
            _ => Err(Central),
        }
    }
    async fn drain(&self, store: &Store) -> Result<usize, Failure> {
        let mut count = 0;
        for device in store.pending_connect_remote_revocations(self.server).await.map_err(|_| Local)? {
            self.remove(device).await?;
            if store.ack_connect_remote_revocation(self.server, device).await.map_err(|_| Local)? {
                count += 1;
            }
        }
        Ok(count)
    }
    async fn register(&self, store: &Store, session: Uuid, fp: &str) -> Result<Handoff, Failure> {
        if session.is_nil()
            || self.server.is_nil()
            || !store.connect_device(session, fp).await.map_err(|_| Local)?.is_some_and(|d| d.remote)
        {
            return Err(Denied);
        }
        if sqlx::query("SELECT 1 FROM connect_remotes WHERE owner_id=$1 AND session_id=$2")
            .bind(store.db.owner.to_string())
            .bind(session.to_string())
            .fetch_optional(&store.db.pool)
            .await
            .map_err(|_| Local)?
            .is_some()
        {
            return Err(AlreadyRegistered);
        }
        let (device, new) = self.create().await?;
        // A reused ID is not ours to grant OR delete, even on malformed replies.
        if sqlx::query(
            "SELECT 1 FROM connect_delivery_targets WHERE server_id=$1 AND device_id=$2
            UNION ALL SELECT 1 FROM connect_remote_targets WHERE server_id=$1 AND device_id=$2",
        )
        .bind(self.server.to_string())
        .bind(device.to_string())
        .fetch_optional(&store.db.pool)
        .await
        .map_err(|_| CleanupRequired(device))?
        .is_some()
        {
            return Err(Invalid);
        }
        let result = async {
            let serde_json::Value::String(refresh) = new.refresh_bearer else { return Err(Invalid) };
            if !new.extra.is_empty()
                || refresh.len() != 64
                || !refresh.bytes().all(|b| b.is_ascii_hexdigit())
                || self.relay.auth.as_bytes()[7..].eq_ignore_ascii_case(refresh.as_bytes())
            {
                return Err(Invalid);
            }
            let grant = self
                .manage(Method::PUT, &format!("/{device}/grants/relay"))
                .send()
                .await
                .map_err(|_| Central)?;
            if grant.status() != StatusCode::NO_CONTENT {
                return Err(Central);
            }
            // Atomic permission/fingerprint recheck and insert-only race arbiter.
            if !store.save_connect_remote(session, fp, self.server, device).await.map_err(|_| Local)? {
                return Err(Denied);
            }
            Ok(Handoff { store: store.clone(), session, server: self.server, device, refresh })
        }
        .await;
        if result.is_err() && self.remove(device).await.is_err() {
            // 0056: a target without a binding is the durable deletion queue.
            let queued=sqlx::query("INSERT INTO connect_remote_targets(owner_id,server_id,device_id) VALUES ($1,$2,$3) ON CONFLICT DO NOTHING")
                .bind(store.db.owner.to_string()).bind(self.server.to_string()).bind(device.to_string()).execute(&store.db.pool).await;
            return Err(if queued.is_ok_and(|r| r.rows_affected() == 1) {
                CleanupPending
            } else {
                CleanupRequired(device)
            });
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::Db;
    use axum::{
        Router,
        body::Bytes,
        http::{HeaderMap, Uri},
    };
    use std::sync::{Arc, Mutex};

    #[derive(Clone, Copy)]
    enum Case {
        Success,
        Withdraw,
        Duplicate,
        Retry,
        InvalidSecret,
        PushCollision,
    }

    async fn run(case: Case) -> anyhow::Result<()> {
        let dir = tempfile::tempdir()?;
        let store =
            Store::new(Db::connect(&unum_test_db::for_path(&dir.path().join("enroll.db")).await?).await?);
        let session = store.create_session("phone", None).await?.0.id;
        let actor = store.create_session("actor", None).await?.0.id;
        let fp = "A".repeat(43);
        let server = Uuid::new_v4();
        let device = Uuid::new_v4();
        let winner = Uuid::new_v4();
        let push = if matches!(case, Case::PushCollision) { device } else { Uuid::new_v4() };
        sqlx::query("INSERT INTO connect_delivery_targets(owner_id,server_id,device_id) VALUES ($1,$2,$3)")
            .bind(store.db.owner.to_string())
            .bind(server.to_string())
            .bind(push.to_string())
            .execute(&store.db.pool)
            .await?;
        let events = Arc::new(Mutex::new(Vec::new()));
        let seen = events.clone();
        let db = store.clone();
        let app = Router::new().fallback(move |method: Method, uri: Uri, headers: HeaderMap, body: Bytes| {
            let db = db.clone();
            let seen = seen.clone();
            async move {
                assert!(headers[AUTHORIZATION] == format!("Bearer {}", "a".repeat(64)) && body.is_empty());
                let path = format!("/v1/servers/{server}/devices");
                let n = {
                    let mut log = seen.lock().unwrap();
                    log.push(method.clone());
                    log.len()
                };
                match method {
                    Method::POST => {
                        assert_eq!(uri.to_string(), path);
                        let token = if matches!(case, Case::InvalidSecret) { "a" } else { "b" };
                        (
                            StatusCode::CREATED,
                            serde_json::json!({"deviceId":device,"refreshBearer":token.repeat(64)})
                                .to_string(),
                        )
                    }
                    Method::PUT => {
                        assert_eq!(uri.to_string(), format!("{path}/{device}/grants/relay"));
                        match case {
                            Case::Withdraw => assert!(
                                db.set_connect_permissions(actor, session, false, false).await.unwrap()
                            ),
                            Case::Duplicate => assert!(
                                db.save_connect_remote(session, &"A".repeat(43), server, winner)
                                    .await
                                    .unwrap()
                            ),
                            Case::Retry => return (StatusCode::FORBIDDEN, String::new()),
                            _ => (),
                        }
                        (StatusCode::NO_CONTENT, String::new())
                    }
                    Method::DELETE => {
                        assert_eq!(uri.to_string(), format!("{path}/{device}"));
                        let status = match case {
                            Case::Retry if n <= 4 => StatusCode::SERVICE_UNAVAILABLE,
                            Case::Retry => StatusCode::NOT_FOUND,
                            _ => StatusCode::NO_CONTENT,
                        };
                        (status, String::new())
                    }
                    _ => panic!(),
                }
            }
        });
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let relay = Relay::configured(&format!("http://{}", listener.local_addr()?), &"a".repeat(64))?;
        let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let central = CentralDevice { relay: &relay, server };
        assert!(store.register_connect_device(session, &fp, true, false).await?);
        assert!(matches!(central.register(&store, session, &fp).await, Err(Denied)));
        assert!(store.set_connect_permissions(actor, session, true, true).await?);
        assert!(matches!(central.register(&store.scoped(Uuid::new_v4()), session, &fp).await, Err(Denied)));
        assert!(matches!(central.register(&store, session, &"E".repeat(43)).await, Err(Denied)));
        assert!(events.lock().unwrap().is_empty());
        let result = central.register(&store, session, &fp).await;
        let expected = match case {
            Case::Success => {
                let handoff = result.unwrap();
                assert!(store.connect_remote_active(server, session, device).await?);
                assert!(matches!(central.register(&store, session, &fp).await, Err(AlreadyRegistered)));
                handoff
                    .deliver_once(async |id, refresh| {
                        assert!(id == device && refresh == "b".repeat(64));
                        Ok(())
                    })
                    .await?;
                vec![Method::POST, Method::PUT]
            }
            Case::Withdraw | Case::Duplicate => {
                assert!(matches!(result, Err(Denied)));
                assert_eq!(
                    store.connect_remote_active(server, session, winner).await?,
                    matches!(case, Case::Duplicate)
                );
                vec![Method::POST, Method::PUT, Method::DELETE]
            }
            Case::Retry => {
                assert!(matches!(result, Err(CleanupPending)));
                assert!(matches!(central.drain(&store).await, Err(Central)));
                assert_eq!(store.pending_connect_remote_revocations(server).await?, vec![device]);
                assert_eq!(central.drain(&store).await.unwrap(), 1);
                vec![Method::POST, Method::PUT, Method::DELETE, Method::DELETE, Method::DELETE]
            }
            Case::InvalidSecret => {
                assert!(matches!(result, Err(Invalid)));
                vec![Method::POST, Method::DELETE]
            }
            Case::PushCollision => {
                assert!(matches!(result, Err(Invalid)));
                vec![Method::POST]
            }
        };
        assert_eq!(*events.lock().unwrap(), expected);
        assert_eq!(
            store.connect_remote_active(server, session, device).await?,
            matches!(case, Case::Success)
        );
        assert!(store.pending_connect_remote_revocations(server).await?.is_empty());
        assert_eq!(store.pending_connect_revocations(server).await?, vec![push]);
        task.abort();
        Ok(())
    }
    #[tokio::test]
    async fn scoped_one_shot() -> anyhow::Result<()> {
        run(Case::Success).await
    }
    #[tokio::test]
    async fn withdrawn_during_grant() -> anyhow::Result<()> {
        run(Case::Withdraw).await
    }
    #[tokio::test]
    async fn duplicate_race_preserves_winner() -> anyhow::Result<()> {
        run(Case::Duplicate).await
    }
    #[tokio::test]
    async fn failed_delete_retried_until_absent() -> anyhow::Result<()> {
        run(Case::Retry).await
    }
    #[tokio::test]
    async fn rejects_management_secret() -> anyhow::Result<()> {
        run(Case::InvalidSecret).await
    }
    #[tokio::test]
    async fn never_grant_or_delete_push() -> anyhow::Result<()> {
        run(Case::PushCollision).await
    }
}
