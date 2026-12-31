//! Connect attaches to ordinary sessions. Pass authenticated session IDs and the
//! SHA-256 fingerprint of the TLS-proven client certificate, never a body field.
//! Only approval takes the expected fingerprint from the approver's review.

pub(crate) mod delivery;
mod management;
mod remote;
use management::DeviceListing;
pub(crate) mod settings;

use anyhow::Result;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use rand::{RngCore, rngs::OsRng};
use sqlx::{Row, any::AnyRow};
use unum_proto::connect::connect_device_name;
use uuid::Uuid;

use super::{Session, Store, now, sha256};

pub(crate) struct ConnectDevice {
    pub session: Uuid,
    pub name: String,
    pub fingerprint: String,
    pub push: bool,
    pub remote: bool,
}

// Creation only. Deliberately no Debug or serialization.
pub(crate) struct IssuedInvite {
    pub id: Uuid,
    pub secret: String,
    pub expires_at: u64,
}

pub(crate) struct ConnectInvite {
    pub id: Uuid,
    pub expires_at: u64,
    pub push: bool,
    pub remote: bool,
    pub name: Option<String>,
    pub fingerprint: Option<String>,
    pub approved: bool,
}

fn valid_digest(s: &str) -> bool {
    s.len() == 43 && URL_SAFE_NO_PAD.decode(s).is_ok_and(|bytes| bytes.len() == 32)
}

fn random_bytes() -> [u8; 32] {
    let mut bytes = [0; 32];
    OsRng.fill_bytes(&mut bytes);
    bytes
}

fn device(row: AnyRow) -> Result<ConnectDevice> {
    Ok(ConnectDevice {
        session: row.try_get::<String, _>("session_id")?.parse()?,
        name: row.try_get("name")?,
        fingerprint: row.try_get("fingerprint")?,
        push: row.try_get::<i64, _>("push")? != 0,
        remote: row.try_get::<i64, _>("remote")? != 0,
    })
}

macro_rules! devices_sql {
    () => {
        "SELECT d.*, s.name, s.created_at, s.last_seen FROM connect_devices d
    JOIN sessions s ON s.id=d.session_id AND s.owner_id=d.owner_id
    JOIN accounts a ON a.id=s.owner_id AND a.status='active' WHERE d.owner_id=$1"
    };
}

macro_rules! live_invite_sql {
    () => {
        "EXISTS (SELECT 1 FROM sessions s JOIN accounts a ON a.id=s.owner_id
    WHERE s.id=connect_invites.approver_id AND s.owner_id=connect_invites.owner_id AND a.status='active')"
    };
}

impl Store {
    /// Registration cannot replace a binding, or change an approved grant by replaying it.
    #[cfg(test)]
    pub(crate) async fn register_connect_device(
        &self,
        session: Uuid,
        fingerprint: &str,
        push: bool,
        remote: bool,
    ) -> Result<bool> {
        if !valid_digest(fingerprint) {
            return Ok(false);
        }
        let result = sqlx::query(
            "INSERT INTO connect_devices(owner_id,session_id,fingerprint,push,remote,platform)
            SELECT s.owner_id,s.id,$1,$2,$3,
                CASE s.name WHEN 'Android' THEN 'android' WHEN 'iOS' THEN 'ios' END FROM sessions s JOIN accounts a ON a.id=s.owner_id
            WHERE s.owner_id=$4 AND s.id=$5 AND a.status='active' ON CONFLICT DO NOTHING",
        )
        .bind(fingerprint)
        .bind(i64::from(push))
        .bind(i64::from(remote))
        .bind(self.db.owner.to_string())
        .bind(session.to_string())
        .execute(&self.db.pool)
        .await?;
        Ok(result.rows_affected() == 1)
    }

    pub(crate) async fn connect_devices(&self, actor: Uuid) -> Result<Vec<DeviceListing>> {
        sqlx::query(concat!(
            devices_sql!(),
            " AND EXISTS (SELECT 1 FROM sessions actor
            WHERE actor.id=$2 AND actor.owner_id=d.owner_id) ORDER BY s.created_at,s.id"
        ))
        .bind(self.db.owner.to_string())
        .bind(actor.to_string())
        .fetch_all(&self.db.pool)
        .await?
        .into_iter()
        .map(DeviceListing::from_row)
        .collect()
    }

    pub(crate) async fn connect_device(
        &self,
        session: Uuid,
        fingerprint: &str,
    ) -> Result<Option<ConnectDevice>> {
        sqlx::query(concat!(devices_sql!(), " AND d.session_id=$2 AND d.fingerprint=$3"))
            .bind(self.db.owner.to_string())
            .bind(session.to_string())
            .bind(fingerprint)
            .fetch_optional(&self.db.pool)
            .await?
            .map(device)
            .transpose()
    }

    #[cfg(test)]
    pub(crate) async fn set_connect_permissions(
        &self,
        actor: Uuid,
        session: Uuid,
        push: bool,
        remote: bool,
    ) -> Result<bool> {
        let result = sqlx::query(
            "UPDATE connect_devices SET push=$1,remote=$2
            WHERE owner_id=$3 AND session_id=$4 AND EXISTS (
                SELECT 1 FROM sessions s JOIN accounts a ON a.id=s.owner_id
                WHERE s.owner_id=connect_devices.owner_id AND s.id=$5 AND a.status='active')",
        )
        .bind(i64::from(push))
        .bind(i64::from(remote))
        .bind(self.db.owner.to_string())
        .bind(session.to_string())
        .bind(actor.to_string())
        .execute(&self.db.pool)
        .await?;
        if result.rows_affected() == 0 {
            return Ok(false);
        }
        self.revocations.send_replace(());
        Ok(true)
    }

    /// Delete the bearer too, but never accept an unrelated non-Connect session as a target.
    pub(crate) async fn revoke_connect_device(&self, actor: Uuid, session: Uuid) -> Result<bool> {
        let result = sqlx::query("DELETE FROM sessions WHERE owner_id=$1 AND id=$2 AND EXISTS (
            SELECT 1 FROM connect_devices d JOIN accounts a ON a.id=d.owner_id
            JOIN sessions actor ON actor.owner_id=a.id
            WHERE d.owner_id=sessions.owner_id AND d.session_id=sessions.id AND actor.id=$3 AND a.status='active')")
            .bind(self.db.owner.to_string()).bind(session.to_string()).bind(actor.to_string())
            .execute(&self.db.pool).await?;
        if result.rows_affected() == 0 {
            return Ok(false);
        }
        self.sessions_revoked();
        Ok(true)
    }

    /// Expiry is exclusive, in Unix seconds. Every transition checks it independently of GC.
    pub(crate) async fn issue_connect_invite(
        &self,
        approver: Uuid,
        expires_at: u64,
        push: bool,
        remote: bool,
    ) -> Result<Option<IssuedInvite>> {
        if expires_at <= now() || expires_at > i64::MAX as u64 {
            return Ok(None);
        }
        let id = Uuid::new_v4();
        let secret = URL_SAFE_NO_PAD.encode(random_bytes());
        let mut tx = self.db.pool.begin().await?;
        sqlx::query("DELETE FROM connect_invites WHERE expires_at <= $1")
            .bind(now() as i64)
            .execute(&mut *tx)
            .await?;
        let result = sqlx::query(
            "INSERT INTO connect_invites(id,secret_hash,expires_at,push,remote,owner_id,approver_id)
            SELECT $1,$2,$3,$4,$5,s.owner_id,s.id FROM sessions s JOIN accounts a ON a.id=s.owner_id
            WHERE s.owner_id=$6 AND s.id=$7 AND a.status='active'",
        )
        .bind(id.to_string())
        .bind(sha256(&secret))
        .bind(expires_at as i64)
        .bind(i64::from(push))
        .bind(i64::from(remote))
        .bind(self.db.owner.to_string())
        .bind(approver.to_string())
        .execute(&mut *tx)
        .await?;
        if result.rows_affected() == 0 || expires_at <= now() {
            return Ok(None);
        }
        tx.commit().await?;
        Ok(Some(IssuedInvite { id, secret, expires_at }))
    }

    pub(crate) async fn connect_invite(&self, approver: Uuid, id: Uuid) -> Result<Option<ConnectInvite>> {
        let row = sqlx::query(concat!(
            "SELECT expires_at,push,remote,name,fingerprint,approved FROM connect_invites
            WHERE owner_id=$1 AND approver_id=$2 AND id=$3 AND expires_at>$4 AND ",
            live_invite_sql!()
        ))
        .bind(self.db.owner.to_string())
        .bind(approver.to_string())
        .bind(id.to_string())
        .bind(now() as i64)
        .fetch_optional(&self.db.pool)
        .await?;
        row.map(|r| {
            Ok(ConnectInvite {
                id,
                expires_at: r.try_get::<i64, _>("expires_at")? as u64,
                push: r.try_get::<i64, _>("push")? != 0,
                remote: r.try_get::<i64, _>("remote")? != 0,
                name: r.try_get("name")?,
                fingerprint: r.try_get("fingerprint")?,
                approved: r.try_get::<i64, _>("approved")? != 0,
            })
        })
        .transpose()
    }

    /// Pre-login: the invitation, not the caller, supplies the owner and grants.
    pub(crate) async fn claim_connect_invite(
        &self,
        id: Uuid,
        secret: &str,
        name: &str,
        fingerprint: &str,
    ) -> Result<bool> {
        let Some(name) = connect_device_name(name) else { return Ok(false) };
        if !valid_digest(fingerprint) || !valid_digest(secret) {
            return Ok(false);
        }
        let result = sqlx::query(concat!(
            "UPDATE connect_invites SET name=$1,fingerprint=$2
            WHERE id=$3 AND secret_hash=$4 AND expires_at>$5 AND fingerprint IS NULL AND ",
            live_invite_sql!()
        ))
        .bind(name)
        .bind(fingerprint)
        .bind(id.to_string())
        .bind(sha256(secret))
        .bind(now() as i64)
        .execute(&self.db.pool)
        .await?;
        Ok(result.rows_affected() == 1)
    }

    /// Pre-login, after claim only. No owner or grants leave the store. This
    /// snapshot never authorizes issuance; consume rechecks inside its transaction.
    pub(crate) async fn connect_claim_status(
        &self,
        id: Uuid,
        secret: &str,
        fingerprint: &str,
    ) -> Result<Option<(u64, bool)>> {
        let row = sqlx::query(concat!(
            "SELECT expires_at,approved FROM connect_invites WHERE id=$1 AND secret_hash=$2
            AND fingerprint=$3 AND expires_at>$4 AND ",
            live_invite_sql!()
        ))
        .bind(id.to_string())
        .bind(sha256(secret))
        .bind(fingerprint)
        .bind(now() as i64)
        .fetch_optional(&self.db.pool)
        .await?;
        row.map(|r| Ok((r.try_get::<i64, _>("expires_at")? as u64, r.try_get::<i64, _>("approved")? != 0)))
            .transpose()
    }

    pub(crate) async fn approve_connect_invite(
        &self,
        approver: Uuid,
        id: Uuid,
        fingerprint: &str,
    ) -> Result<bool> {
        let result = sqlx::query(concat!(
            "UPDATE connect_invites SET approved=1 WHERE owner_id=$1
            AND approver_id=$2 AND id=$3 AND fingerprint=$4 AND approved=0 AND expires_at>$5 AND ",
            live_invite_sql!()
        ))
        .bind(self.db.owner.to_string())
        .bind(approver.to_string())
        .bind(id.to_string())
        .bind(fingerprint)
        .bind(now() as i64)
        .execute(&self.db.pool)
        .await?;
        Ok(result.rows_affected() == 1)
    }

    pub(crate) async fn cancel_connect_invite(&self, approver: Uuid, id: Uuid) -> Result<bool> {
        Ok(self.take_connect_invite(approver, id).await?.is_some())
    }

    pub(crate) async fn take_connect_invite(&self, approver: Uuid, id: Uuid) -> Result<Option<bool>> {
        let result = sqlx::query(concat!(
            "DELETE FROM connect_invites WHERE owner_id=$1
            AND approver_id=$2 AND id=$3 AND expires_at>$4 AND ",
            live_invite_sql!(),
            " RETURNING remote"
        ))
        .bind(self.db.owner.to_string())
        .bind(approver.to_string())
        .bind(id.to_string())
        .bind(now() as i64)
        .fetch_optional(&self.db.pool)
        .await?;
        result.map(|r| Ok(r.try_get::<i64, _>("remote")? != 0)).transpose()
    }

    /// Pre-login. Delete and mint in one transaction: a failed insert must not
    /// burn the invite or leave a usable bearer without its certificate binding.
    pub(crate) async fn consume_connect_invite(
        &self,
        id: Uuid,
        secret: &str,
        fingerprint: &str,
    ) -> Result<Option<(Session, String)>> {
        if !valid_digest(secret) || !valid_digest(fingerprint) {
            return Ok(None);
        }
        let mut tx = self.db.pool.begin().await?;
        let Some(invite) = sqlx::query(
            "DELETE FROM connect_invites WHERE id=$1 AND secret_hash=$2
            AND fingerprint=$3 AND approved=1 AND expires_at>$4
            RETURNING owner_id,approver_id,name,push,remote,expires_at",
        )
        .bind(id.to_string())
        .bind(sha256(secret))
        .bind(fingerprint)
        .bind(now() as i64)
        .fetch_optional(&mut *tx)
        .await?
        else {
            return Ok(None);
        };
        let owner: String = invite.try_get("owner_id")?;
        // SQLite already holds the writer lock. On PostgreSQL serialize with
        // logout and account disable until the new session has been committed.

        let Some(approver) = sqlx::query(if self.db.sqlite {
            "SELECT s.identity_hash FROM accounts a JOIN sessions s ON s.owner_id=a.id
            WHERE a.id=$1 AND s.id=$2 AND a.status='active'"
        } else {
            concat!(
                "SELECT s.identity_hash FROM accounts a JOIN sessions s ON s.owner_id=a.id
            WHERE a.id=$1 AND s.id=$2 AND a.status='active'",
                " FOR SHARE"
            )
        })
        .bind(&owner)
        .bind(invite.try_get::<String, _>("approver_id")?)
        .fetch_optional(&mut *tx)
        .await?
        else {
            return Ok(None);
        };
        let token = hex::encode(random_bytes());
        let created_at = now();
        let session = Session {
            owner: owner.parse()?,
            id: Uuid::new_v4(),
            name: invite.try_get("name")?,
            token_hash: sha256(&token),
            created_at,
            last_seen: created_at,
            identity_hash: approver.try_get("identity_hash")?,
        };
        sqlx::query(
            "INSERT INTO sessions(id,owner_id,name,token_hash,created_at,last_seen,identity_hash)
            VALUES ($1,$2,$3,$4,$5,$6,$7)",
        )
        .bind(session.id.to_string())
        .bind(&owner)
        .bind(&session.name)
        .bind(&session.token_hash)
        .bind(created_at as i64)
        .bind(created_at as i64)
        .bind(&session.identity_hash)
        .execute(&mut *tx)
        .await?;
        let bound = sqlx::query(
            "INSERT INTO connect_devices(owner_id,session_id,fingerprint,push,remote,platform)
            VALUES ($1,$2,$3,$4,$5,CASE WHEN CAST($6 AS TEXT) = 'Android' OR CAST($6 AS TEXT) LIKE '% · Android' THEN 'android' WHEN CAST($6 AS TEXT) = 'iOS' OR CAST($6 AS TEXT) LIKE '% · iOS' THEN 'ios' END) ON CONFLICT DO NOTHING",
        )
        .bind(&owner)
        .bind(session.id.to_string())
        .bind(fingerprint)
        .bind(invite.try_get::<i64, _>("push")?)
        .bind(invite.try_get::<i64, _>("remote")?)
        .bind(&session.name)
        .execute(&mut *tx)
        .await?;
        if bound.rows_affected() == 0 || invite.try_get::<i64, _>("expires_at")? <= now() as i64 {
            return Ok(None);
        }
        tx.commit().await?;
        self.db.scoped(session.owner).changed("sessions");
        Ok(Some((session, token)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::Db;

    async fn fixture() -> Result<(tempfile::TempDir, Store, Uuid)> {
        let dir = tempfile::tempdir()?;
        let db = Db::connect(&unum_proto::sqlite::url(&dir.path().join("connect.db"))).await?;
        let store = Store::new(db);
        let (approver, _) = store.create_session("desktop", Some(sha256("test identity"))).await?;
        Ok((dir, store, approver.id))
    }

    async fn approved(store: &Store, actor: Uuid, fp: &str) -> Result<IssuedInvite> {
        let invite = store.issue_connect_invite(actor, now() + 120, true, false).await?.unwrap();
        assert!(store.claim_connect_invite(invite.id, &invite.secret, "phone", fp).await?);
        assert!(store.approve_connect_invite(actor, invite.id, fp).await?);
        Ok(invite)
    }

    #[tokio::test]
    async fn exact_approval_and_atomic_redemption() -> Result<()> {
        let (_dir, store, actor) = fixture().await?;
        let other = store.create_session("second", None).await?.0.id;
        let fp = URL_SAFE_NO_PAD.encode([1; 32]);
        let wrong = URL_SAFE_NO_PAD.encode([2; 32]);
        let expiry = now() + 120;
        let IssuedInvite { id, secret, expires_at } =
            store.issue_connect_invite(actor, expiry, false, true).await?.unwrap();
        assert_eq!(id.get_version_num(), 4);
        assert_eq!(expiry, expires_at);
        assert!(valid_digest(&secret));
        let stored: String =
            sqlx::query_scalar("SELECT secret_hash FROM connect_invites").fetch_one(&store.db.pool).await?;
        assert!(stored == sha256(&secret));
        assert!(!store.approve_connect_invite(actor, id, &fp).await?);
        assert!(!store.claim_connect_invite(id, &wrong, "phone", &fp).await?);
        assert!(!store.claim_connect_invite(id, &secret, "phone", "invalid").await?);
        assert!(store.claim_connect_invite(id, &secret, "Pixel 9 · Android", &fp).await?);
        assert!(!store.claim_connect_invite(id, &secret, "another", &wrong).await?);
        assert!(store.connect_invite(other, id).await?.is_none());
        let pending = store.connect_invite(actor, id).await?.unwrap();
        assert_eq!((pending.id, pending.expires_at), (id, expiry));
        assert_eq!(pending.name.as_deref(), Some("Pixel 9 · Android"));
        assert_eq!(pending.fingerprint.as_ref(), Some(&fp));
        assert!(!pending.approved && !pending.push && pending.remote);
        assert!(!store.cancel_connect_invite(other, id).await?);
        assert!(!store.approve_connect_invite(other, id, &fp).await?);
        assert!(!store.approve_connect_invite(actor, id, &wrong).await?);
        assert!(store.consume_connect_invite(id, &secret, &fp).await?.is_none());
        assert!(store.approve_connect_invite(actor, id, &fp).await?);
        assert!(!store.approve_connect_invite(actor, id, &fp).await?);
        assert!(store.consume_connect_invite(id, &wrong, &fp).await?.is_none());
        assert!(store.consume_connect_invite(id, &secret, &wrong).await?.is_none());
        let (a, b) = tokio::try_join!(
            store.consume_connect_invite(id, &secret, &fp),
            store.consume_connect_invite(id, &secret, &fp)
        )?;
        assert_ne!(a.is_some(), b.is_some());
        let (session, token) = a.or(b).unwrap();
        assert_eq!(store.resolve(&token).await?.unwrap().id, session.id);
        assert_eq!(session.identity_hash, Some(sha256("test identity")));
        let device = store.connect_device(session.id, &fp).await?.unwrap();
        assert!(!device.push && device.remote);
        assert_eq!(
            (device.session, device.name, device.fingerprint),
            (session.id, "Pixel 9 · Android".into(), fp)
        );
        assert_eq!(store.connect_devices(actor).await?[0].platform.as_deref(), Some("android"));
        assert!(store.connect_invite(actor, id).await?.is_none());
        assert_eq!(store.sessions().await.len(), 3);
        Ok(())
    }

    #[tokio::test]
    async fn cancellation_expiry_disable_and_logout_block_consumption() -> Result<()> {
        let (_dir, store, actor) = fixture().await?;
        let fp = URL_SAFE_NO_PAD.encode([3; 32]);
        assert!(store.issue_connect_invite(actor, now(), true, true).await?.is_none());
        let i = approved(&store, actor, &fp).await?;
        assert!(store.cancel_connect_invite(actor, i.id).await?);
        assert!(store.consume_connect_invite(i.id, &i.secret, &fp).await?.is_none());
        let i = approved(&store, actor, &fp).await?;
        sqlx::query("UPDATE connect_invites SET expires_at=$1")
            .bind(now() as i64)
            .execute(&store.db.pool)
            .await?;
        assert!(store.connect_invite(actor, i.id).await?.is_none());
        assert!(store.consume_connect_invite(i.id, &i.secret, &fp).await?.is_none());
        let i = approved(&store, actor, &fp).await?;
        sqlx::query("UPDATE accounts SET status='disabled'").execute(&store.db.pool).await?;
        assert!(store.issue_connect_invite(actor, now() + 120, true, true).await?.is_none());
        assert!(store.consume_connect_invite(i.id, &i.secret, &fp).await?.is_none());
        assert!(!store.register_connect_device(actor, &fp, true, true).await?);
        sqlx::query("UPDATE accounts SET status='active'").execute(&store.db.pool).await?;
        assert!(store.delete_session(actor).await?);
        assert!(store.consume_connect_invite(i.id, &i.secret, &fp).await?.is_none());
        assert!(store.sessions().await.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn independent_withdrawals_wake_transports_and_queue_only_their_target() -> Result<()> {
        use delivery::{ConnectDelivery, DeliveryProtector, PushKey};
        use unum_proto::connect::PatchConnectDevice::{Push, Remote};
        for order in 0..3 {
            let (_dir, store, actor) = fixture().await?;
            let (phone, token) = store.create_session("Android", None).await?;
            let id = phone.id;
            let fp = "A".repeat(43);
            let server = Uuid::new_v4();
            let remote = Uuid::new_v4();
            let protector = DeliveryProtector::new(&[1; 32])?;
            let push = ConnectDelivery { device_id: Uuid::new_v4(), push_key: PushKey([2; 32]) };
            assert!(store.register_connect_device(id, &fp, true, true).await?);
            assert!(store.save_connect_remote(id, &fp, server, remote).await?);
            assert!(store.save_connect_delivery(id, &fp, server, &push, &protector).await?);
            let signal = store.revocations.subscribe();
            let withdraw_push = store.patch_connect_device(actor, id, Push(()));
            let withdraw_remote = store.patch_connect_device(actor, id, Remote(()));
            match order {
                0 => {
                    assert!(withdraw_push.await?);
                    assert!(store.connect_remote_active(server, id, remote).await?);
                    assert!(store.pending_connect_remote_revocations(server).await?.is_empty());
                    assert!(withdraw_remote.await?);
                }
                1 => {
                    assert!(withdraw_remote.await?);
                    assert!(store.connect_device(id, &fp).await?.unwrap().push);
                    assert!(store.pending_connect_revocations(server).await?.is_empty());
                    assert!(withdraw_push.await?);
                }
                _ => assert_eq!(tokio::try_join!(withdraw_push, withdraw_remote)?, (true, true)),
            }
            assert!(signal.has_changed()?);
            let blocked: i64 =
                sqlx::query_scalar("SELECT push_blocked FROM connect_devices WHERE session_id=$1")
                    .bind(id.to_string())
                    .fetch_one(&store.db.pool)
                    .await?;
            assert_eq!(blocked, 1);
            assert!(store.authenticate(&token).await?.is_some());
            let list = store.connect_devices(actor).await?;
            assert_eq!(list[0].platform.as_deref(), Some("android"));
            assert!(!list[0].remote && !list[0].push);
            assert!(!store.connect_remote_active(server, id, remote).await?);
            assert_eq!(store.pending_connect_remote_revocations(server).await?, vec![remote]);
            assert_eq!(store.pending_connect_revocations(server).await?, vec![push.device_id]);
        }
        Ok(())
    }

    #[tokio::test]
    async fn owner_binding_permissions_rollback_and_revocation() -> Result<()> {
        let (_dir, store, actor) = fixture().await?;
        let owner = Uuid::new_v4();
        sqlx::query("INSERT INTO accounts(id,email,display_name,role,status) VALUES ($1,'test@example.invalid','Test','user','active')")
            .bind(owner.to_string()).execute(&store.db.pool).await?;
        let other = store.scoped(owner);
        let (phone, token) = other.create_session("phone", None).await?;
        let fp = URL_SAFE_NO_PAD.encode([4; 32]);
        assert!(!store.register_connect_device(phone.id, &fp, false, true).await?);
        assert!(other.register_connect_device(phone.id, &fp, false, true).await?);
        assert!(!other.register_connect_device(phone.id, &fp, true, true).await?);
        assert!(other.connect_device(phone.id, &URL_SAFE_NO_PAD.encode([5; 32])).await?.is_none());
        assert!(store.connect_devices(actor).await?.is_empty());
        assert!(other.connect_devices(actor).await?.is_empty());
        use unum_proto::connect::PatchConnectDevice;
        assert!(!store.patch_connect_device(actor, phone.id, PatchConnectDevice::Remote(())).await?);
        assert!(
            !other.patch_connect_device(actor, phone.id, PatchConnectDevice::Name("foreign".into())).await?
        );
        assert!(!other.set_connect_permissions(actor, phone.id, true, true).await?);
        assert!(other.set_connect_permissions(phone.id, phone.id, true, false).await?);
        let devices = other.connect_devices(phone.id).await?;
        assert_eq!(devices.len(), 1);
        assert!(devices[0].push && !devices[0].remote);
        assert!(!store.revoke_connect_device(actor, phone.id).await?);
        assert!(!store.revoke_connect_device(actor, actor).await?);
        let i = approved(&other, phone.id, &fp).await?;
        assert!(store.connect_invite(phone.id, i.id).await?.is_none());
        assert!(store.consume_connect_invite(i.id, &i.secret, &fp).await?.is_none());
        assert!(other.connect_invite(phone.id, i.id).await?.unwrap().approved);
        assert_eq!(other.sessions().await.len(), 1);
        let next = URL_SAFE_NO_PAD.encode([6; 32]);
        let i = approved(&other, phone.id, &next).await?;
        let (child, _) = store.consume_connect_invite(i.id, &i.secret, &next).await?.unwrap();
        assert_eq!(child.owner, owner);
        assert!(other.revoke_connect_device(child.id, phone.id).await?);
        assert!(store.resolve(&token).await?.is_none());
        assert!(other.connect_device(phone.id, &fp).await?.is_none());
        assert_eq!(other.connect_devices(child.id).await?.len(), 1);
        Ok(())
    }
}
