use super::{Db, POLICY};
use anyhow::{Context, Result};
use serde::Serialize;
use sqlx::AnyConnection;
use unum_proto::{agents::AgentProfiles, policy::Policy};

impl Db {
    // All global writers must serialize even if this account has no policy yet.
    // The upsert takes a write lock through commit on SQLite and PostgreSQL.
    pub(super) async fn lock_policy(&self, conn: &mut AnyConnection) -> Result<Policy> {
        let raw: String = sqlx::query_scalar(
            "INSERT INTO settings(owner_id,key,value) VALUES($1,$2,$3) \
             ON CONFLICT(owner_id,key) DO UPDATE SET value=settings.value RETURNING value",
        )
        .bind(self.owner.to_string())
        .bind(POLICY)
        .bind(serde_json::to_string(&Policy::default())?)
        .fetch_one(conn)
        .await?;
        Ok(serde_json::from_str(&raw)?)
    }

    pub(super) async fn update_locked_setting(
        &self,
        conn: &mut AnyConnection,
        key: &str,
        value: &impl Serialize,
    ) -> Result<()> {
        sqlx::query("UPDATE settings SET value=$1 WHERE owner_id=$2 AND key=$3")
            .bind(serde_json::to_string(value)?)
            .bind(self.owner.to_string())
            .bind(key)
            .execute(conn)
            .await?;
        Ok(())
    }

    pub(crate) async fn bump_policy(&self, conn: &mut AnyConnection) -> Result<u64> {
        let mut policy = self.lock_policy(conn).await?;
        policy.revision = policy.revision.checked_add(1).context("Policy revision exhausted")?;
        self.update_locked_setting(conn, POLICY, &policy).await?;
        Ok(policy.revision)
    }

    /// Delete inside the capsule transaction. Notify policy and instructions only after commit.
    pub(crate) async fn clear_capsule_rules(&self, conn: &mut AnyConnection, id: &str) -> Result<()> {
        sqlx::query("DELETE FROM settings WHERE owner_id=$1 AND key=$2")
            .bind(self.owner.to_string())
            .bind(crate::runtime::access::key(id))
            .execute(&mut *conn)
            .await?;
        let prefix = format!("capsule__{id}__");
        let keep = |key: &str| {
            !key.starts_with(&prefix)
                && !matches!(
                    key.strip_prefix("capsule:").and_then(|s| s.split_once(':')),
                    Some(("read" | "edit" | "delete" | "run" | "personal" | "credential", target)) if target == id
                )
        };
        // Even a snapshot with no matching rules could be editing a new grant for
        // this incarnation. Fence stale saves before the automation ID can be reused.
        let mut policy = self.lock_policy(conn).await?;
        policy.rules.retain(|key, _| keep(key));
        policy.revision = policy.revision.checked_add(1).context("Policy revision exhausted")?;
        self.update_locked_setting(conn, POLICY, &policy).await?;

        // Follow initialize_agents' migration order. Lock before reading so that
        // a concurrent profile CAS either precedes cleanup or fails as stale.
        for key in ["agents", "agent_profiles"] {
            let raw: Option<String> = sqlx::query_scalar(
                "UPDATE settings SET value=value WHERE owner_id=$1 AND key=$2 RETURNING value",
            )
            .bind(self.owner.to_string())
            .bind(key)
            .fetch_optional(&mut *conn)
            .await?;
            if let Some(raw) = raw {
                let mut profiles: AgentProfiles = serde_json::from_str(&raw)?;
                for agent in &mut profiles.agents {
                    agent.permissions.retain(|key, _| keep(key));
                }
                profiles.revision = profiles.revision.checked_add(1).context("Agent revision exhausted")?;
                self.update_locked_setting(conn, key, &profiles).await?;
            }
        }
        Ok(())
    }
}
