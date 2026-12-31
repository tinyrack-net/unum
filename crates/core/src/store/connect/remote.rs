//! Relay bindings contain only IDs and the TLS-proven device fingerprint.
use super::{Store, valid_digest};
use anyhow::Result;
use sqlx::Row;
use uuid::Uuid;

impl Store {
    /// Insert only. Use a fresh, relay-only central device ID; never a Push ID.
    pub(crate) async fn save_connect_remote(
        &self,
        session: Uuid,
        fingerprint: &str,
        server: Uuid,
        device: Uuid,
    ) -> Result<bool> {
        if session.is_nil() || !valid_digest(fingerprint) || server.is_nil() || device.is_nil() {
            return Ok(false);
        }
        let owner = self.db.owner.to_string();
        let mut tx = self.db.pool.begin().await?;
        // Reserve first to obtain SQLite's writer lock before checking permission.
        let reserved = sqlx::query(
            "INSERT INTO connect_remote_targets(owner_id,server_id,device_id)
            VALUES ($1,$2,$3) ON CONFLICT DO NOTHING",
        )
        .bind(&owner)
        .bind(server.to_string())
        .bind(device.to_string())
        .execute(&mut *tx)
        .await?;
        if reserved.rows_affected() != 1 {
            return Ok(false);
        }
        macro_rules! live_device {
            () => {
                "SELECT d.session_id FROM connect_devices d
            JOIN sessions s ON s.owner_id=d.owner_id AND s.id=d.session_id
            JOIN accounts a ON a.id=s.owner_id AND a.status='active'
            WHERE d.owner_id=$1 AND d.session_id=$2 AND d.fingerprint=$3 AND d.remote=1"
            };
        }
        let live =
            sqlx::query(if self.db.sqlite { live_device!() } else { concat!(live_device!(), " FOR SHARE") })
                .bind(&owner)
                .bind(session.to_string())
                .bind(fingerprint)
                .fetch_optional(&mut *tx)
                .await?;
        if live.is_none() {
            return Ok(false);
        }
        let inserted = sqlx::query(
            "INSERT INTO connect_remotes(owner_id,session_id,fingerprint,server_id,device_id)
            VALUES ($1,$2,$3,$4,$5) ON CONFLICT DO NOTHING",
        )
        .bind(&owner)
        .bind(session.to_string())
        .bind(fingerprint)
        .bind(server.to_string())
        .bind(device.to_string())
        .execute(&mut *tx)
        .await?;
        if inserted.rows_affected() != 1 {
            return Ok(false);
        }
        tx.commit().await?;
        Ok(true)
    }

    /// Server supervisor only: cross-owner inventory (owner, session, device).
    /// Scope the store to the returned owner before checking or activating a session.
    pub(crate) async fn active_connect_remotes(&self, server: Uuid) -> Result<Vec<(Uuid, Uuid, Uuid)>> {
        sqlx::query(
            "SELECT owner_id,session_id,device_id FROM active_connect_remotes
            WHERE server_id=$1 ORDER BY owner_id,session_id",
        )
        .bind(server.to_string())
        .fetch_all(&self.db.pool)
        .await?
        .into_iter()
        .map(|r| {
            Ok((
                r.try_get::<String, _>("owner_id")?.parse()?,
                r.try_get::<String, _>("session_id")?.parse()?,
                r.try_get::<String, _>("device_id")?.parse()?,
            ))
        })
        .collect()
    }

    pub(crate) async fn connect_remote_active(
        &self,
        server: Uuid,
        session: Uuid,
        device: Uuid,
    ) -> Result<bool> {
        Ok(sqlx::query(
            "SELECT 1 FROM active_connect_remotes
            WHERE owner_id=$1 AND server_id=$2 AND session_id=$3 AND device_id=$4",
        )
        .bind(self.db.owner.to_string())
        .bind(server.to_string())
        .bind(session.to_string())
        .bind(device.to_string())
        .fetch_optional(&self.db.pool)
        .await?
        .is_some())
    }

    /// Non-consuming; disabled accounts must still be able to drain revocations.
    pub(crate) async fn pending_connect_remote_revocations(&self, server: Uuid) -> Result<Vec<Uuid>> {
        sqlx::query("SELECT t.device_id FROM connect_remote_targets t WHERE t.owner_id=$1 AND t.server_id=$2
            AND NOT EXISTS (SELECT 1 FROM connect_remotes r WHERE r.server_id=t.server_id AND r.device_id=t.device_id)
            ORDER BY t.device_id")
            .bind(self.db.owner.to_string()).bind(server.to_string()).fetch_all(&self.db.pool).await?
            .into_iter().map(|r| Ok(r.try_get::<String,_>("device_id")?.parse()?)).collect()
    }

    /// Only after central DELETE succeeded or confirmed absence.
    pub(crate) async fn ack_connect_remote_revocation(&self, server: Uuid, device: Uuid) -> Result<bool> {
        let deleted = sqlx::query(
            "DELETE FROM connect_remote_targets WHERE owner_id=$1 AND server_id=$2 AND device_id=$3
            AND NOT EXISTS (SELECT 1 FROM connect_remotes WHERE server_id=$2 AND device_id=$3)",
        )
        .bind(self.db.owner.to_string())
        .bind(server.to_string())
        .bind(device.to_string())
        .execute(&self.db.pool)
        .await?;
        Ok(deleted.rows_affected() == 1)
    }
}
#[cfg(test)]
mod tests {
    use super::super::delivery::{ConnectDelivery, DeliveryProtector, PushKey};
    use super::*;
    use crate::db::Db;

    #[tokio::test]
    async fn remote_only_is_scoped_and_logout_survives_restart() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let url = unum_proto::sqlite::url(&dir.path().join("remote.db"));
        let store = Store::new(Db::connect(&url).await?);
        let id = store.create_session("phone", None).await?.0.id;
        let fp = "A".repeat(43);
        let server = Uuid::new_v4();
        let device = Uuid::new_v4();
        let other = store.scoped(Uuid::new_v4());
        assert!(store.register_connect_device(id, &fp, false, true).await?);
        assert!(!other.save_connect_remote(id, &fp, server, device).await?);
        assert!(!store.save_connect_remote(id, &"E".repeat(43), server, device).await?);
        assert!(store.save_connect_remote(id, &fp, server, device).await?);
        assert!(!store.save_connect_remote(id, &fp, server, Uuid::new_v4()).await?);
        assert!(!other.connect_remote_active(server, id, device).await?);
        assert!(!store.ack_connect_remote_revocation(server, device).await?);
        assert_eq!(store.active_connect_remotes(server).await?, vec![(store.db.owner, id, device)]);
        assert!(store.active_connect_remotes(Uuid::new_v4()).await?.is_empty());
        sqlx::query("UPDATE accounts SET status='disabled'").execute(&store.db.pool).await?;
        assert!(store.active_connect_remotes(server).await?.is_empty());
        assert!(!store.connect_remote_active(server, id, device).await?);
        sqlx::query("UPDATE accounts SET status='active'").execute(&store.db.pool).await?;
        assert!(store.delete_session(id).await?);
        assert!(!store.connect_remote_active(server, id, device).await?);
        assert_eq!(store.pending_connect_remote_revocations(server).await?, vec![device]);
        assert!(other.pending_connect_remote_revocations(server).await?.is_empty());
        assert!(!other.ack_connect_remote_revocation(server, device).await?);
        store.db.pool.close().await;
        let store = Store::new(Db::connect(&url).await?);
        assert_eq!(store.pending_connect_remote_revocations(server).await?, vec![device]);
        assert!(store.ack_connect_remote_revocation(server, device).await?);
        assert!(store.pending_connect_remote_revocations(server).await?.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn independent_push_and_remote_revocation() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let store = Store::new(Db::connect(&unum_proto::sqlite::url(&dir.path().join("both.db"))).await?);
        let actor = store.create_session("desktop", None).await?.0.id;
        let id = store.create_session("phone", None).await?.0.id;
        let fp = "A".repeat(43);
        let server = Uuid::new_v4();
        let device = Uuid::new_v4();
        let protector = DeliveryProtector::new(&[1; 32])?;
        let mut push = ConnectDelivery { device_id: device, push_key: PushKey([2; 32]) };
        assert!(store.register_connect_device(id, &fp, true, true).await?);
        assert!(store.save_connect_remote(id, &fp, server, device).await?);
        assert!(!store.save_connect_delivery(id, &fp, server, &push, &protector).await?);
        push.device_id = Uuid::new_v4();
        assert!(store.save_connect_delivery(id, &fp, server, &push, &protector).await?);
        assert!(store.set_connect_permissions(actor, id, false, true).await?);
        assert!(store.connect_remote_active(server, id, device).await?);
        assert_eq!(store.pending_connect_revocations(server).await?, vec![push.device_id]);
        assert!(store.pending_connect_remote_revocations(server).await?.is_empty());
        assert!(store.set_connect_permissions(actor, id, false, false).await?);
        assert!(!store.save_connect_remote(id, &fp, server, Uuid::new_v4()).await?);
        assert!(store.set_connect_permissions(actor, id, false, true).await?);
        assert!(!store.connect_remote_active(server, id, device).await?);
        assert!(!store.save_connect_remote(id, &fp, server, device).await?);
        assert!(!store.save_connect_remote(id, &fp, server, push.device_id).await?);
        assert_eq!(store.pending_connect_remote_revocations(server).await?, vec![device]);
        Ok(())
    }
}
