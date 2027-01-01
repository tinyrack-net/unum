//! Persistent account settings: local password, LLM settings and signed-in
//! devices, stored in the database.

use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, bail};
use argon2::{
    Argon2, PasswordHash, PasswordHasher, PasswordVerifier,
    password_hash::{SaltString, rand_core::OsRng},
};
use rand::Rng;
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use sha2::{Digest, Sha256};
use sqlx::Row;
use unum_proto::client::{ChatSettings, ChatSettingsPatch};
use uuid::Uuid;

use crate::db::Db;

mod agents;
mod capsule_rules;
pub(crate) mod connect;
pub(crate) use agents::{AgentRevisionConflict, named_agent};
mod prompts;
pub(crate) use prompts::PromptRevisionConflict;

const LLM: &str = "llm";
const CHAT_SETTINGS: &str = "chat_settings";
const POLICY: &str = "policy";
const SKILL_ACCESS: &str = "skill_access";
const MCP_ACCESS: &str = "mcp_access";

mod providers;
pub(crate) use providers::{Config, Connections, Endpoint, Provider, preset, presets, valid_model};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Session {
    pub owner: Uuid,
    pub id: Uuid,
    pub name: String,
    token_hash: String,
    pub created_at: u64,
    pub last_seen: u64,
    #[serde(default)]
    pub identity_hash: Option<String>,
}

#[derive(Clone)]
pub struct Store {
    pub(crate) revocations: tokio::sync::watch::Sender<()>,
    pub(crate) db: Db,
    pub llm_lock: std::sync::Arc<tokio::sync::Mutex<()>>,
    pub(crate) subagents: std::sync::Arc<crate::subagents::Coordinator>,
    pub(crate) features_lock: std::sync::Arc<tokio::sync::Mutex<()>>,
}

impl Db {
    pub(crate) async fn policy(&self) -> Result<crate::policy::Policy> {
        Ok(self.get_setting(POLICY).await?.unwrap_or_default())
    }
    async fn get_setting<T: DeserializeOwned>(&self, key: &str) -> Result<Option<T>> {
        let row = sqlx::query("SELECT value FROM settings WHERE owner_id=$1 AND key=$2")
            .bind(self.owner.to_string())
            .bind(key)
            .fetch_optional(&self.pool)
            .await?;
        row.map(|r| serde_json::from_str(&r.get::<String, _>("value")).map_err(Into::into)).transpose()
    }

    async fn put_setting<T: Serialize>(&self, key: &str, value: &T) -> Result<()> {
        let result = sqlx::query(
            "INSERT INTO settings (owner_id, key, value) VALUES ($1, $2, $3) \
             ON CONFLICT (owner_id, key) DO UPDATE SET value = excluded.value WHERE settings.value <> excluded.value",
        )
        .bind(self.owner.to_string())
        .bind(key)
        .bind(serde_json::to_string(value)?)
        .execute(&self.pool)
        .await?;
        if result.rows_affected() > 0 {
            self.changed(match key {
                LLM => "providers",
                CHAT_SETTINGS => CHAT_SETTINGS,
                POLICY => "policy",
                SKILL_ACCESS => "skills",
                MCP_ACCESS => "mcp",
                _ => "settings",
            });
        }
        Ok(())
    }

    pub(crate) async fn chat_settings(&self) -> Result<ChatSettings> {
        Ok(self.get_setting(CHAT_SETTINGS).await?.unwrap_or_default())
    }

    pub(crate) async fn patch_chat_settings(&self, patch: ChatSettingsPatch) -> Result<ChatSettings> {
        // A device updating one selector must not overwrite a concurrent change to the other.
        let _guard = self.chat_settings_lock.lock().await;
        let mut settings = self.chat_settings().await?;
        if let Some(mode) = patch.default_send_mode {
            settings.default_send_mode = mode;
        }
        if let Some(mode) = patch.steering_mode {
            settings.steering_mode = mode;
        }
        if let Some(mode) = patch.follow_up_mode {
            settings.follow_up_mode = mode;
        }
        self.put_setting(CHAT_SETTINGS, &settings).await?;
        Ok(settings)
    }
}

impl Store {
    pub fn new(db: Db) -> Self {
        Self {
            db,
            revocations: tokio::sync::watch::channel(()).0,
            subagents: Default::default(),
            features_lock: Default::default(),
            llm_lock: Default::default(),
        }
    }

    pub fn scoped(&self, owner: Uuid) -> Self {
        Self {
            db: self.db.scoped(owner),
            subagents: std::sync::Arc::new(self.subagents.scoped(owner)),
            ..self.clone()
        }
    }

    async fn password_hash(&self) -> Result<Option<String>> {
        Ok(sqlx::query_scalar("SELECT password_hash FROM accounts WHERE id=$1")
            .bind(self.db.owner.to_string())
            .fetch_one(&self.db.pool)
            .await?)
    }

    async fn get<T: DeserializeOwned>(&self, key: &str) -> Result<Option<T>> {
        self.db.get_setting(key).await
    }

    async fn put<T: Serialize>(&self, key: &str, value: &T) -> Result<()> {
        self.db.put_setting(key, value).await
    }

    pub async fn is_configured(&self) -> Result<bool> {
        Ok(self.db.owner != crate::PRIMARY || self.get::<bool>("setup_completed").await? == Some(true))
    }

    pub async fn apply_auth_policy(&self, password: bool, identity: Option<&str>) -> Result<()> {
        if password
            && self.db.owner == crate::PRIMARY
            && self.is_configured().await?
            && identity.is_none()
            && self.password_hash().await?.is_none()
        {
            let path = std::env::var("CORE_INITIAL_PASSWORD_FILE")
                .context("No local password. For a legacy OIDC administrator use --restore-legacy-oidc-admin with the original issuer; for password-only recovery provide CORE_INITIAL_PASSWORD_FILE.")?;
            let password = std::fs::read_to_string(path)?;
            self.change_password(password.trim_end_matches(['\r', '\n'])).await?;
        }
        let deleted = sqlx::query(
            "DELETE FROM sessions WHERE owner_id=$1 AND ((identity_hash IS NULL AND $2 = 0) \
                     OR (identity_hash IS NOT NULL AND identity_hash <> $3))",
        )
        .bind(self.db.owner.to_string())
        .bind(i32::from(password))
        .bind(identity.unwrap_or(""))
        .execute(&self.db.pool)
        .await?;
        if deleted.rows_affected() > 0 {
            self.sessions_revoked();
        }
        Ok(())
    }

    pub async fn llm(&self) -> Result<Connections> {
        let raw: Option<String> =
            sqlx::query_scalar("SELECT value FROM settings WHERE owner_id=$1 AND key=$2")
                .bind(self.db.owner.to_string())
                .bind(LLM)
                .fetch_optional(&self.db.pool)
                .await?;
        raw.map_or_else(|| Ok(Connections::default()), |raw| Connections::parse(&raw))
    }

    pub async fn set_llm(&self, llm: &Connections) -> Result<()> {
        llm.validate()?;
        self.put(LLM, llm).await
    }

    /// Converts every account's LLM settings to the current version, or none
    /// of them. Run before serving requests.
    pub async fn migrate_llm(&self) -> Result<()> {
        let mut tx = self.db.pool.begin().await?;
        let rows = sqlx::query("SELECT owner_id, value FROM settings WHERE key=$1 ORDER BY owner_id")
            .bind(LLM)
            .fetch_all(&mut *tx)
            .await?;
        for row in rows {
            let (owner, old): (String, String) = (row.try_get("owner_id")?, row.try_get("value")?);
            let Some(new) = Connections::migrate(&old).with_context(|| format!("account {owner}"))? else {
                continue;
            };
            let updated =
                sqlx::query("UPDATE settings SET value=$1 WHERE owner_id=$2 AND key=$3 AND value=$4")
                    .bind(serde_json::to_string(&new)?)
                    .bind(&owner)
                    .bind(LLM)
                    .bind(old)
                    .execute(&mut *tx)
                    .await?;
            anyhow::ensure!(updated.rows_affected() == 1, "LLM settings changed during migration");
        }
        tx.commit().await?;
        Ok(())
    }

    pub async fn policy(&self) -> Result<crate::policy::Policy> {
        self.db.policy().await
    }

    pub async fn features(&self) -> Result<unum_proto::features::FeatureSettings> {
        Ok(self.get("features").await?.unwrap_or_default())
    }
    pub async fn set_features(&self, settings: &unum_proto::features::FeatureSettings) -> Result<()> {
        self.put("features", settings).await
    }

    pub async fn skill_access(&self) -> unum_proto::skills::SkillAccess {
        self.get(SKILL_ACCESS)
            .await
            .unwrap_or(Some(unum_proto::skills::SkillAccess::Read))
            .unwrap_or_default()
    }

    pub async fn set_skill_access(&self, access: unum_proto::skills::SkillAccess) -> Result<()> {
        self.put(SKILL_ACCESS, &access).await
    }

    pub async fn mcp_access(&self) -> unum_proto::mcp::McpAccess {
        self.get(MCP_ACCESS).await.unwrap_or(Some(unum_proto::mcp::McpAccess::Use)).unwrap_or_default()
    }

    pub async fn set_mcp_access(&self, access: unum_proto::mcp::McpAccess) -> Result<()> {
        self.put(MCP_ACCESS, &access).await
    }

    pub async fn set_policy(&self, mut policy: crate::policy::Policy) -> Result<crate::policy::Policy> {
        crate::policy::validate_capsule_rules(&policy.rules)?;
        let mut tx = self.db.pool.begin().await?;
        anyhow::ensure!(
            self.db.lock_policy(&mut tx).await?.revision == policy.revision,
            "Permissions changed. Reopen settings and try again."
        );
        policy.revision = policy.revision.checked_add(1).context("Policy revision exhausted")?;
        self.db.update_locked_setting(&mut tx, POLICY, &policy).await?;
        tx.commit().await?;
        self.db.changed(POLICY);
        Ok(policy)
    }

    /// Completes first-run setup. Fails if setup already happened.
    pub(crate) async fn setup(
        &self,
        email: &str,
        identity: Option<&crate::api::oidc::SetupIdentity>,
        password: Option<&str>,
        llm: &Connections,
        mode: Option<crate::policy::Mode>,
        services: Option<&unum_proto::connect::SetupExternalServices>,
    ) -> Result<()> {
        anyhow::ensure!(self.db.owner == crate::PRIMARY, "only the primary account can run setup");
        llm.validate()?;
        let hash = password.map(hash_password).transpose()?;
        let mut tx = self.db.pool.begin().await?;
        sqlx::query("UPDATE accounts SET email=$1 WHERE id=$2 AND is_primary=1")
            .bind(email.to_ascii_lowercase())
            .bind(self.db.owner.to_string())
            .execute(&mut *tx)
            .await?;
        if let Some(profile) = identity {
            sqlx::query("INSERT INTO oidc_identities(identity_hash,issuer,owner_id) VALUES($1,$2,$3)")
                .bind(&profile.key)
                .bind(&profile.issuer)
                .bind(self.db.owner.to_string())
                .execute(&mut *tx)
                .await?;
            sqlx::query("UPDATE accounts SET display_name=$1 WHERE id=$2")
                .bind(&profile.display_name)
                .bind(self.db.owner.to_string())
                .execute(&mut *tx)
                .await?;
            audit(&mut tx, self.db.owner, self.db.owner, "oidc_setup").await?;
        }
        // The insert fails on an existing key, so two concurrent setups cannot
        // both win.
        let inserted =
            sqlx::query("INSERT INTO settings (owner_id, key, value) VALUES ($1, $2, $3) ON CONFLICT (owner_id, key) DO NOTHING")
                .bind(self.db.owner.to_string()).bind("setup_completed")
                .bind("true")
                .execute(&mut *tx)
                .await?
                .rows_affected();
        if inserted == 0 {
            bail!("this server is already set up");
        }
        sqlx::query(
            "INSERT INTO settings (owner_id, key, value) VALUES ($1, $2, $3) \
             ON CONFLICT (owner_id, key) DO UPDATE SET value = excluded.value",
        )
        .bind(self.db.owner.to_string())
        .bind(LLM)
        .bind(serde_json::to_string(&llm)?)
        .execute(&mut *tx)
        .await?;
        let policy =
            crate::policy::Policy { mode: mode.unwrap_or(crate::policy::Mode::Auto), ..Default::default() };
        sqlx::query("INSERT INTO settings (owner_id,key,value) VALUES ($1,$2,$3) ON CONFLICT (owner_id, key) DO NOTHING")
            .bind(self.db.owner.to_string()).bind(POLICY)
            .bind(serde_json::to_string(&policy)?)
            .execute(&mut *tx)
            .await?;
        if let Some(hash) = hash {
            write_password(&mut tx, self.db.owner, &hash).await?;
        }
        // Consent is committed with the initial administrator. A failed setup
        // or a competing bootstrap attempt cannot publish a partial policy.
        if let Some(c) = services {
            let result=sqlx::query("UPDATE connect_settings SET enabled=$1,origin=$2,policy=$3,revision=1,
                remote_access_enabled=$4,mobile_notifications_enabled=$5 WHERE slot=1 AND revision=0 AND enabled=0 AND origin IS NULL")
              .bind(i64::from(c.remote_access_enabled || c.mobile_notifications_enabled))
              .bind(&c.origin).bind(c.policy).bind(i64::from(c.remote_access_enabled)).bind(i64::from(c.mobile_notifications_enabled))
              .execute(&mut *tx).await?;
            anyhow::ensure!(result.rows_affected() == 1, "external settings changed");
        }
        tx.commit().await?;
        for key in ["policy", "providers", "settings"] {
            self.db.changed(key);
        }
        Ok(())
    }

    pub async fn verify_password(&self, password: &str) -> bool {
        let Ok(Some(hash)) = self.password_hash().await else { return false };
        let Ok(parsed) = PasswordHash::new(&hash) else { return false };
        Argon2::default().verify_password(password.as_bytes(), &parsed).is_ok()
    }

    pub async fn change_password(&self, password: &str) -> Result<()> {
        let hash = hash_password(password)?;
        let mut tx = self.db.pool.begin().await?;
        self.cancel_reset(&mut tx).await?;
        write_password(&mut tx, self.db.owner, &hash).await?;
        audit(&mut tx, self.db.owner, self.db.owner, "change_password").await?;
        tx.commit().await?;
        self.db.changed("settings");
        Ok(())
    }

    pub(crate) async fn cancel_reset(&self, tx: &mut sqlx::AnyConnection) -> Result<()> {
        sqlx::query("DELETE FROM password_reset WHERE owner_id=$1")
            .bind(self.db.owner.to_string())
            .execute(tx)
            .await?;
        Ok(())
    }

    pub(crate) async fn issue_reset(&self, actor: Uuid) -> Result<String> {
        anyhow::ensure!(self.password_hash().await?.is_some(), "no local password");
        let code = hex::encode(rand::thread_rng().r#gen::<[u8; 32]>());
        let mut tx = self.db.pool.begin().await?;
        sqlx::query(
            "INSERT INTO password_reset(owner_id, code_hash, expires_at) VALUES ($1, $2, $3) \
             ON CONFLICT (owner_id) DO UPDATE SET code_hash=excluded.code_hash, expires_at=excluded.expires_at",
        )
        .bind(self.db.owner.to_string())
        .bind(sha256(&code))
        .bind(now() as i64 + 15 * 60)
        .execute(&mut *tx)
        .await?;
        audit(&mut tx, actor, self.db.owner, "issue_reset").await?;
        tx.commit().await?;
        Ok(code)
    }

    /// A wrong or expired code never triggers expensive password hashing.
    pub(crate) async fn redeem_reset(&self, code: &str, password: &str) -> Result<Option<Vec<Uuid>>> {
        let mut tx = self.db.pool.begin().await?;
        let consumed =
            sqlx::query("DELETE FROM password_reset WHERE code_hash=$1 AND expires_at > $2 AND owner_id=$3 AND EXISTS (SELECT 1 FROM accounts WHERE id=$3 AND password_hash IS NOT NULL AND status='active')")
                .bind(sha256(code))
                .bind(now() as i64)
                .bind(self.db.owner.to_string())
                .execute(&mut *tx)
                .await?;
        if consumed.rows_affected() == 0 {
            return Ok(None);
        }
        write_password(&mut tx, self.db.owner, &hash_password(password)?).await?;
        let sessions = self.delete_sessions(&mut tx).await?;
        audit(&mut tx, self.db.owner, self.db.owner, "reset_password").await?;
        tx.commit().await?;
        self.db.changed("settings");
        self.sessions_revoked();
        Ok(Some(sessions))
    }

    pub(crate) fn sessions_revoked(&self) {
        self.revocations.send_replace(());
        self.db.changed("sessions");
    }

    pub(crate) async fn delete_sessions(&self, tx: &mut sqlx::AnyConnection) -> Result<Vec<Uuid>> {
        let ids: Vec<String> = sqlx::query_scalar("DELETE FROM sessions WHERE owner_id=$1 RETURNING id")
            .bind(self.db.owner.to_string())
            .fetch_all(tx)
            .await?;
        ids.into_iter().map(|id| Ok(Uuid::parse_str(&id)?)).collect()
    }

    async fn insert_session(&self, s: &Session) -> Result<()> {
        sqlx::query(
            "INSERT INTO sessions (id, name, token_hash, created_at, last_seen, identity_hash, owner_id) VALUES ($1, $2, $3, $4, $5, $6, $7)",
        )
        .bind(s.id.to_string())
        .bind(&s.name)
        .bind(&s.token_hash)
        .bind(s.created_at as i64)
        .bind(s.last_seen as i64)
        .bind(&s.identity_hash).bind(self.db.owner.to_string())
        .execute(&self.db.pool)
        .await?;
        self.db.changed("sessions");
        Ok(())
    }

    /// Creates a device session and returns its bearer token.
    pub async fn create_session(
        &self,
        name: &str,
        identity_hash: Option<String>,
    ) -> Result<(Session, String)> {
        let token = hex::encode(rand::thread_rng().r#gen::<[u8; 32]>());
        let now = now();
        let session = Session {
            owner: self.db.owner,
            id: Uuid::new_v4(),
            name: name.chars().take(80).collect(),
            token_hash: sha256(&token),
            created_at: now,
            last_seen: now,
            identity_hash,
        };
        self.insert_session(&session).await?;
        Ok((session, token))
    }

    pub async fn authenticate(&self, token: &str) -> Result<Option<Session>> {
        self.lookup_session(token, Some(self.db.owner)).await
    }

    pub async fn resolve(&self, token: &str) -> Result<Option<Session>> {
        self.lookup_session(token, None).await
    }

    async fn lookup_session(&self, token: &str, owner: Option<Uuid>) -> Result<Option<Session>> {
        let hash = sha256(token);
        let Some(row) = sqlx::query(
            "SELECT s.* FROM sessions s JOIN accounts a ON s.owner_id=a.id \
             WHERE s.token_hash=$1 AND a.status='active' AND s.owner_id=COALESCE($2,s.owner_id)",
        )
        .bind(&hash)
        .bind(owner.map(|id| id.to_string()))
        .fetch_optional(&self.db.pool)
        .await?
        else {
            return Ok(None);
        };
        let mut session = session_from(&row)?;
        // Only write last_seen occasionally to avoid a write per request.
        let now = now();
        if now.saturating_sub(session.last_seen) > 300 {
            session.last_seen = now;
            let _ = sqlx::query("UPDATE sessions SET last_seen = $1 WHERE id = $2 AND owner_id=$3")
                .bind(now as i64)
                .bind(session.id.to_string())
                .bind(session.owner.to_string())
                .execute(&self.db.pool)
                .await;
        }
        Ok(Some(session))
    }

    pub async fn sessions(&self) -> Vec<Session> {
        let rows = sqlx::query("SELECT * FROM sessions WHERE owner_id=$1 ORDER BY created_at")
            .bind(self.db.owner.to_string())
            .fetch_all(&self.db.pool)
            .await
            .unwrap_or_default();
        rows.iter().filter_map(|r| session_from(r).ok()).collect()
    }

    pub async fn delete_session(&self, id: Uuid) -> Result<bool> {
        let n = sqlx::query("DELETE FROM sessions WHERE id = $1 AND owner_id=$2")
            .bind(id.to_string())
            .bind(self.db.owner.to_string())
            .execute(&self.db.pool)
            .await?
            .rows_affected();
        if n > 0 {
            self.sessions_revoked();
        }
        Ok(n > 0)
    }
}

fn session_from(row: &sqlx::any::AnyRow) -> Result<Session> {
    Ok(Session {
        owner: row.try_get::<String, _>("owner_id")?.parse()?,
        id: row.try_get::<String, _>("id")?.parse()?,
        name: row.try_get("name")?,
        token_hash: row.try_get("token_hash")?,
        created_at: row.try_get::<i64, _>("created_at")? as u64,
        last_seen: row.try_get::<i64, _>("last_seen")? as u64,
        identity_hash: row.try_get("identity_hash")?,
    })
}

async fn write_password(tx: &mut sqlx::AnyConnection, owner: Uuid, hash: &str) -> Result<()> {
    let result = sqlx::query("UPDATE accounts SET password_hash=$1 WHERE id=$2")
        .bind(hash)
        .bind(owner.to_string())
        .execute(tx)
        .await?;
    anyhow::ensure!(result.rows_affected() == 1, "missing account");
    Ok(())
}

pub(crate) async fn audit(
    conn: &mut sqlx::AnyConnection,
    actor: Uuid,
    target: Uuid,
    action: &str,
) -> anyhow::Result<()> {
    sqlx::query(
        "INSERT INTO account_audit(id,occurred_at,actor_id,target_id,action) VALUES ($1,$2,$3,$4,$5)",
    )
    .bind(Uuid::new_v4().to_string())
    .bind(now() as i64)
    .bind(actor.to_string())
    .bind(target.to_string())
    .bind(action)
    .execute(conn)
    .await?;
    Ok(())
}

pub(crate) fn hash_password(password: &str) -> Result<String> {
    if password.chars().count() < 8 {
        bail!("password must be at least 8 characters");
    }
    let salt = SaltString::generate(&mut OsRng);
    Argon2::default()
        .hash_password(password.as_bytes(), &salt)
        .map(|h| h.to_string())
        .map_err(|e| anyhow::anyhow!("hash password: {e}"))
}

fn sha256(s: &str) -> String {
    hex::encode(Sha256::digest(s.as_bytes()))
}

pub(crate) fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// Short human-typable code printed to the logs on first run.
pub fn new_setup_code() -> String {
    const ALPHABET: &[u8] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
    let mut rng = rand::thread_rng();
    let code: String = (0..8).map(|_| ALPHABET[rng.gen_range(0..ALPHABET.len())] as char).collect();
    format!("{}-{}", &code[..4], &code[4..])
}

/// A short content digest the agent echoes back to edit the instructions.
pub fn instructions_revision(content: &str) -> String {
    use sha2::{Digest, Sha256};
    hex::encode(Sha256::digest(content.as_bytes()))[..16].to_owned()
}

#[cfg(test)]
#[tokio::test]
async fn chat_modes_survive_concurrent_device_changes_and_restart() -> Result<()> {
    use unum_proto::client::{
        QueueMode::{All, OneAtATime},
        SendMode,
    };
    let dir = tempfile::tempdir()?;
    let url = unum_test_db::for_path(&dir.path().join("chat.db")).await?;
    let db = Db::connect(&url).await?;
    assert_eq!(
        db.chat_settings().await?,
        ChatSettings { default_send_mode: SendMode::Steer, steering_mode: All, follow_up_mode: OneAtATime }
    );
    let peer = db.clone();
    let (a, b) = tokio::try_join!(
        db.patch_chat_settings(ChatSettingsPatch {
            default_send_mode: Some(SendMode::FollowUp),
            steering_mode: Some(OneAtATime),
            ..Default::default()
        }),
        peer.patch_chat_settings(ChatSettingsPatch { follow_up_mode: Some(All), ..Default::default() }),
    )?;
    assert_eq!(a.steering_mode, OneAtATime);
    assert_eq!(b.follow_up_mode, All);
    db.patch_chat_settings(ChatSettingsPatch {
        default_send_mode: Some(SendMode::Interrupt),
        ..Default::default()
    })
    .await?;
    db.pool.close().await;
    let reopened = Db::connect(&url).await?;
    assert_eq!(
        reopened.chat_settings().await?,
        ChatSettings {
            default_send_mode: SendMode::Interrupt,
            steering_mode: OneAtATime,
            follow_up_mode: All
        }
    );
    Ok(())
}

#[cfg(test)]
#[tokio::test]
async fn password_reset_is_single_use_and_revokes_sessions() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let db = Db::connect(&unum_test_db::for_path(&dir.path().join("reset.db")).await?).await?;
    let store = Store::new(db);
    let (session, token) = store.create_session("test", None).await?;
    assert!(store.issue_reset(crate::PRIMARY).await.is_err());
    // Even a code issued by the previous implementation must not add a local password.
    sqlx::query("INSERT INTO password_reset(owner_id,code_hash,expires_at) VALUES ($1,$2,$3)")
        .bind(crate::PRIMARY.to_string())
        .bind(sha256("legacy"))
        .bind(now() as i64 + 60)
        .execute(&store.db.pool)
        .await?;
    assert!(store.redeem_reset("legacy", "new password").await?.is_none());
    assert!(store.password_hash().await?.is_none());
    store.change_password("initial password").await?;
    let expired = store.issue_reset(crate::PRIMARY).await?;
    sqlx::query("UPDATE password_reset SET expires_at=0").execute(&store.db.pool).await?;
    assert!(store.redeem_reset(&expired, "new password").await?.is_none());
    let old = store.issue_reset(crate::PRIMARY).await?;
    let code = store.issue_reset(crate::PRIMARY).await?;
    assert!(store.redeem_reset(&old, "new password").await?.is_none());
    assert!(store.redeem_reset(&code, "short").await.is_err());
    assert!(store.authenticate(&token).await?.is_some());
    assert_eq!(store.redeem_reset(&code, "new password").await?, Some(vec![session.id]));
    assert!(store.authenticate(&token).await?.is_none());
    assert!(store.verify_password("new password").await);
    assert!(store.redeem_reset(&code, "another password").await?.is_none());
    let code = store.issue_reset(crate::PRIMARY).await?;
    store.change_password("other password").await?;
    assert!(store.redeem_reset(&code, "another password").await?.is_none());
    Ok(())
}

#[cfg(test)]
#[tokio::test]
async fn legacy_credentials_and_settings_move_to_primary() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let db = Db::connect_until(&unum_test_db::for_path(&dir.path().join("legacy.db")).await?, 38).await?;
    let hash = hash_password("legacy password")?;
    sqlx::query(
        "INSERT INTO settings(key,value) VALUES ('admin_password_hash',$1),('setup_completed','true')",
    )
    .bind(serde_json::to_string(&hash)?)
    .execute(&db.pool)
    .await?;
    let id = Uuid::new_v4();
    sqlx::query("INSERT INTO sessions(id,name,token_hash,created_at,last_seen) VALUES ($1,'old',$2,1,1)")
        .bind(id.to_string())
        .bind(sha256("legacy token"))
        .execute(&db.pool)
        .await?;
    db.migrate().await?;
    let store = Store::new(db);
    assert!(store.is_configured().await?);
    assert!(store.get::<String>("admin_password_hash").await?.is_none());
    assert!(store.verify_password("legacy password").await);
    let session = store.resolve("legacy token").await?.unwrap();
    assert_eq!((session.owner, session.id), (crate::PRIMARY, id));
    Ok(())
}
