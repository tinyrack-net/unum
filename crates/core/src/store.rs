//! Persistent server settings: admin password, LLM settings and signed-in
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
use unum_proto::client::TurnModel;
use uuid::Uuid;

use crate::db::Db;

const ADMIN_PASSWORD: &str = "admin_password_hash";
const LLM: &str = "llm";
const POLICY: &str = "policy";
const SKILL_ACCESS: &str = "skill_access";
const MCP_ACCESS: &str = "mcp_access";

#[derive(Clone, Serialize, Deserialize)]
pub struct Provider {
    pub id: Uuid,
    pub name: String,
    pub preset: String,
    pub base_url: String,
    pub model: String,
    pub credential: Option<Uuid>,
    pub bearer: bool,
    pub header_names: Vec<String>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Connections {
    pub providers: Vec<Provider>,
    pub default_id: Option<Uuid>,
}

impl Connections {
    pub fn selected(&self) -> Option<&Provider> {
        self.providers.iter().find(|p| Some(p.id) == self.default_id)
    }

    /// Where a conversation's next turn goes: its saved model while that
    /// provider exists, otherwise the default model.
    pub fn route(&self, saved: Option<&TurnModel>) -> Option<(&Provider, String, Option<usize>)> {
        if let Some(saved) = saved
            && let Some(p) = self.providers.iter().find(|p| p.id == saved.provider)
        {
            return Some((p, saved.model.clone(), saved.context_window));
        }
        self.selected().map(|p| (p, p.model.clone(), None))
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Session {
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
    pub(crate) db: Db,
    pub llm_lock: std::sync::Arc<tokio::sync::Mutex<()>>,
    pub(crate) subagents: std::sync::Arc<crate::subagents::Coordinator>,
    pub(crate) features_lock: std::sync::Arc<tokio::sync::Mutex<()>>,
    instructions_lock: std::sync::Arc<tokio::sync::Mutex<()>>,
    policy_lock: std::sync::Arc<tokio::sync::Mutex<()>>,
}

impl Store {
    pub fn new(db: Db) -> Self {
        Self {
            db,
            subagents: Default::default(),
            features_lock: Default::default(),
            instructions_lock: Default::default(),
            llm_lock: Default::default(),
            policy_lock: Default::default(),
        }
    }

    async fn get<T: DeserializeOwned>(&self, key: &str) -> Result<Option<T>> {
        let row = sqlx::query("SELECT value FROM settings WHERE key = $1")
            .bind(key)
            .fetch_optional(&self.db.pool)
            .await?;
        row.map(|r| serde_json::from_str(&r.get::<String, _>("value")).map_err(Into::into)).transpose()
    }

    async fn put<T: Serialize>(&self, key: &str, value: &T) -> Result<()> {
        let result = sqlx::query(
            "INSERT INTO settings (key, value) VALUES ($1, $2) \
             ON CONFLICT (key) DO UPDATE SET value = excluded.value WHERE settings.value <> excluded.value",
        )
        .bind(key)
        .bind(serde_json::to_string(value)?)
        .execute(&self.db.pool)
        .await?;
        if result.rows_affected() > 0 {
            self.db.changed(match key {
                LLM => "providers",
                POLICY => "policy",
                SKILL_ACCESS => "skills",
                MCP_ACCESS => "mcp",
                "instructions" => "instructions",
                _ => "settings",
            });
        }
        Ok(())
    }

    pub async fn is_configured(&self) -> Result<bool> {
        Ok(self.get::<bool>("setup_completed").await? == Some(true))
    }

    pub async fn apply_auth_policy(&self, password: bool, identity: Option<&str>) -> Result<()> {
        if password
            && self.get::<bool>("setup_completed").await? == Some(true)
            && self.get::<String>(ADMIN_PASSWORD).await?.is_none()
        {
            let path = std::env::var("CORE_INITIAL_PASSWORD_FILE")
                .context("No local password: provide CORE_INITIAL_PASSWORD_FILE to enable password login")?;
            let password = std::fs::read_to_string(path)?;
            self.change_password(password.trim_end_matches(['\r', '\n'])).await?;
        }
        sqlx::query(
            "DELETE FROM sessions WHERE (identity_hash IS NULL AND $1 = 0) \
                     OR (identity_hash IS NOT NULL AND identity_hash <> $2)",
        )
        .bind(i32::from(password))
        .bind(identity.unwrap_or(""))
        .execute(&self.db.pool)
        .await?;
        Ok(())
    }

    pub async fn llm(&self) -> Result<Connections> {
        let settings = self.get::<Connections>(LLM).await?.context("LLM not configured")?;
        anyhow::ensure!(
            (settings.providers.is_empty() && settings.default_id.is_none()) || settings.selected().is_some(),
            "missing default provider"
        );
        Ok(settings)
    }

    pub async fn set_llm(&self, llm: &Connections) -> Result<()> {
        self.put(LLM, llm).await
    }

    pub async fn policy(&self) -> Result<crate::policy::Policy> {
        Ok(self.get(POLICY).await?.unwrap_or_default())
    }

    pub async fn instructions(&self) -> Result<unum_proto::instructions::Instructions> {
        Ok(self.get("instructions").await?.unwrap_or_default())
    }
    pub async fn set_instructions(&self, value: &unum_proto::instructions::Instructions) -> Result<()> {
        let _guard = self.instructions_lock.lock().await;
        self.put_instructions(value).await
    }
    async fn put_instructions(&self, value: &unum_proto::instructions::Instructions) -> Result<()> {
        anyhow::ensure!(
            value.content.chars().count() <= unum_proto::instructions::MAX_CHARS,
            "Instructions exceed 16000 characters"
        );
        self.put("instructions", value).await
    }
    /// Compare-and-set for agent edits: `edit` sees the current value only
    /// while it still matches `revision`, so a concurrent edit is never lost.
    pub async fn edit_instructions(
        &self,
        revision: &str,
        edit: impl FnOnce(&mut unum_proto::instructions::Instructions) -> Result<()>,
    ) -> Result<unum_proto::instructions::Instructions> {
        let _guard = self.instructions_lock.lock().await;
        let mut value = self.instructions().await?;
        anyhow::ensure!(
            instructions_revision(&value.content) == revision,
            "Instructions changed since they were read; call instructions_read again"
        );
        edit(&mut value)?;
        self.put_instructions(&value).await?;
        Ok(value)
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
        let _guard = self.policy_lock.lock().await;
        anyhow::ensure!(
            self.policy().await?.revision == policy.revision,
            "Permissions changed. Reopen settings and try again."
        );
        policy.revision += 1;
        self.put(POLICY, &policy).await?;
        Ok(policy)
    }

    /// Completes first-run setup. Fails if setup already happened.
    pub async fn setup(
        &self,
        password: Option<&str>,
        llm: &Connections,
        mode: Option<crate::policy::Mode>,
    ) -> Result<()> {
        let hash = password.map(hash_password).transpose()?;
        let mut tx = self.db.pool.begin().await?;
        // The insert fails on an existing key, so two concurrent setups cannot
        // both win.
        let inserted =
            sqlx::query("INSERT INTO settings (key, value) VALUES ($1, $2) ON CONFLICT (key) DO NOTHING")
                .bind("setup_completed")
                .bind("true")
                .execute(&mut *tx)
                .await?
                .rows_affected();
        if inserted == 0 {
            bail!("this server is already set up");
        }
        sqlx::query(
            "INSERT INTO settings (key, value) VALUES ($1, $2) \
             ON CONFLICT (key) DO UPDATE SET value = excluded.value",
        )
        .bind(LLM)
        .bind(serde_json::to_string(&llm)?)
        .execute(&mut *tx)
        .await?;
        let policy =
            crate::policy::Policy { mode: mode.unwrap_or(crate::policy::Mode::Auto), ..Default::default() };
        sqlx::query("INSERT INTO settings (key,value) VALUES ($1,$2) ON CONFLICT (key) DO NOTHING")
            .bind(POLICY)
            .bind(serde_json::to_string(&policy)?)
            .execute(&mut *tx)
            .await?;
        if let Some(hash) = hash {
            sqlx::query("INSERT INTO settings (key,value) VALUES ($1,$2) ON CONFLICT (key) DO UPDATE SET value=excluded.value").bind(ADMIN_PASSWORD).bind(serde_json::to_string(&hash)?).execute(&mut *tx).await?;
        }
        tx.commit().await?;
        for key in ["policy", "providers", "settings"] {
            self.db.changed(key);
        }
        Ok(())
    }

    pub async fn verify_password(&self, password: &str) -> bool {
        let Ok(Some(hash)) = self.get::<String>(ADMIN_PASSWORD).await else { return false };
        let Ok(parsed) = PasswordHash::new(&hash) else { return false };
        Argon2::default().verify_password(password.as_bytes(), &parsed).is_ok()
    }

    pub async fn change_password(&self, password: &str) -> Result<()> {
        self.put(ADMIN_PASSWORD, &hash_password(password)?).await
    }

    async fn insert_session(&self, s: &Session) -> Result<()> {
        sqlx::query(
            "INSERT INTO sessions (id, name, token_hash, created_at, last_seen, identity_hash) VALUES ($1, $2, $3, $4, $5, $6)",
        )
        .bind(s.id.to_string())
        .bind(&s.name)
        .bind(&s.token_hash)
        .bind(s.created_at as i64)
        .bind(s.last_seen as i64)
        .bind(&s.identity_hash)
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
        let hash = sha256(token);
        let Some(row) = sqlx::query(
            "SELECT id, name, token_hash, created_at, last_seen, identity_hash FROM sessions WHERE token_hash = $1",
        )
        .bind(&hash)
        .fetch_optional(&self.db.pool)
        .await? else {
            return Ok(None);
        };
        let mut session = session_from(&row)?;
        // Only write last_seen occasionally to avoid a write per request.
        let now = now();
        if now.saturating_sub(session.last_seen) > 300 {
            session.last_seen = now;
            let _ = sqlx::query("UPDATE sessions SET last_seen = $1 WHERE id = $2")
                .bind(now as i64)
                .bind(session.id.to_string())
                .execute(&self.db.pool)
                .await;
        }
        Ok(Some(session))
    }

    pub async fn sessions(&self) -> Vec<Session> {
        let rows = sqlx::query(
            "SELECT id, name, token_hash, created_at, last_seen, identity_hash FROM sessions ORDER BY created_at",
        )
        .fetch_all(&self.db.pool)
        .await
        .unwrap_or_default();
        rows.iter().filter_map(|r| session_from(r).ok()).collect()
    }

    pub async fn delete_session(&self, id: Uuid) -> Result<bool> {
        let n = sqlx::query("DELETE FROM sessions WHERE id = $1")
            .bind(id.to_string())
            .execute(&self.db.pool)
            .await?
            .rows_affected();
        if n > 0 {
            self.db.changed("sessions");
        }
        Ok(n > 0)
    }
}

fn session_from(row: &sqlx::any::AnyRow) -> Result<Session> {
    Ok(Session {
        id: row.try_get::<String, _>("id")?.parse()?,
        name: row.try_get("name")?,
        token_hash: row.try_get("token_hash")?,
        created_at: row.try_get::<i64, _>("created_at")? as u64,
        last_seen: row.try_get::<i64, _>("last_seen")? as u64,
        identity_hash: row.try_get("identity_hash")?,
    })
}

fn hash_password(password: &str) -> Result<String> {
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

fn now() -> u64 {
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
