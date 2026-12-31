//! One durable intent per installation, independent of runtime readiness.
use super::{Result, Row, Store, Uuid};

pub(crate) const POLICY: i64 = 1;

#[derive(Debug, PartialEq, Eq, Clone)]
pub(crate) struct ConnectSettings {
    pub remote_access_enabled: bool,
    pub mobile_notifications_enabled: bool,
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

impl Store {
    pub(crate) async fn connect_settings(&self) -> Result<ConnectSettings> {
        let row =
            sqlx::query("SELECT remote_access_enabled,origin,policy,revision,mobile_notifications_enabled FROM connect_settings WHERE slot=1")
                .fetch_one(&self.db.pool)
                .await?;
        Ok(ConnectSettings {
            remote_access_enabled: row.try_get::<i64, _>("remote_access_enabled")? == 1,
            mobile_notifications_enabled: row.try_get::<i64, _>("mobile_notifications_enabled")? == 1,
            origin: row.try_get("origin")?,
            policy: row.try_get("policy")?,
            revision: row.try_get("revision")?,
        })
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
        let result = sqlx::query(
            "UPDATE connect_settings SET enabled=$1,origin=$2,policy=$3,revision=revision+1,
             mobile_notifications_enabled=$7,remote_access_enabled=$8
             WHERE slot=1 AND revision=$4 AND EXISTS (
                 SELECT 1 FROM sessions s JOIN accounts a ON a.id=s.owner_id
                 LEFT JOIN connect_devices d ON d.session_id=s.id
                 WHERE s.owner_id=$5 AND s.id=$6 AND a.status='active' AND a.role='admin'
                 AND d.session_id IS NULL)",
        )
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
        let url = unum_proto::sqlite::url(&dir.path().join("settings.db"));
        let store = Store::new(Db::connect(&url).await?);

        assert_eq!(
            store.connect_settings().await?,
            ConnectSettings {
                mobile_notifications_enabled: false,
                remote_access_enabled: false,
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
                origin: Some(ORIGIN.into()),
                policy: POLICY,
                revision: 2
            }
        );
        Ok(())
    }

    #[tokio::test]
    async fn cas_rechecks_direct_active_admin_even_after_preflight() -> Result<()> {
        let store = Store::new(Db::connect("sqlite::memory:").await?);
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
        let store = Store::new(Db::connect("sqlite::memory:").await?);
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
}
