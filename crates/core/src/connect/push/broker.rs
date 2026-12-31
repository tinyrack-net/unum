//! Session-bound push. A staged PUT can be abandoned, never resumed. Only a
//! fresh explicit request can rotate the device ID, ticket and message key.
use crate::{
    connect::ServerIdentity,
    store::{Store, connect::delivery::DeliveryProtector, now},
};
use rand::{RngCore, rngs::OsRng};
use reqwest::{Method, StatusCode};
use sqlx::{AnyConnection, Row};
use uuid::Uuid;

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Failure {
    Disabled,
    Denied,
    Invalid,
    Busy,
    Local,
    Central,
}
impl From<sqlx::Error> for Failure {
    fn from(_: sqlx::Error) -> Self {
        Self::Local
    }
}

pub(crate) struct Registered {
    pub(crate) device: Uuid,
    pub(crate) key: [u8; 32],
    pub(crate) expires_at: u64,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Receipt {
    ticket: String,
    expires_at: u64,
}

fn aad(owner: Uuid, session: Uuid, server: Uuid, device: Uuid, expires: u64) -> Vec<u8> {
    let mut bytes = b"unum/connect/push-subscription/v2".to_vec();
    for id in [owner, session, server, device] {
        bytes.extend_from_slice(id.as_bytes());
    }
    bytes.extend_from_slice(&expires.to_be_bytes());
    bytes
}

macro_rules! live {
    () => {
        " FROM push_subscriptions p
 JOIN sessions s ON s.owner_id=p.owner_id AND s.id=p.session_id
 JOIN accounts a ON a.id=s.owner_id AND a.status='active'
 LEFT JOIN connect_devices d ON d.owner_id=s.owner_id AND d.session_id=s.id
 WHERE p.pending=0 AND p.expires_at>$1 AND (d.session_id IS NULL OR (d.push=1 AND d.push_blocked=0))"
    };
}

pub(crate) async fn status(store: &Store, session: Uuid) -> Result<Option<(Uuid, u64)>, Failure> {
    let row = sqlx::query(concat!(
        "SELECT p.device_id,p.expires_at",
        live!(),
        " AND p.owner_id=$2 AND p.session_id=$3"
    ))
    .bind(now() as i64)
    .bind(store.db.owner.to_string())
    .bind(session.to_string())
    .fetch_optional(&store.db.pool)
    .await?;
    row.map(|r| {
        Ok((r.try_get::<String, _>(0)?.parse().map_err(|_| Failure::Local)?, r.try_get::<i64, _>(1)? as u64))
    })
    .transpose()
}

// Serialize consent changes with the session FK and management withdrawal.
// SQLite starts with a write; PostgreSQL locks only these rows. No locks on HTTP.
async fn lock(store: &Store, tx: &mut AnyConnection, session: Uuid) -> Result<bool, Failure> {
    let owner = store.db.owner.to_string();
    let id = session.to_string();
    macro_rules! locked {
        ($sql:literal) => {
            if store.db.sqlite { $sql } else { concat!($sql, " FOR UPDATE") }
        };
    }
    sqlx::query(locked!(
        "SELECT s.id FROM sessions s JOIN accounts a ON a.id=s.owner_id WHERE s.owner_id=$1
            AND s.id=$2 AND a.status='active'"
    ))
    .bind(&owner)
    .bind(&id)
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(Failure::Denied)?;
    let sql = locked!("SELECT push_blocked FROM connect_devices WHERE owner_id=$1 AND session_id=$2");
    match sqlx::query_scalar::<_, i64>(sql).bind(owner).bind(id).fetch_optional(tx).await? {
        None => Ok(false),
        Some(0) => Ok(true),
        Some(_) => Err(Failure::Denied),
    }
}

pub(crate) async fn disable(store: &Store, session: Uuid) -> Result<(), Failure> {
    let mut tx = store.db.pool.begin().await?;
    let owner = store.db.owner.to_string();
    let id = session.to_string();
    if !store.db.sqlite {
        sqlx::query("SELECT id FROM sessions WHERE owner_id=$1 AND id=$2 FOR UPDATE")
            .bind(&owner)
            .bind(&id)
            .fetch_optional(&mut *tx)
            .await?;
    }
    sqlx::query("UPDATE connect_devices SET push=0,push_epoch=$3 WHERE owner_id=$1 AND session_id=$2")
        .bind(&owner)
        .bind(&id)
        .bind(Uuid::new_v4().to_string())
        .execute(&mut *tx)
        .await?;
    sqlx::query("DELETE FROM push_subscriptions WHERE owner_id=$1 AND session_id=$2")
        .bind(owner)
        .bind(id)
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    store.revocations.send_replace(());
    Ok(())
}

struct Attempt<'a> {
    store: &'a Store,
    session: Uuid,
    server: Uuid,
    device: Uuid,
    previous: Option<Uuid>,
}
impl Attempt<'_> {
    async fn reserve(&self) -> Result<(), Failure> {
        let mut tx = self.store.db.pool.begin().await?;
        let owner = self.store.db.owner.to_string();
        let session = self.session.to_string();
        // Longer than the management client's total timeout. A crash between
        // reservation and finalization leaves only an expiring, unsendable slot.
        let deadline = (now() + 30) as i64;
        sqlx::query(
            "INSERT INTO push_targets(owner_id,server_id,device_id,delete_after) VALUES($1,$2,$3,$4)",
        )
        .bind(&owner)
        .bind(self.server.to_string())
        .bind(self.device.to_string())
        .bind(deadline)
        .execute(&mut *tx)
        .await?;
        lock(self.store, &mut tx, self.session).await?;
        sqlx::query("DELETE FROM push_subscriptions WHERE owner_id=$1 AND session_id=$2 AND expires_at<=$3")
            .bind(&owner)
            .bind(&session)
            .bind(now() as i64)
            .execute(&mut *tx)
            .await?;
        let current = sqlx::query_scalar::<_, String>(
            "SELECT device_id FROM push_subscriptions WHERE owner_id=$1 AND session_id=$2 AND pending=0",
        )
        .bind(&owner)
        .bind(&session)
        .fetch_optional(&mut *tx)
        .await?;
        if current != self.previous.map(|id| id.to_string()) {
            return Err(Failure::Busy);
        }
        let changed = sqlx::query(
            "INSERT INTO
            push_subscriptions(owner_id,session_id,server_id,device_id,expires_at,pending)
            VALUES($1,$2,$3,$4,$5,1) ON CONFLICT DO NOTHING",
        )
        .bind(owner)
        .bind(session)
        .bind(self.server.to_string())
        .bind(self.device.to_string())
        .bind(deadline)
        .execute(&mut *tx)
        .await?;
        if changed.rows_affected() != 1 {
            return Err(Failure::Busy);
        }
        tx.commit().await?;
        Ok(())
    }

    async fn publish(&self, protector: &DeliveryProtector, receipt: Receipt) -> Result<Registered, Failure> {
        let expires_at = receipt.expires_at;
        let mut key = [0u8; 32];
        OsRng.try_fill_bytes(&mut key).map_err(|_| Failure::Local)?;
        let sealed = protector
            .seal_subscription(
                &aad(self.store.db.owner, self.session, self.server, self.device, expires_at),
                &key,
                &receipt.ticket,
            )
            .map_err(|_| Failure::Local)?;
        let mut tx = self.store.db.pool.begin().await?;
        let owner = self.store.db.owner.to_string();
        let session = self.session.to_string();
        if self.store.db.sqlite {
            sqlx::query(
                "UPDATE push_targets SET delete_after=delete_after WHERE device_id=$1 AND server_id=$2",
            )
            .bind(self.device.to_string())
            .bind(self.server.to_string())
            .execute(&mut *tx)
            .await?;
        }
        let paired = lock(self.store, &mut tx, self.session).await?;
        if expires_at <= now() {
            return Err(Failure::Central);
        }
        if let Some(old) = self.previous {
            let deleted = sqlx::query(
                "DELETE FROM push_subscriptions WHERE owner_id=$1 AND session_id=$2 AND pending=0 AND
            device_id=$3",
            )
            .bind(&owner)
            .bind(&session)
            .bind(old.to_string())
            .execute(&mut *tx)
            .await?;
            if deleted.rows_affected() != 1 {
                return Err(Failure::Busy);
            }
        }
        let changed = sqlx::query(
            "UPDATE push_subscriptions SET pending=0,expires_at=$5,sealed=$6 WHERE owner_id=$1
            AND session_id=$2 AND server_id=$3 AND device_id=$4 AND pending=1 AND expires_at>$7",
        )
        .bind(&owner)
        .bind(&session)
        .bind(self.server.to_string())
        .bind(self.device.to_string())
        .bind(expires_at as i64)
        .bind(sealed)
        .bind(now() as i64)
        .execute(&mut *tx)
        .await?;
        if changed.rows_affected() != 1 {
            return Err(Failure::Denied);
        }
        if paired {
            sqlx::query("DELETE FROM connect_deliveries WHERE owner_id=$1 AND session_id=$2")
                .bind(&owner)
                .bind(&session)
                .execute(&mut *tx)
                .await?;
            let result = sqlx::query(
                "UPDATE connect_devices SET push=1,push_epoch=$3 WHERE owner_id=$1 AND session_id=$2
            AND push_blocked=0",
            )
            .bind(owner)
            .bind(session)
            .bind(self.device.to_string())
            .execute(&mut *tx)
            .await?;
            if result.rows_affected() != 1 {
                return Err(Failure::Denied);
            }
        }
        sqlx::query("UPDATE push_targets SET delete_after=0 WHERE server_id=$1 AND device_id=$2")
            .bind(self.server.to_string())
            .bind(self.device.to_string())
            .execute(&mut *tx)
            .await?;
        tx.commit().await?;
        self.store.revocations.send_replace(());
        Ok(Registered { device: self.device, key, expires_at })
    }
}

pub(crate) async fn register(
    identity: &ServerIdentity,
    store: &Store,
    session: Uuid,
    provider: &str,
    token: &str,
    previous: Option<Uuid>,
) -> Result<Registered, Failure> {
    if !identity.post_pair_push_enabled() {
        return Err(Failure::Disabled);
    }
    let valid = match provider {
        "fcm" => {
            (1..=4096).contains(&token.len())
                && token.bytes().all(|c| c.is_ascii_alphanumeric() || b"_:-".contains(&c))
        }
        "apns" => {
            (2..=512).contains(&token.len())
                && token.len().is_multiple_of(2)
                && token.bytes().all(|c| c.is_ascii_hexdigit())
        }
        _ => false,
    };
    if !valid {
        return Err(Failure::Invalid);
    }
    let relay = identity.active_relay().ok_or(Failure::Disabled)?;
    let protector = identity.delivery_protector().ok_or(Failure::Disabled)?;
    let op = Attempt { store, session, server: identity.server_id, device: Uuid::new_v4(), previous };
    op.reserve().await?;
    let mut response = relay
        .broker_request(Method::PUT, op.server, op.device)
        .json(&serde_json::json!({"provider":provider,"token":token,"revision":Uuid::new_v4()}))
        .send()
        .await
        .map_err(|_| Failure::Central)?;
    if response.status() != StatusCode::CREATED {
        return Err(Failure::Central);
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| Failure::Central)? {
        if bytes.len() + chunk.len() > 16384 {
            return Err(Failure::Central);
        }
        bytes.extend_from_slice(&chunk);
    }
    let receipt: Receipt = serde_json::from_slice(&bytes).map_err(|_| Failure::Central)?;
    if !(1..=5500).contains(&receipt.ticket.len())
        || !receipt.ticket.bytes().all(|c| c.is_ascii_alphanumeric() || b"_-".contains(&c))
        || receipt.expires_at > i64::MAX as u64
    {
        return Err(Failure::Central);
    }
    op.publish(protector, receipt).await
}
pub(crate) async fn pending(store: &Store, session: Uuid) -> Result<bool, Failure> {
    Ok(sqlx::query(
        "SELECT 1 FROM push_subscriptions WHERE owner_id=$1 AND session_id=$2 AND pending=1
            AND expires_at>$3",
    )
    .bind(store.db.owner.to_string())
    .bind(session.to_string())
    .bind(now() as i64)
    .fetch_optional(&store.db.pool)
    .await?
    .is_some())
}

pub(super) async fn owners(store: &Store, server: Uuid) -> anyhow::Result<Vec<Uuid>> {
    sqlx::query_scalar::<_, String>(concat!("SELECT DISTINCT p.owner_id", live!(), " AND p.server_id=$2"))
        .bind(now() as i64)
        .bind(server.to_string())
        .fetch_all(&store.db.pool)
        .await?
        .into_iter()
        .map(|s| Ok(s.parse()?))
        .collect()
}

#[derive(Clone, Copy)]
pub(super) struct Target {
    pub session: Uuid,
    pub device: Uuid,
}

pub(super) async fn candidates(store: &Store, server: Uuid) -> anyhow::Result<Vec<Target>> {
    sqlx::query(concat!("SELECT p.session_id,p.device_id", live!(), " AND p.server_id=$2 AND p.owner_id=$3"))
        .bind(now() as i64)
        .bind(server.to_string())
        .bind(store.db.owner.to_string())
        .fetch_all(&store.db.pool)
        .await?
        .into_iter()
        .map(|r| {
            Ok(Target {
                session: r.try_get::<String, _>(0)?.parse()?,
                device: r.try_get::<String, _>(1)?.parse()?,
            })
        })
        .collect()
}

impl Target {
    pub(super) async fn load(
        self,
        store: &Store,
        server: Uuid,
        protector: &DeliveryProtector,
    ) -> anyhow::Result<Option<([u8; 32], String, u64)>> {
        let row = sqlx::query(concat!(
            "SELECT p.sealed,p.expires_at",
            live!(),
            " AND p.server_id=$2 AND p.owner_id=$3 AND p.session_id=$4 AND p.device_id=$5"
        ))
        .bind(now() as i64)
        .bind(server.to_string())
        .bind(store.db.owner.to_string())
        .bind(self.session.to_string())
        .bind(self.device.to_string())
        .fetch_optional(&store.db.pool)
        .await?;
        let Some(row) = row else { return Ok(None) };
        let expires = row.try_get::<i64, _>(1)? as u64;
        let (key, ticket) = protector.open_subscription(
            &aad(store.db.owner, self.session, server, self.device, expires),
            row.try_get(0)?,
        )?;
        Ok(Some((key, ticket, expires)))
    }
}

pub(super) async fn maintain(store: &Store, identity: &ServerIdentity) {
    let mut events = store.revocations.subscribe();
    loop {
        let _ = cleanup(store, identity).await;
        tokio::select! {
            _ = events.changed() => {},
            _ = tokio::time::sleep(std::time::Duration::from_secs(5)) => {},
        }
    }
}

async fn cleanup(store: &Store, identity: &ServerIdentity) -> anyhow::Result<()> {
    let Some(relay) = identity.active_relay() else { return Ok(()) };
    let server = identity.server_id.to_string();
    sqlx::query("DELETE FROM push_subscriptions WHERE expires_at<=$1 AND server_id=$2")
        .bind(now() as i64)
        .bind(&server)
        .execute(&store.db.pool)
        .await?;
    let ids = sqlx::query_scalar::<_, String>(
        "SELECT device_id FROM push_targets t WHERE server_id=$1 AND claimed=0 AND
            delete_after<=$2 AND NOT EXISTS (SELECT 1 FROM push_subscriptions p WHERE
            p.device_id=t.device_id AND p.server_id=t.server_id) ORDER BY delete_after LIMIT 16",
    )
    .bind(&server)
    .bind(now() as i64)
    .fetch_all(&store.db.pool)
    .await?;
    for id in ids {
        let device = id.parse()?;
        // No successful claim is ever retried, even after process death. Keep
        // unresolved claims as non-secret tombstones for operator reconciliation.
        let changed = sqlx::query(
            "UPDATE push_targets SET claimed=1 WHERE server_id=$1 AND device_id=$2 AND claimed=0",
        )
        .bind(&server)
        .bind(&id)
        .execute(&store.db.pool)
        .await?;
        if changed.rows_affected() != 1 {
            continue;
        }
        let result = relay.broker_request(Method::DELETE, identity.server_id, device).send().await;
        if result.is_ok_and(|r| r.status() == StatusCode::NO_CONTENT) {
            sqlx::query("DELETE FROM push_targets WHERE server_id=$1 AND device_id=$2 AND claimed=1")
                .bind(&server)
                .bind(id)
                .execute(&store.db.pool)
                .await?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::Db;
    use anyhow::{Context, Result};
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    fn receipt() -> Receipt {
        Receipt { ticket: "synthetic_ticket".into(), expires_at: now() + 300 }
    }

    #[tokio::test]
    async fn rotation_restart_logout_and_stale_publish() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let url = unum_proto::sqlite::url(&dir.path().join("broker.db"));
        let store = Store::new(Db::connect(&url).await?);
        let session = store.create_session("Android", None).await?.0.id;
        let server = Uuid::new_v4();
        let protector = DeliveryProtector::new(&[1; 32])?;
        let op = Attempt { store: &store, server, session, device: Uuid::new_v4(), previous: None };
        op.reserve().await.unwrap();
        assert!(pending(&store, session).await.unwrap());
        assert_eq!(Attempt { device: Uuid::new_v4(), ..op }.reserve().await, Err(Failure::Busy));
        let first = op.publish(&protector, receipt()).await.unwrap();
        let target = Target { session, device: first.device };
        assert!(target.load(&store, server, &DeliveryProtector::new(&[2; 32])?).await.is_err());
        assert!(target.load(&store.scoped(Uuid::new_v4()), server, &protector).await?.is_none());
        let count: i64 =
            sqlx::query_scalar("SELECT count(*) FROM connect_devices").fetch_one(&store.db.pool).await?;
        assert_eq!(count, 0);
        let op = Attempt { device: Uuid::new_v4(), ..op };
        assert_eq!(op.reserve().await, Err(Failure::Busy));
        let op = Attempt { previous: Some(first.device), ..op };
        op.reserve().await.unwrap();
        let second = op.publish(&protector, receipt()).await.unwrap();
        assert!(first.key != second.key && first.device != second.device);
        assert!(target.load(&store, server, &protector).await?.is_none());
        let abandoned = Attempt { device: Uuid::new_v4(), previous: Some(second.device), ..op };
        abandoned.reserve().await.unwrap();
        store.db.pool.close().await;
        let store = Store::new(Db::connect(&url).await?);
        let target = Target { session, device: second.device };
        assert!(pending(&store, session).await.unwrap());
        let (key, ticket, expires) = target.load(&store, server, &protector).await?.unwrap();
        assert!(key == second.key && ticket == "synthetic_ticket" && expires == second.expires_at);
        assert!(store.delete_session(session).await?);
        assert!(target.load(&store, server, &protector).await?.is_none());
        let stale = Attempt { store: &store, ..abandoned };
        assert!(matches!(stale.publish(&protector, receipt()).await, Err(Failure::Denied)));
        let count: i64 = sqlx::query_scalar("SELECT count(*) FROM push_targets WHERE claimed=0")
            .fetch_one(&store.db.pool)
            .await?;
        assert_eq!(count, 3);
        store.db.pool.close().await;
        Ok(())
    }

    #[tokio::test]
    async fn consent_expiry_and_admin_withdrawal_do_not_change_remote() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let store = Store::new(Db::connect(&unum_proto::sqlite::url(&dir.path().join("consent.db"))).await?);
        let session = store.create_session("iOS", None).await?.0.id;
        let fp = URL_SAFE_NO_PAD.encode([6; 32]);
        assert!(store.register_connect_device(session, &fp, false, true).await?);
        let protector = DeliveryProtector::new(&[1; 32])?;
        let op = Attempt {
            store: &store,
            server: Uuid::new_v4(),
            session,
            device: Uuid::new_v4(),
            previous: None,
        };
        op.reserve().await.unwrap();
        assert!(matches!(
            op.publish(&protector, Receipt { expires_at: now(), ..receipt() }).await,
            Err(Failure::Central)
        ));
        disable(&store, session).await.unwrap();
        assert!(op.publish(&protector, receipt()).await.is_err());
        let op = Attempt { device: Uuid::new_v4(), ..op };
        op.reserve().await.unwrap();
        op.publish(&protector, receipt()).await.unwrap();
        assert!(store.connect_device(session, &fp).await?.unwrap().push);
        sqlx::query("UPDATE push_subscriptions SET expires_at=0").execute(&store.db.pool).await?;
        assert!(status(&store, session).await.unwrap().is_none());
        let op = Attempt { device: Uuid::new_v4(), ..op };
        op.reserve().await.unwrap();
        sqlx::query("UPDATE connect_devices SET push=0").execute(&store.db.pool).await?;
        assert!(matches!(op.publish(&protector, receipt()).await, Err(Failure::Denied)));
        assert_eq!(Attempt { device: Uuid::new_v4(), ..op }.reserve().await, Err(Failure::Denied));
        let device = store.connect_device(session, &fp).await?.unwrap();
        assert!(!device.push && device.remote);
        store.db.pool.close().await;
        Ok(())
    }

    #[tokio::test]
    async fn ambiguous_delete_is_not_replayed_after_restart() -> Result<()> {
        use tokio::io::AsyncReadExt;
        let dir = tempfile::tempdir()?;
        let url = unum_proto::sqlite::url(&dir.path().join("uncertain.db"));
        let store = Store::new(Db::connect(&url).await?);
        let mut identity = crate::connect::test_identity()?.with_test_push_key()?;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        identity.loopback_relay_transport(listener.local_addr()?.port(), "synthetic")?;
        let device = Uuid::new_v4();
        sqlx::query("INSERT INTO push_targets(owner_id,server_id,device_id,delete_after) VALUES($1,$2,$3,0)")
            .bind(store.db.owner.to_string())
            .bind(identity.server_id.to_string())
            .bind(device.to_string())
            .execute(&store.db.pool)
            .await?;
        let mock = async {
            let (mut socket, _) = listener.accept().await?;
            let mut bytes = [0; 6];
            socket.read_exact(&mut bytes).await?;
            assert_eq!(&bytes, b"DELETE");
            Ok::<_, anyhow::Error>(())
        };
        tokio::time::timeout(std::time::Duration::from_secs(3), async {
            tokio::try_join!(cleanup(&store, &identity), mock)
        })
        .await??;
        store.db.pool.close().await;
        let store = Store::new(Db::connect(&url).await?);
        tokio::select! {
            result=cleanup(&store,&identity)=>result?,
            _=listener.accept()=>panic!("replayed uncertain deletion"),
        }
        let claimed: i64 =
            sqlx::query_scalar("SELECT claimed FROM push_targets").fetch_one(&store.db.pool).await?;
        assert_eq!(claimed, 1);
        store.db.pool.close().await;
        Ok(())
    }

    #[tokio::test]
    #[ignore = "requires sibling unum-connect Node/Miniflare mock"]
    async fn miniflare_push_v2() -> Result<()> {
        use std::{process::Stdio, time::Duration};
        use tokio::{
            io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
            time::timeout,
        };
        use unum_proto::client::{
            ActivityEvent, ActivityNotification, ConversationActivity, ConversationState,
        };
        let mut child = tokio::process::Command::new("node")
            .current_dir(concat!(env!("CARGO_MANIFEST_DIR"), "/../../../unum-connect"))
            .arg("tests/rust-push-v2-contract.mjs")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()?;
        let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
        let port: u16 =
            timeout(Duration::from_secs(15), lines.next_line()).await??.context("mock not ready")?.parse()?;
        let client = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .retry(reqwest::retry::never())
            .timeout(Duration::from_secs(5))
            .build()?;
        let response = client.post(format!("http://127.0.0.1:{port}/v1/servers")).send().await?;
        assert_eq!(response.status(), 201);
        let config: serde_json::Value = response.json().await?;
        let mut identity = crate::connect::test_identity()?.with_test_push_key()?;
        identity.server_id = config["serverId"].as_str().context("missing id")?.parse()?;
        identity
            .loopback_relay_transport(port, config["managementBearer"].as_str().context("missing auth")?)?;
        let dir = tempfile::tempdir()?;
        let store = Store::new(Db::connect(&unum_proto::sqlite::url(&dir.path().join("hono.db"))).await?);
        let direct = store.create_session("Android", None).await?.0.id;
        let paired = store.create_session("iOS", None).await?.0.id;
        assert!(store.register_connect_device(paired, &URL_SAFE_NO_PAD.encode([5; 32]), false, true).await?);
        register(&identity, &store, direct, "fcm", "local-token", None).await.unwrap();
        register(&identity, &store, paired, "apns", &"ab".repeat(32), None).await.unwrap();
        let targets = candidates(&store, identity.server_id).await?;
        assert_eq!(targets.len(), 2);
        let old = ConversationActivity {
            id: Uuid::new_v4(),
            revision: 1,
            state: ConversationState::Running,
            ..Default::default()
        };
        let activity = ConversationActivity { revision: 2, state: ConversationState::Waiting, ..old };
        let event = ActivityEvent::Changed {
            activity,
            notify: Some(ActivityNotification::Waiting),
            elapsed_ms: None,
        };
        let change = super::super::dispatch::Change {
            previous: Some(&old),
            event: &event,
            issued_at: now(),
            expires_at: now() + 60,
        };
        change
            .dispatch_subscriptions(
                &store,
                &identity,
                identity.delivery_protector().unwrap(),
                &targets,
                |_| Some(activity),
            )
            .await;
        store.delete_session(direct).await?;
        disable(&store, paired).await.unwrap();
        cleanup(&store, &identity).await?;
        let count: i64 =
            sqlx::query_scalar("SELECT count(*) FROM push_targets").fetch_one(&store.db.pool).await?;
        assert_eq!(count, 0);
        store.db.pool.close().await;
        child.stdin.take().unwrap().write_all(b"verify").await?;
        assert!(timeout(Duration::from_secs(8), child.wait()).await??.success());
        Ok(())
    }
}
