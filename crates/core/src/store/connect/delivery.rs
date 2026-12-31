//! Local persistence only. Never accept a bearer, relay credential or TLS private key.
use anyhow::{Result, anyhow, ensure};
use rand::{RngCore, rngs::OsRng};
use ring::aead::{AES_256_GCM, Aad, LessSafeKey, Nonce, UnboundKey};
use sqlx::Row;
use uuid::Uuid;

use super::{Store, valid_digest};

/// Construct from an independently provisioned, deployment-stable wrapping key.
pub(crate) struct DeliveryProtector(LessSafeKey);

/// Push-only material. Intentionally neither Debug nor serializable.
pub(crate) struct PushKey(pub(crate) [u8; 32]);

pub(crate) struct ConnectDelivery {
    pub(crate) device_id: Uuid,
    pub(crate) push_key: PushKey,
}

const VERSION: u8 = 1;

fn aad(owner: Uuid, session: Uuid, fingerprint: &str, server: Uuid, device: Uuid) -> Aad<Vec<u8>> {
    let mut bytes = b"unum/connect/push-key".to_vec();
    bytes.push(VERSION);
    for id in [server, device, session, owner] {
        bytes.extend_from_slice(id.as_bytes());
    }
    bytes.extend_from_slice(fingerprint.as_bytes());
    Aad::from(bytes)
}

fn protection_error() -> anyhow::Error {
    anyhow!("Connect delivery key protection failed")
}

impl DeliveryProtector {
    pub(crate) fn new(key: &[u8; 32]) -> Result<Self> {
        Ok(Self(LessSafeKey::new(UnboundKey::new(&AES_256_GCM, key).map_err(|_| protection_error())?)))
    }

    pub(crate) fn seal_subscription(&self, binding: &[u8], key: &[u8; 32], ticket: &str) -> Result<Vec<u8>> {
        let mut nonce = [0; 12];
        OsRng.try_fill_bytes(&mut nonce).map_err(|_| protection_error())?;
        let mut blob = vec![VERSION];
        blob.extend_from_slice(&nonce);
        blob.extend_from_slice(key);
        blob.extend_from_slice(ticket.as_bytes());
        let tag = self
            .0
            .seal_in_place_separate_tag(
                Nonce::assume_unique_for_key(nonce),
                Aad::from(binding),
                &mut blob[13..],
            )
            .map_err(|_| protection_error())?;
        blob.extend_from_slice(tag.as_ref());
        Ok(blob)
    }

    pub(crate) fn open_subscription(&self, binding: &[u8], mut blob: Vec<u8>) -> Result<([u8; 32], String)> {
        ensure!(blob.len() > 61 && blob[0] == VERSION, protection_error());
        let nonce = Nonce::try_assume_unique_for_key(&blob[1..13]).map_err(|_| protection_error())?;
        let plain = self
            .0
            .open_in_place(nonce, Aad::from(binding), &mut blob[13..])
            .map_err(|_| protection_error())?;
        let ticket = std::str::from_utf8(&plain[32..]).map_err(|_| protection_error())?;
        Ok((plain[..32].try_into().map_err(|_| protection_error())?, ticket.to_owned()))
    }

    // version | random 96-bit nonce | ciphertext | 128-bit tag
    fn seal(&self, context: Aad<Vec<u8>>, key: &PushKey) -> Result<Vec<u8>> {
        let mut nonce = [0; 12];
        OsRng.try_fill_bytes(&mut nonce).map_err(|_| protection_error())?;
        let mut blob = Vec::with_capacity(61);
        blob.push(VERSION);
        blob.extend_from_slice(&nonce);
        blob.extend_from_slice(&key.0);
        let tag = self
            .0
            .seal_in_place_separate_tag(Nonce::assume_unique_for_key(nonce), context, &mut blob[13..])
            .map_err(|_| protection_error())?;
        blob.extend_from_slice(tag.as_ref());
        Ok(blob)
    }

    fn open(&self, context: Aad<Vec<u8>>, mut blob: Vec<u8>) -> Result<PushKey> {
        ensure!(blob.len() == 61 && blob[0] == VERSION, protection_error());
        let nonce = Nonce::try_assume_unique_for_key(&blob[1..13]).map_err(|_| protection_error())?;
        let plain = self.0.open_in_place(nonce, context, &mut blob[13..]).map_err(|_| protection_error())?;
        Ok(PushKey(plain.try_into().map_err(|_| protection_error())?))
    }
}

macro_rules! live_device {
    () => {
        "
        JOIN sessions s ON s.owner_id=d.owner_id AND s.id=d.session_id
        JOIN accounts a ON a.id=s.owner_id
        WHERE d.owner_id=$1 AND d.session_id=$2 AND d.fingerprint=$3
        AND d.push=1 AND a.status='active'"
    };
}

impl Store {
    /// Insert only. Use authenticated session, proven certificate fingerprint and
    /// fresh central UUID. Never replace a live or pending registration on replay.
    pub(crate) async fn save_connect_delivery(
        &self,
        session: Uuid,
        fingerprint: &str,
        server: Uuid,
        delivery: &ConnectDelivery,
        protector: &DeliveryProtector,
    ) -> Result<bool> {
        if !valid_digest(fingerprint) || server.is_nil() || delivery.device_id.is_nil() {
            return Ok(false);
        }
        let owner = self.db.owner;
        let device = delivery.device_id;
        let mut tx = self.db.pool.begin().await?;
        // Serialize against permission updates, account disable and logout.
        let live = sqlx::query(if self.db.sqlite {
            concat!("SELECT d.session_id FROM connect_devices d", live_device!())
        } else {
            concat!("SELECT d.session_id FROM connect_devices d", live_device!(), " FOR SHARE")
        })
        .bind(owner.to_string())
        .bind(session.to_string())
        .bind(fingerprint)
        .fetch_optional(&mut *tx)
        .await?;
        if live.is_none() {
            return Ok(false);
        }
        let reserved = sqlx::query(
            "INSERT INTO connect_delivery_targets(owner_id,server_id,device_id)
            VALUES ($1,$2,$3) ON CONFLICT DO NOTHING",
        )
        .bind(owner.to_string())
        .bind(server.to_string())
        .bind(device.to_string())
        .execute(&mut *tx)
        .await?;
        if reserved.rows_affected() != 1 {
            return Ok(false);
        }
        let sealed = protector.seal(aad(owner, session, fingerprint, server, device), &delivery.push_key)?;
        let inserted = sqlx::query(
            "INSERT INTO connect_deliveries(owner_id,session_id,fingerprint,server_id,device_id,sealed)
            VALUES ($1,$2,$3,$4,$5,$6) ON CONFLICT DO NOTHING",
        )
        .bind(owner.to_string())
        .bind(session.to_string())
        .bind(fingerprint)
        .bind(server.to_string())
        .bind(device.to_string())
        .bind(sealed)
        .execute(&mut *tx)
        .await?;
        if inserted.rows_affected() != 1 {
            return Ok(false);
        }
        tx.commit().await?;
        Ok(true)
    }

    /// Recheck eligibility on each send; do not cache decrypted material.
    /// None means absent or denied. Authentication failure is an error, never a fallback.
    pub(crate) async fn load_connect_delivery(
        &self,
        session: Uuid,
        fingerprint: &str,
        server: Uuid,
        protector: &DeliveryProtector,
    ) -> Result<Option<ConnectDelivery>> {
        if !valid_digest(fingerprint) || server.is_nil() {
            return Ok(None);
        }
        let owner = self.db.owner;
        let mut tx = self.db.pool.begin().await?;
        macro_rules! read_delivery {
            ($lock:literal) => {
                concat!(
                    "SELECT k.device_id,k.sealed FROM connect_deliveries k JOIN connect_devices d
                     ON k.session_id=d.session_id AND k.owner_id=d.owner_id AND k.fingerprint=d.fingerprint",
                    live_device!(),
                    " AND k.server_id=$4",
                    $lock
                )
            };
        }
        let sql = if self.db.sqlite { read_delivery!("") } else { read_delivery!(" FOR SHARE") };
        let Some(row) = sqlx::query(sql)
            .bind(owner.to_string())
            .bind(session.to_string())
            .bind(fingerprint)
            .bind(server.to_string())
            .fetch_optional(&mut *tx)
            .await?
        else {
            return Ok(None);
        };
        let device_id = row.try_get::<String, _>("device_id")?.parse()?;
        let push_key =
            protector.open(aad(owner, session, fingerprint, server, device_id), row.try_get("sealed")?)?;
        tx.commit().await?;
        Ok(Some(ConnectDelivery { device_id, push_key }))
    }

    /// Owner/server-scoped central device UUIDs. Reads do not consume retries.
    pub(crate) async fn pending_connect_revocations(&self, server: Uuid) -> Result<Vec<Uuid>> {
        sqlx::query("SELECT t.device_id FROM connect_delivery_targets t WHERE t.owner_id=$1 AND t.server_id=$2
            AND NOT EXISTS (SELECT 1 FROM connect_deliveries k WHERE k.server_id=t.server_id AND k.device_id=t.device_id)
            ORDER BY t.device_id")
            .bind(self.db.owner.to_string()).bind(server.to_string()).fetch_all(&self.db.pool).await?
            .into_iter().map(|r| Ok(r.try_get::<String,_>("device_id")?.parse()?)).collect()
    }

    /// Call only after confirmed remote deletion (including already absent).
    pub(crate) async fn ack_connect_revocation(&self, server: Uuid, device: Uuid) -> Result<bool> {
        let result = sqlx::query(
            "DELETE FROM connect_delivery_targets WHERE owner_id=$1 AND server_id=$2 AND device_id=$3
            AND NOT EXISTS (SELECT 1 FROM connect_deliveries WHERE server_id=$2 AND device_id=$3)",
        )
        .bind(self.db.owner.to_string())
        .bind(server.to_string())
        .bind(device.to_string())
        .execute(&self.db.pool)
        .await?;
        Ok(result.rows_affected() == 1)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::Db;
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};

    async fn fixture() -> Result<(tempfile::TempDir, Store, Uuid, String)> {
        let dir = tempfile::tempdir()?;
        let store = Store::new(Db::connect(&unum_proto::sqlite::url(&dir.path().join("delivery.db"))).await?);
        let id = store.create_session("phone", None).await?.0.id;
        let fp = URL_SAFE_NO_PAD.encode([3; 32]);
        assert!(store.register_connect_device(id, &fp, true, false).await?);
        Ok((dir, store, id, fp))
    }

    #[tokio::test]
    async fn protected_round_trip_and_binding() -> Result<()> {
        let (dir, store, id, fp) = fixture().await?;
        let server = Uuid::new_v4();
        let protector = DeliveryProtector::new(&[1; 32])?;
        let delivery = ConnectDelivery { device_id: Uuid::new_v4(), push_key: PushKey([2; 32]) };
        let other = store.scoped(Uuid::new_v4());
        let wrong = URL_SAFE_NO_PAD.encode([4; 32]);
        assert!(!other.save_connect_delivery(id, &fp, server, &delivery, &protector).await?);
        assert!(!store.save_connect_delivery(id, &wrong, server, &delivery, &protector).await?);
        assert!(store.save_connect_delivery(id, &fp, server, &delivery, &protector).await?);
        assert!(!store.save_connect_delivery(id, &fp, server, &delivery, &protector).await?);
        assert!(other.load_connect_delivery(id, &fp, server, &protector).await?.is_none());
        assert!(store.load_connect_delivery(id, &wrong, server, &protector).await?.is_none());
        assert!(store.load_connect_delivery(id, &fp, Uuid::new_v4(), &protector).await?.is_none());
        store.db.pool.close().await;
        let store = Store::new(Db::connect(&unum_proto::sqlite::url(&dir.path().join("delivery.db"))).await?);
        let restored =
            store.load_connect_delivery(id, &fp, server, &DeliveryProtector::new(&[1; 32])?).await?.unwrap();
        assert_eq!(restored.device_id, delivery.device_id);
        assert!(restored.push_key.0 == delivery.push_key.0);
        assert!(
            store.load_connect_delivery(id, &fp, server, &DeliveryProtector::new(&[5; 32])?).await.is_err()
        );
        let mut blob: Vec<u8> = sqlx::query("SELECT sealed FROM connect_deliveries")
            .fetch_one(&store.db.pool)
            .await?
            .try_get("sealed")?;
        assert!(!blob.windows(32).any(|w| w == delivery.push_key.0 || w == [1; 32]));
        let owner = store.db.owner;
        let device = delivery.device_id;
        let x = Uuid::new_v4();
        for context in [
            aad(x, id, &fp, server, device),
            aad(owner, x, &fp, server, device),
            aad(owner, id, &wrong, server, device),
            aad(owner, id, &fp, x, device),
            aad(owner, id, &fp, server, x),
        ] {
            assert!(protector.open(context, blob.clone()).is_err());
        }
        for offset in [0, 1, 13, 60] {
            blob[offset] ^= 1;
            sqlx::query("UPDATE connect_deliveries SET sealed=$1")
                .bind(blob.clone())
                .execute(&store.db.pool)
                .await?;
            assert!(store.load_connect_delivery(id, &fp, server, &protector).await.is_err());
            blob[offset] ^= 1;
        }
        Ok(())
    }

    #[tokio::test]
    async fn permission_and_logout_leave_only_retry_targets() -> Result<()> {
        let (_dir, store, id, fp) = fixture().await?;
        let actor = store.create_session("desktop", None).await?.0.id;
        let server = Uuid::new_v4();
        let protector = DeliveryProtector::new(&[6; 32])?;
        for logout in [false, true] {
            let device = Uuid::new_v4();
            let delivery = ConnectDelivery { device_id: device, push_key: PushKey([7; 32]) };
            assert!(store.save_connect_delivery(id, &fp, server, &delivery, &protector).await?);
            assert!(!store.ack_connect_revocation(server, device).await?);
            if logout {
                assert!(store.delete_session(id).await?);
            } else {
                assert!(store.set_connect_permissions(actor, id, false, true).await?);
            }
            assert!(store.load_connect_delivery(id, &fp, server, &protector).await?.is_none());
            assert!(
                sqlx::query("SELECT 1 FROM connect_deliveries")
                    .fetch_optional(&store.db.pool)
                    .await?
                    .is_none()
            );
            let fresh = ConnectDelivery { device_id: Uuid::new_v4(), push_key: PushKey([8; 32]) };
            assert!(!store.save_connect_delivery(id, &fp, server, &fresh, &protector).await?);
            if !logout {
                assert!(store.set_connect_permissions(actor, id, true, false).await?);
                assert!(store.load_connect_delivery(id, &fp, server, &protector).await?.is_none());
                assert!(!store.save_connect_delivery(id, &fp, server, &delivery, &protector).await?);
            }
            let other = store.scoped(Uuid::new_v4());
            assert!(other.pending_connect_revocations(server).await?.is_empty());
            assert!(!other.ack_connect_revocation(server, device).await?);
            assert!(store.pending_connect_revocations(Uuid::new_v4()).await?.is_empty());
            for _ in 0..2 {
                assert_eq!(store.pending_connect_revocations(server).await?, vec![device]);
            }
            assert!(store.ack_connect_revocation(server, device).await?);
            assert!(!store.ack_connect_revocation(server, device).await?);
            assert!(store.pending_connect_revocations(server).await?.is_empty());
        }
        Ok(())
    }
}
