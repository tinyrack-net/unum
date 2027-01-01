//! One durable intent per installation, independent of runtime readiness.
use super::{Result, Row, Store, Uuid};

pub(crate) const POLICY: i64 = 1;

#[derive(Debug, PartialEq, Eq, Clone)]
pub(crate) struct ConnectSettings {
    pub remote_access_enabled: bool,
    pub mobile_notifications_enabled: bool,
    pub custom_origin: bool,
    pub origin: Option<String>,
    pub policy: i64,
    pub revision: i64,
}

impl ConnectSettings {
    pub(crate) fn enabled_for(&self, origin: &str) -> bool {
        (self.remote_access_enabled || self.mobile_notifications_enabled)
            && self.policy == POLICY
            && self.origin.as_deref() == Some(origin)
    }
}

// Both writes must recheck the live direct administrator in the CAS itself.
macro_rules! direct_admin {
    () => {
        " AND EXISTS (
                 SELECT 1 FROM sessions s JOIN accounts a ON a.id=s.owner_id
                 LEFT JOIN connect_devices d ON d.session_id=s.id
                 WHERE s.owner_id=$5 AND s.id=$6 AND a.status='active' AND a.role='admin'
                 AND d.session_id IS NULL)"
    };
}

impl Store {
    pub(crate) async fn connect_settings(&self) -> Result<ConnectSettings> {
        let row =
            sqlx::query("SELECT remote_access_enabled,custom_origin,origin,policy,revision,mobile_notifications_enabled FROM connect_settings WHERE slot=1")
                .fetch_one(&self.db.pool)
                .await?;
        Ok(ConnectSettings {
            remote_access_enabled: row.try_get::<i64, _>("remote_access_enabled")? == 1,
            mobile_notifications_enabled: row.try_get::<i64, _>("mobile_notifications_enabled")? == 1,
            custom_origin: row.try_get::<i64, _>("custom_origin")? == 1,
            origin: row.try_get("origin")?,
            policy: row.try_get("policy")?,
            revision: row.try_get("revision")?,
        })
    }

    /// The controller holds the lifecycle and enrollment locks across this
    /// transaction and retirement of the old runtime. Never migrate consent.
    pub(crate) async fn change_connect_origin(
        &self,
        revision: i64,
        origin: &str,
        actor: (Uuid, Uuid),
    ) -> Result<bool> {
        if !(0..i64::MAX).contains(&revision)
            || !crate::connect::valid_origin(origin)
            || origin.ends_with('/')
        {
            return Ok(false);
        }
        let mut tx = self.db.pool.begin().await?;
        let result = sqlx::query(concat!(
            "UPDATE connect_settings SET enabled=0,remote_access_enabled=0,mobile_notifications_enabled=0,
             origin=$1,custom_origin=1,policy=$2,revision=$3,origin_revision=$3,
             restore_keys=CASE WHEN EXISTS (SELECT 1 FROM connect_identity WHERE state='ready')
                               THEN 1 ELSE restore_keys END
             WHERE slot=1 AND revision=$4 AND (origin IS NULL OR origin<>$1)",
            direct_admin!()
        ))
        .bind(origin)
        .bind(POLICY)
        .bind(revision + 1)
        .bind(revision)
        .bind(actor.0.to_string())
        .bind(actor.1.to_string())
        .execute(&mut *tx)
        .await?;
        if result.rows_affected() != 1 {
            tx.rollback().await?;
            return Ok(false);
        }

        // Keep paired sessions classified as indirect. The withdrawal triggers
        // remove deliveries and remotes. Direct and staged subscriptions, and
        // outboxes (including orphaned DELETEs), must be forgotten as well.
        for sql in [
            "DELETE FROM connect_invites",
            "UPDATE connect_devices SET remote=0,push=0,push_blocked=1,push_epoch=''",
            "DELETE FROM push_subscriptions",
            "DELETE FROM push_targets",
            "DELETE FROM connect_delivery_targets",
            "DELETE FROM connect_remote_targets",
        ] {
            sqlx::query(sql).execute(&mut *tx).await?;
        }
        // A missing singleton or manual identity is not a fresh installation.
        for sql in [
            "UPDATE connect_registration SET generation='',sealed=$1,origin_revision=$2 WHERE slot=1",
            "UPDATE connect_identity SET state='fresh',sealed=$1,origin_revision=$2
             WHERE slot=1 AND state IN ('fresh','ready')",
        ] {
            let written = sqlx::query(sql).bind(&[] as &[u8]).bind(revision + 1).execute(&mut *tx).await?;
            anyhow::ensure!(written.rows_affected() == 1, "Connect origin transition unavailable");
        }
        tx.commit().await?;
        self.revocations.send_replace(());
        Ok(true)
    }

    /// The controller supplies the configured origin, never a client-selected destination.
    #[cfg(test)]
    pub(crate) async fn save_connect_settings(
        &self,
        enabled: bool,
        revision: i64,
        origin: &str,
        policy: i64,
        actor: (Uuid, Uuid),
    ) -> Result<bool> {
        self.save_connect_mode(enabled, revision, origin, policy, actor, false).await
    }

    pub(crate) async fn save_connect_mode(
        &self,
        remote: bool,
        revision: i64,
        origin: &str,
        policy: i64,
        actor: (Uuid, Uuid),
        mobile_notifications_enabled: bool,
    ) -> Result<bool> {
        let enabled = remote || mobile_notifications_enabled;
        anyhow::ensure!(policy == POLICY && !origin.is_empty(), "invalid Connect consent");
        let mut tx = self.db.pool.begin().await?;
        let result = sqlx::query(concat!(
            "UPDATE connect_settings SET enabled=$1,origin=$2,policy=$3,revision=revision+1,
             mobile_notifications_enabled=$7,remote_access_enabled=$8
             WHERE slot=1 AND revision=$4 AND (origin IS NULL OR origin=$2)",
            direct_admin!()
        ))
        .bind(i64::from(enabled))
        .bind(origin)
        .bind(policy)
        .bind(revision)
        .bind(actor.0.to_string())
        .bind(actor.1.to_string())
        .bind(i64::from(mobile_notifications_enabled))
        .bind(i64::from(remote))
        .execute(&mut *tx)
        .await?;
        let changed = result.rows_affected() == 1;
        if changed && (!remote || !mobile_notifications_enabled) {
            // Includes approved invitations not yet redeemed, across all owners.
            sqlx::query(if !remote {
                "DELETE FROM connect_invites"
            } else {
                "DELETE FROM connect_invites WHERE push=1"
            })
            .execute(&mut *tx)
            .await?;
        }
        tx.commit().await?;
        Ok(changed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{db::Db, store::now};
    const ORIGIN: &str = "https://relay.example.invalid";

    #[tokio::test]
    async fn consent_is_global_durable_and_revision_bound() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let url = unum_test_db::for_path(&dir.path().join("settings.db")).await?;
        let store = Store::new(Db::connect(&url).await?);

        assert_eq!(
            store.connect_settings().await?,
            ConnectSettings {
                mobile_notifications_enabled: false,
                remote_access_enabled: false,
                custom_origin: false,
                origin: None,
                policy: 0,
                revision: 0
            }
        );
        let admin = (store.db.owner, store.create_session("desktop", None).await?.0.id);
        let (a, b) = tokio::join!(
            store.save_connect_settings(true, 0, ORIGIN, POLICY, admin),
            store.save_connect_settings(true, 0, ORIGIN, POLICY, admin)
        );
        assert_ne!(a?, b?);
        store.db.pool.close().await;
        let store = Store::new(Db::connect(&url).await?);
        let mut saved = store.scoped(Uuid::new_v4()).connect_settings().await?;
        assert_eq!(saved.revision, 1);
        assert!(saved.enabled_for(ORIGIN));
        assert!(!saved.enabled_for("https://relay.example.invalid/"));
        saved.policy += 1;
        assert!(!saved.enabled_for(ORIGIN));
        assert!(!store.save_connect_settings(false, 0, ORIGIN, POLICY, admin).await?);
        assert!(store.save_connect_settings(false, 1, ORIGIN, POLICY, admin).await?);
        assert_eq!(
            store.connect_settings().await?,
            ConnectSettings {
                mobile_notifications_enabled: false,
                remote_access_enabled: false,
                custom_origin: false,
                origin: Some(ORIGIN.into()),
                policy: POLICY,
                revision: 2
            }
        );
        Ok(())
    }

    #[tokio::test]
    async fn cas_rechecks_direct_active_admin_even_after_preflight() -> Result<()> {
        let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let id = store.create_session("desktop", None).await?.0.id;
        let save = |owner| store.save_connect_settings(true, 0, ORIGIN, POLICY, (owner, id));
        assert!(!save(Uuid::new_v4()).await?);
        for (role, status) in [("user", "active"), ("admin", "disabled")] {
            sqlx::query("UPDATE accounts SET role=$1,status=$2")
                .bind(role)
                .bind(status)
                .execute(&store.db.pool)
                .await?;
            assert!(!save(store.db.owner).await?);
        }
        sqlx::query("UPDATE accounts SET status='active'").execute(&store.db.pool).await?;
        assert!(store.register_connect_device(id, &"A".repeat(43), true, true).await?);
        assert!(!save(store.db.owner).await?);
        assert!(store.delete_session(id).await?);
        assert!(!save(store.db.owner).await?);
        assert_eq!(store.connect_settings().await?.revision, 0);
        Ok(())
    }

    #[tokio::test]
    async fn disabling_revokes_only_unredeemed_invites_after_cas() -> Result<()> {
        let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let actor = store.create_session("desktop", None).await?.0.id;
        let admin = (store.db.owner, actor);
        assert!(store.save_connect_settings(true, 0, ORIGIN, POLICY, admin).await?);
        let phone = store.create_session("phone", None).await?.0.id;
        assert!(store.register_connect_device(phone, &"A".repeat(43), true, true).await?);
        let invite = store.issue_connect_invite(actor, now() + 120, false, true).await?.unwrap();
        let fp = "E".repeat(43);
        assert!(store.claim_connect_invite(invite.id, &invite.secret, "other", &fp).await?);
        assert!(store.approve_connect_invite(actor, invite.id, &fp).await?);
        assert!(!store.save_connect_settings(false, 0, ORIGIN, POLICY, admin).await?);
        assert!(store.connect_invite(actor, invite.id).await?.unwrap().approved);
        assert!(store.save_connect_settings(false, 1, ORIGIN, POLICY, admin).await?);
        assert!(store.connect_invite(actor, invite.id).await?.is_none());
        assert_eq!(store.connect_devices(actor).await?[0].session, phone);
        Ok(())
    }

    #[tokio::test]
    async fn origin_change_revokes_central_state_without_promoting_paired_sessions() -> Result<()> {
        const NEXT: &str = "https://next.invalid";
        let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let pool = &store.db.pool;
        let admin = (store.db.owner, store.create_session("admin", None).await?.0.id);
        let phone = (store.db.owner, store.create_session("phone", None).await?.0.id);
        assert!(store.save_connect_mode(true, 0, ORIGIN, POLICY, admin, true).await?);
        assert!(store.register_connect_device(phone.1, &"A".repeat(43), true, true).await?);
        let invite = store.issue_connect_invite(admin.1, now() + 120, true, true).await?.unwrap();
        for sql in [
            "UPDATE connect_identity SET state='ready',sealed=decode(repeat('00',64),'hex')",
            "UPDATE connect_registration SET generation='00000000-0000-4000-8000-000000000058',sealed=decode(repeat('00',60),'hex')",
            "INSERT INTO connect_remote_targets SELECT 'old','remote',owner_id FROM connect_devices",
            "INSERT INTO connect_delivery_targets SELECT 'old','push',owner_id FROM connect_devices",
            "INSERT INTO connect_remotes SELECT owner_id,session_id,fingerprint,'old','remote' FROM connect_devices",
            "INSERT INTO connect_deliveries SELECT owner_id,session_id,fingerprint,'old','push',decode(repeat('00',61),'hex') FROM connect_devices",
            "INSERT INTO push_targets SELECT 'old',name,owner_id,0,0 FROM sessions",
            "INSERT INTO push_targets SELECT 'old','orphan',owner_id,0,1 FROM connect_devices",
            "INSERT INTO push_subscriptions SELECT owner_id,id,'old',name,100,0,decode(repeat('00',96),'hex') FROM sessions WHERE name='admin'",
            "INSERT INTO push_subscriptions SELECT owner_id,id,'old',name,100,1,NULL FROM sessions WHERE name='phone'",
        ] {
            sqlx::query(sql).execute(pool).await?;
        }
        assert!(!store.change_connect_origin(1, NEXT, phone).await?);
        assert!(!store.change_connect_origin(0, NEXT, admin).await?);
        assert!(!store.change_connect_origin(1, ORIGIN, admin).await?);
        assert!(!store.change_connect_origin(1, "http://bad.invalid", admin).await?);
        assert!(!store.save_connect_settings(false, 1, NEXT, POLICY, admin).await?);
        assert!(store.connect_settings().await?.enabled_for(ORIGIN));
        assert!(store.connect_invite(admin.1, invite.id).await?.is_some());
        assert!(store.change_connect_origin(1, NEXT, admin).await?);
        let saved = store.connect_settings().await?;
        assert!(saved.custom_origin && !saved.mobile_notifications_enabled && !saved.remote_access_enabled);
        assert_eq!(saved.origin.as_deref(), Some(NEXT));
        assert_eq!(saved.revision, 2);
        for sql in [
            "SELECT count(*) FROM connect_invites",
            "SELECT count(*) FROM connect_remote_targets",
            "SELECT count(*) FROM connect_delivery_targets",
            "SELECT count(*) FROM connect_deliveries",
            "SELECT count(*) FROM connect_remotes",
            "SELECT count(*) FROM push_targets",
            "SELECT count(*) FROM push_subscriptions",
        ] {
            assert_eq!(sqlx::query_scalar::<_, i64>(sql).fetch_one(pool).await?, 0, "{sql}");
        }
        sqlx::query("SELECT 1 FROM connect_devices WHERE push=0 AND remote=0 AND push_blocked=1")
            .fetch_one(pool)
            .await?;
        sqlx::query("SELECT 1 FROM connect_registration WHERE generation='' AND length(sealed)=0")
            .fetch_one(pool)
            .await?;
        sqlx::query("SELECT 1 FROM connect_identity WHERE state='fresh' AND length(sealed)=0")
            .fetch_one(pool)
            .await?;
        assert_eq!(sqlx::query_scalar::<_, i64>("SELECT count(*) FROM sessions").fetch_one(pool).await?, 2);
        assert!(!store.change_connect_origin(2, ORIGIN, phone).await?);
        assert!(store.save_connect_settings(true, 2, NEXT, POLICY, admin).await?);
        assert!(store.connect_settings().await?.custom_origin);
        assert!(store.change_connect_origin(3, ORIGIN, admin).await?);
        sqlx::query("SELECT 1 FROM connect_settings WHERE restore_keys=1").fetch_one(pool).await?;
        Ok(())
    }

    #[tokio::test]
    async fn origin_cas_rolls_back_every_write_when_identity_cannot_rotate() -> Result<()> {
        let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let admin = (store.db.owner, store.create_session("admin", None).await?.0.id);
        let invite = store.issue_connect_invite(admin.1, now() + 120, false, true).await?.unwrap();
        sqlx::query("UPDATE connect_identity SET state='legacy'").execute(&store.db.pool).await?;
        assert!(store.change_connect_origin(0, ORIGIN, admin).await.is_err());
        assert_eq!(store.connect_settings().await?.revision, 0);
        assert!(store.connect_invite(admin.1, invite.id).await?.is_some());
        sqlx::query("SELECT 1 FROM connect_registration WHERE origin_revision=0")
            .fetch_one(&store.db.pool)
            .await?;
        Ok(())
    }
}
