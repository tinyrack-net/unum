//! At most one registration PUT per deployment. Central availability never gates direct TLS.
use super::{
    ServerIdentity, cleanup, identity::IdentityProtector, relay::Relay, start_notifications, supervisor,
};
use anyhow::{Result, anyhow, ensure};
use rand::{RngCore, rngs::OsRng};
use reqwest::{Method, StatusCode};
use ring::aead::{Aad, Nonce};
use sqlx::AnyPool;
use std::sync::{Arc, Mutex, OnceLock};
use tokio::{sync::oneshot, task::JoinHandle};
use unum_proto::connect::ConnectCapabilities;
use uuid::Uuid;
use zeroize::Zeroizing;

pub(super) struct Central {
    features: Mutex<ConnectCapabilities>,
    // Consume + handoff is one operation with respect to administrator writes.
    pub(super) enrollment: Arc<tokio::sync::RwLock<()>>,
    pending: Mutex<Option<IdentityProtector>>,
    pub(super) active: OnceLock<Relay>,
    #[cfg(test)]
    pub(super) loopback_port: OnceLock<u16>,
}

impl Central {
    pub(super) fn features(&self) -> ConnectCapabilities {
        *self.features.lock().unwrap()
    }
    pub(super) fn set_features(&self, features: ConnectCapabilities) {
        *self.features.lock().unwrap() = features;
    }
    pub(super) fn new(
        key: IdentityProtector,
        remote_access_enabled: bool,
        mobile_notifications_enabled: bool,
    ) -> Self {
        Self {
            features: Mutex::new(ConnectCapabilities { remote_access_enabled, mobile_notifications_enabled }),
            enrollment: Default::default(),
            pending: Mutex::new(Some(key)),
            active: OnceLock::new(),
            #[cfg(test)]
            loopback_port: OnceLock::new(),
        }
    }

    async fn confirm<F, Fut>(&self, pool: &AnyPool, identity: &ServerIdentity, send: F) -> Result<()>
    where
        F: FnOnce(reqwest::RequestBuilder) -> Fut,
        Fut: Future<Output = Result<StatusCode>>,
    {
        let (relay, method) = {
            let key = self.pending.lock().unwrap().take().ok_or_else(invalid)?;
            prepare(pool, identity, &key).await?
        };
        // Never hold a DB connection while contacting the service. No retry on
        // any result (including timeout, 401, 409, redirects or lost responses).
        let status = send(relay.registration_request(method, identity.server_id)).await?;
        ensure!(status == StatusCode::NO_CONTENT, invalid());
        self.active.set(relay).map_err(|_| invalid())
    }
}

fn invalid() -> anyhow::Error {
    anyhow!("Connect central registration unavailable")
}

fn aad(identity: &ServerIdentity, generation: Uuid, origin: &str) -> Aad<Vec<u8>> {
    let mut data = b"unum/connect/registration/v1\0".to_vec();
    data.extend_from_slice(identity.server_id.as_bytes());
    data.extend_from_slice(generation.as_bytes());
    data.extend_from_slice(identity.fingerprint.as_bytes());
    data.push(0);
    data.extend_from_slice(origin.as_bytes());
    Aad::from(data)
}

async fn prepare(
    pool: &AnyPool,
    identity: &ServerIdentity,
    key: &IdentityProtector,
) -> Result<(Relay, Method)> {
    let origin = identity
        .relay_url
        .as_deref()
        .filter(|v| super::valid_origin(v) && !v.ends_with('/'))
        .ok_or_else(invalid)?;
    let cipher = key.registration_cipher();
    let mut tx = pool.begin().await?;
    // Lock the registration before deciding whether the sole PUT is still available.
    let (generation, sealed, server): (String, Vec<u8>, Vec<u8>) = sqlx::query_as(
        "SELECT r.generation, r.sealed, i.sealed FROM connect_registration r JOIN connect_identity i ON i.slot=r.slot
         WHERE r.slot=1 AND i.state='ready' FOR UPDATE OF r",
    )
    .fetch_one(&mut *tx)
    .await?;
    // Recheck the exact deployment inside the registration transaction. A stale
    // startup handle must not initialize a new generation on another database.
    let stored = key.restore(server)?;
    ensure!(stored.server_id == identity.server_id && stored.fingerprint == identity.fingerprint, invalid());
    let mut token = Zeroizing::new([0u8; 32]);
    let method = if generation.is_empty() && sealed.is_empty() {
        let generation = Uuid::new_v4();
        let mut nonce = [0u8; 12];
        OsRng.try_fill_bytes(&mut nonce).map_err(|_| invalid())?;
        OsRng.try_fill_bytes(&mut *token).map_err(|_| invalid())?;
        let mut sealed = Zeroizing::new(Vec::with_capacity(60));
        sealed.extend_from_slice(&nonce);
        sealed.extend_from_slice(&*token);
        let tag = cipher
            .seal_in_place_separate_tag(
                Nonce::assume_unique_for_key(nonce),
                aad(identity, generation, origin),
                &mut sealed[12..],
            )
            .map_err(|_| invalid())?;
        sealed.extend_from_slice(tag.as_ref());
        let written = sqlx::query("UPDATE connect_registration SET generation=$1, sealed=$2 WHERE slot=1 AND generation='' AND length(sealed)=0")
            .bind(generation.to_string()).bind(&sealed[..]).execute(&mut *tx).await?;
        ensure!(written.rows_affected() == 1, invalid());
        Method::PUT
    } else {
        ensure!(sealed.len() == 60, invalid());
        let id = Uuid::parse_str(&generation).map_err(|_| invalid())?;
        ensure!(
            id.get_version_num() == 4
                && id.get_variant() == uuid::Variant::RFC4122
                && generation == id.to_string(),
            invalid()
        );
        let mut sealed = Zeroizing::new(sealed);
        let nonce = Nonce::try_assume_unique_for_key(&sealed[..12]).map_err(|_| invalid())?;
        let bytes = cipher
            .open_in_place(nonce, aad(identity, id, origin), &mut sealed[12..])
            .map_err(|_| invalid())?;
        token.copy_from_slice(bytes);
        Method::HEAD
    };
    let text = Zeroizing::new(hex::encode(token.as_slice()));
    // Only the synthetic transport changes; the stored HTTPS origin remains pinned.
    #[cfg(test)]
    let loopback = identity
        .registration
        .as_ref()
        .and_then(|c| c.loopback_port.get())
        .map(|port| format!("http://127.0.0.1:{port}"));
    #[cfg(test)]
    let origin = loopback.as_deref().unwrap_or(origin);
    let relay = Relay::configured(origin, &text)?;
    tx.commit().await?;
    Ok((relay, method))
}

pub(crate) struct Workers {
    refresh: tokio::sync::mpsc::Sender<oneshot::Sender<()>>,
    task: JoinHandle<()>,
}
impl Workers {
    pub(super) fn finished(&self) -> bool {
        self.task.is_finished()
    }

    pub(super) async fn configure(&self, central: &Central, features: ConnectCapabilities) {
        central.set_features(features);
        let (ack, done) = oneshot::channel();
        if self.refresh.send(ack).await.is_ok() {
            let _ = done.await;
        }
    }

    pub(crate) async fn shutdown(self) {
        drop(self.refresh);
        let _ = self.task.await;
    }
}

pub(crate) fn start_workers(app: &Arc<crate::App>, identity: Arc<ServerIdentity>) -> Option<Workers> {
    if identity.registration.is_none() && identity.active_relay().is_none() {
        return None;
    }
    let app = app.clone();
    let (refresh, mut changes) = tokio::sync::mpsc::channel::<oneshot::Sender<()>>(1);
    let task = tokio::spawn(async move {
        if let Some(central) = &identity.registration {
            let confirmed = central.confirm(&app.store.db.pool, &identity, |request| async move {
                Ok(request.send().await.map_err(|_| invalid())?.status())
            });
            tokio::pin!(confirmed);
            loop {
                tokio::select! {
                    change = changes.recv() => match change {
                        // Until confirmation no path is running. Never replay the
                        // registration just because an additional grant changed.
                        Some(ack) => {let _=ack.send(());},None=>return,
                    },
                    result = &mut confirmed => {
                        if result.is_err() {
                            tracing::warn!("Connect central unavailable; direct service retained, no registration retry");
                            return;
                        }
                        break;
                    }
                }
            }
        }
        let relay = identity.active_relay().unwrap();
        let mut notifications: Option<super::push::listener::Listener> = None;
        let mut remote: Option<supervisor::Supervisor> = None;
        let mut push_cleanup: Option<cleanup::Cleanup> = None;
        let mut remote_cleanup: Option<cleanup::Cleanup> = None;
        let mut change: Option<oneshot::Sender<()>> = None;
        loop {
            if !identity.post_pair_push_enabled() {
                relay.cancel_push_pairings();
                if let Some(worker) = notifications.take() {
                    worker.shutdown().await;
                }
            } else if notifications.is_none() {
                notifications = start_notifications(&app, &identity);
            }
            if identity.push_only() {
                if let Some(worker) = remote.take() {
                    worker.shutdown().await;
                }
                if let Some(worker) = remote_cleanup.take() {
                    worker.shutdown().await;
                }
                relay.shutdown().await;
            } else if remote.is_none() {
                relay.resume_pairing();
                remote = supervisor::start(&app, identity.clone());
                remote_cleanup = cleanup::start(&app.store, Some(&identity), cleanup::Queue::Remote);
            }
            if identity.push_only() || !identity.post_pair_push_enabled() {
                if let Some(worker) = push_cleanup.take() {
                    worker.shutdown().await;
                }
            } else if push_cleanup.is_none() {
                push_cleanup = cleanup::start(&app.store, Some(&identity), cleanup::Queue::Push);
            }
            if let Some(ack) = change {
                let _ = ack.send(());
            }
            change = changes.recv().await;
            if change.is_none() {
                break;
            }
        }
        if let Some(worker) = notifications {
            worker.shutdown().await;
        }
        if let Some(worker) = remote {
            worker.shutdown().await;
        }
        if let Some(worker) = remote_cleanup {
            worker.shutdown().await;
        }
        if let Some(worker) = push_cleanup {
            worker.shutdown().await;
        }
        relay.shutdown().await;
    });
    Some(Workers { refresh, task })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{connect::identity, db::Db};
    use reqwest::header::{AUTHORIZATION, CACHE_CONTROL};
    use sha2::{Digest, Sha256};

    impl ServerIdentity {
        pub(crate) async fn confirm_loopback(
            &self,
            pool: &AnyPool,
            port: u16,
        ) -> Result<rustls::pki_types::CertificateDer<'static>> {
            ensure!(port != 0 && self.direct_url.is_none());
            let central = self.registration.as_ref().ok_or_else(invalid)?;
            let sealed = sqlx::query_scalar("SELECT sealed FROM connect_identity WHERE slot=1")
                .fetch_one(pool)
                .await?;
            let prepared = central.pending.lock().unwrap().as_ref().ok_or_else(invalid)?.restore(sealed)?;
            central.loopback_port.set(port).map_err(|_| invalid())?;
            let server = self.server_id;
            central
                .confirm(pool, self, |builder| async move {
                    let (client, request) = builder.build_split();
                    let request = request?;
                    ensure!(request.method() == Method::PUT);
                    ensure!(
                        request.url().as_str()
                            == format!("http://127.0.0.1:{port}/v1/registrations/{server}")
                    );
                    let response = client.execute(request).await?;
                    ensure!(self.relay_origin().is_none());
                    Ok(response.status())
                })
                .await?;
            ensure!(prepared.server_id == server && prepared.fingerprint == self.fingerprint);
            Ok(prepared.leaf)
        }
    }

    fn protector() -> Result<IdentityProtector> {
        IdentityProtector::new(&[19; 32])
    }

    async fn boot(pool: &AnyPool) -> Result<ServerIdentity> {
        let key = protector()?;
        let p = identity::prepare(pool, Some(&key), false).await?.unwrap();
        Ok(ServerIdentity {
            server_id: p.server_id,
            fingerprint: p.fingerprint,
            tls: p.tls,
            direct_url: Some("https://direct.invalid".into()),
            relay_url: Some("https://central.invalid".into()),
            relay: None,
            registration: Some(Arc::new(Central::new(key, true, true))),
            protection: Some(Arc::new(crate::store::connect::delivery::DeliveryProtector::new(&[22; 32])?)),
        })
    }

    async fn snapshot(pool: &AnyPool) -> Result<(String, Vec<u8>)> {
        Ok(sqlx::query_as("SELECT generation,sealed FROM connect_registration WHERE slot=1")
            .fetch_one(pool)
            .await?)
    }

    // Inspect the built request in memory; no socket, DNS, real key or server.
    async fn mock(
        pool: &AnyPool,
        id: &ServerIdentity,
        expected: Method,
        status: Option<StatusCode>,
        digest: &mut Option<[u8; 32]>,
    ) -> Result<()> {
        let central = id.registration.as_ref().unwrap();
        central
            .confirm(pool, id, |builder| async move {
                let req = builder.build()?;
                assert_eq!(req.method(), expected);
                assert_eq!(
                    req.url().as_str(),
                    format!("https://central.invalid/v1/registrations/{}", id.server_id)
                );
                assert!(req.body().is_none());
                assert!(req.headers()[CACHE_CONTROL] == "no-store");
                let auth = &req.headers()[AUTHORIZATION];
                assert!(auth.is_sensitive());
                let text = auth.to_str()?.strip_prefix("Bearer ").unwrap();
                assert!(
                    text.len() == 64 && text.bytes().all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
                );
                let bytes = Zeroizing::new(hex::decode(text)?);
                assert!(bytes.as_slice() != [19; 32] && bytes.as_slice() != [22; 32]);
                let hash: [u8; 32] = Sha256::digest(&*bytes).into();
                if let Some(old) = digest {
                    assert!(*old == hash);
                } else {
                    *digest = Some(hash);
                }
                let (generation, sealed) = snapshot(pool).await?;
                assert_eq!(Uuid::parse_str(&generation)?.get_version_num(), 4);
                assert_eq!(sealed.len(), 60);
                assert!(!sealed.windows(32).any(|w| w == bytes.as_slice()));
                assert!(id.relay_origin().is_none() && id.push_relay().is_none());
                status.ok_or_else(invalid)
            })
            .await
    }

    #[tokio::test]
    #[ignore = "requires sibling unum-connect with local Miniflare"]
    async fn miniflare_registration_restart() -> Result<()> {
        use std::{process::Stdio, time::Duration};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
        use tokio::time::timeout;
        let mut child = tokio::process::Command::new("node")
            .current_dir(concat!(env!("CARGO_MANIFEST_DIR"), "/../../../unum-connect"))
            .args(["tests/rust-relay-contract.mjs", "registration"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()?;
        let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
        let port: u16 =
            timeout(Duration::from_secs(15), lines.next_line()).await??.ok_or_else(invalid)?.parse()?;
        ensure!(port != 0);
        let dir = tempfile::tempdir()?;
        let url = unum_test_db::for_path(&dir.path().join("restart.db")).await?;
        let mut saved = None;
        for expected in [Method::PUT, Method::HEAD] {
            let db = Db::connect(&url).await?;
            let id = boot(&db.pool).await?;
            let central = id.registration.as_ref().unwrap();
            let server = id.server_id;
            ensure!(id.active_relay().is_none());
            central
                .confirm(&db.pool, &id, |builder| async move {
                    let (client, request) = builder.build_split();
                    let mut request = request?;
                    ensure!(request.method() == expected && request.body().is_none());
                    ensure!(
                        request.url().as_str()
                            == format!("https://central.invalid/v1/registrations/{server}")
                    );
                    // Only test transport changes. The persisted binding and actual request
                    // headers come from production registration code, never from the worker.
                    *request.url_mut() =
                        format!("http://127.0.0.1:{port}/v1/registrations/{server}").parse()?;
                    let response = client.execute(request).await?;
                    ensure!(response.headers()[CACHE_CONTROL] == "no-store");
                    ensure!(response.status() == StatusCode::NO_CONTENT);
                    eprintln!("Local Hono registration: {expected} 204");
                    Ok(response.status())
                })
                .await?;
            ensure!(id.active_relay().is_some());
            let current = (server, id.fingerprint.clone(), snapshot(&db.pool).await?);
            if let Some(previous) = saved.as_ref() {
                ensure!(previous == &current);
            }
            saved = Some(current);
            db.pool.close().await;
        }
        let mut input = child.stdin.take().unwrap();
        input.write_all(b"verify-registration").await?;
        drop(input);
        ensure!(timeout(Duration::from_secs(10), child.wait()).await??.success());
        eprintln!("D1: one server, no devices, grants, credentials or pairings");
        Ok(())
    }

    #[tokio::test]
    async fn committed_before_put_then_only_head_after_restart() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let url = unum_test_db::for_path(&dir.path().join("central.db")).await?;
        let db = Db::connect(&url).await?;
        let first = boot(&db.pool).await?;
        let mut digest = None;
        mock(&db.pool, &first, Method::PUT, Some(StatusCode::NO_CONTENT), &mut digest).await?;
        assert_eq!(first.relay_origin(), Some("https://central.invalid"));
        assert!(first.registration_allows_push() && first.push_relay().is_some());
        let original = snapshot(&db.pool).await?;
        db.pool.close().await;
        let db = Db::connect(&url).await?;
        let second = boot(&db.pool).await?;
        assert_eq!(first.server_id, second.server_id);
        mock(&db.pool, &second, Method::HEAD, Some(StatusCode::NO_CONTENT), &mut digest).await?;
        assert!(second.active_relay().is_some());
        assert!(snapshot(&db.pool).await? == original);
        db.pool.close().await;
        Ok(())
    }

    #[tokio::test]
    async fn uncertain_conflicting_or_rejected_write_is_never_reissued() -> Result<()> {
        for status in [
            None,
            Some(StatusCode::CONFLICT),
            Some(StatusCode::UNAUTHORIZED),
            Some(StatusCode::TEMPORARY_REDIRECT),
            Some(StatusCode::SERVICE_UNAVAILABLE),
        ] {
            let db = Db::connect(&unum_test_db::fresh().await?).await?;
            let first = boot(&db.pool).await?;
            let mut digest = None;
            assert!(mock(&db.pool, &first, Method::PUT, status, &mut digest).await.is_err());
            assert!(digest.is_some() && first.active_relay().is_none());
            assert!(first.direct_url.is_some());
            rustls::ServerConnection::new(first.tls.clone())?;
            assert!(
                first
                    .registration
                    .as_ref()
                    .unwrap()
                    .confirm(&db.pool, &first, |_| async { panic!("replayed") })
                    .await
                    .is_err()
            );
            let restored = boot(&db.pool).await?;
            assert!(
                mock(&db.pool, &restored, Method::HEAD, Some(StatusCode::UNAUTHORIZED), &mut digest)
                    .await
                    .is_err()
            );
            assert!(restored.active_relay().is_none());
            let recovered = boot(&db.pool).await?;
            mock(&db.pool, &recovered, Method::HEAD, Some(StatusCode::NO_CONTENT), &mut digest).await?;
            assert_eq!(first.fingerprint, recovered.fingerprint);
        }
        Ok(())
    }

    #[tokio::test]
    async fn generation_key_server_and_origin_are_pinned() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let pool = &db.pool;
        let first = boot(pool).await?;
        // Simulated crash after commit, before dispatch.
        assert_eq!(prepare(pool, &first, &protector()?).await?.1, Method::PUT);
        let original = snapshot(pool).await?;
        let mut other = first.clone();
        other.relay_url = Some("https://different.invalid".into());
        assert!(prepare(pool, &other, &protector()?).await.is_err());
        other = first.clone();
        other.server_id = Uuid::new_v4();
        assert!(prepare(pool, &other, &protector()?).await.is_err());
        other = first.clone();
        other.fingerprint = "x".repeat(43);
        assert!(prepare(pool, &other, &protector()?).await.is_err());
        assert!(prepare(pool, &first, &IdentityProtector::new(&[2; 32])?).await.is_err());
        for sql in [
            "UPDATE connect_registration SET generation='',sealed=''::bytea",
            "DELETE FROM connect_registration",
            "UPDATE connect_registration SET sealed=decode(repeat('00',60),'hex')",
        ] {
            let error = sqlx::query(sql).execute(pool).await.unwrap_err();
            assert_eq!(error.as_database_error().unwrap().code().as_deref(), Some("P0001"));
        }
        assert!(original == snapshot(pool).await?);
        assert_eq!(prepare(pool, &first, &protector()?).await?.1, Method::HEAD);
        // Only the synthetic fixture simulates offline row corruption.
        sqlx::query("DROP TRIGGER connect_registration_immutable ON connect_registration")
            .execute(pool)
            .await?;
        sqlx::query("UPDATE connect_registration SET generation=$1")
            .bind(Uuid::new_v4().to_string())
            .execute(pool)
            .await?;
        assert!(prepare(pool, &first, &protector()?).await.is_err());
        sqlx::query("UPDATE connect_registration SET generation=$1,sealed=decode(repeat('00',60),'hex')")
            .bind(original.0)
            .execute(pool)
            .await?;
        assert!(prepare(pool, &first, &protector()?).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn racing_initializers_have_only_one_put() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let url = unum_test_db::for_path(&dir.path().join("race.db")).await?;
        let a = Db::connect(&url).await?;
        let b = Db::connect(&url).await?;
        let first = boot(&a.pool).await?;
        let second = boot(&b.pool).await?;
        let key = protector()?;
        let (x, y) = tokio::try_join!(prepare(&a.pool, &first, &key), prepare(&b.pool, &second, &key))?;
        assert!(matches!((x.1, y.1), (Method::PUT, Method::HEAD) | (Method::HEAD, Method::PUT)));
        a.pool.close().await;
        b.pool.close().await;
        Ok(())
    }
}
