//! Persistent server settings: admin password, LLM settings and signed-in
//! devices, stored in the database.

use std::{
    path::Path,
    time::{SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, bail};
use argon2::{
    Argon2, PasswordHash, PasswordHasher, PasswordVerifier,
    password_hash::{SaltString, rand_core::OsRng},
};
use rand::Rng;
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use sha2::{Digest, Sha256};
use sqlx::Row;
use tracing::{info, warn};
use uuid::Uuid;

use crate::db::Db;

const ADMIN_PASSWORD: &str = "admin_password_hash";
const LLM: &str = "llm";
const POLICY: &str = "policy";
const SKILL_ACCESS: &str = "skill_access";
const MCP_ACCESS: &str = "mcp_access";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LlmSettings {
    #[serde(default)]
    pub windows: std::collections::BTreeMap<String, usize>,
    pub base_url: String,
    /// `None` means "use the key from the server environment".
    pub api_key: Option<String>,
    pub model: String,
}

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

// Flatten the original configuration so pre-provider settings remain readable.
// The nil UUID denotes the setup connection; only this slot can inherit LLM_API_KEY.
#[derive(Serialize, Deserialize)]
pub struct Connections {
    #[serde(flatten)]
    pub setup: Option<LlmSettings>,
    #[serde(default)]
    pub providers: Vec<Provider>,
    #[serde(default)]
    pub default_id: Uuid,
}

#[test]
fn connections_round_trip_with_or_without_legacy_setup() {
    let old = r#"{"base_url":"http://local/v1","model":"m","api_key":null}"#;
    let legacy: Connections = serde_json::from_str(old).unwrap();
    assert_eq!(legacy.setup.unwrap().model, "m");
    let empty = Connections { setup: None, providers: vec![], default_id: Uuid::nil() };
    let parsed: Connections = serde_json::from_str(&serde_json::to_string(&empty).unwrap()).unwrap();
    assert!(parsed.setup.is_none());
}

impl Connections {
    pub fn selected(&self) -> Option<&Provider> {
        self.providers.iter().find(|p| p.id == self.default_id)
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
    policy_lock: std::sync::Arc<tokio::sync::Mutex<()>>,
}

impl Store {
    pub fn new(db: Db) -> Self {
        Self {
            db,
            subagents: Default::default(),
            features_lock: Default::default(),
            llm_lock: Default::default(),
            policy_lock: Default::default(),
        }
    }

    /// Imports `core.json` from the file-based store once, then renames it.
    pub async fn import_legacy(&self, path: &Path) -> Result<()> {
        #[derive(Deserialize, Default)]
        struct Legacy {
            admin_password_hash: Option<String>,
            llm: Option<LlmSettings>,
            #[serde(default)]
            sessions: Vec<Session>,
        }
        let bytes = match tokio::fs::read(path).await {
            Ok(b) => b,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(e) => return Err(e).with_context(|| format!("read {}", path.display())),
        };
        let legacy: Legacy =
            serde_json::from_slice(&bytes).with_context(|| format!("parse {}", path.display()))?;
        if self.is_configured().await || self.get::<String>(ADMIN_PASSWORD).await?.is_some() {
            warn!(path = %path.display(), "database already set up; leaving the legacy file alone");
            return Ok(());
        }
        if let Some(hash) = legacy.admin_password_hash {
            self.put(ADMIN_PASSWORD, &hash).await?;
        }
        if let Some(llm) = legacy.llm {
            self.put(LLM, &llm).await?;
        }
        if self.get::<String>(ADMIN_PASSWORD).await?.is_some()
            && self.get::<Connections>(LLM).await?.is_some()
        {
            self.put("setup_completed", &true).await?;
        }
        for s in legacy.sessions {
            self.insert_session(&s).await?;
        }
        tokio::fs::rename(path, path.with_extension("json.imported")).await.ok();
        info!(path = %path.display(), "imported legacy settings into the database");
        Ok(())
    }

    async fn get<T: DeserializeOwned>(&self, key: &str) -> Result<Option<T>> {
        let row = sqlx::query("SELECT value FROM settings WHERE key = $1")
            .bind(key)
            .fetch_optional(&self.db.pool)
            .await?;
        row.map(|r| serde_json::from_str(&r.get::<String, _>("value")).map_err(Into::into)).transpose()
    }

    async fn put<T: Serialize>(&self, key: &str, value: &T) -> Result<()> {
        sqlx::query(
            "INSERT INTO settings (key, value) VALUES ($1, $2) \
             ON CONFLICT (key) DO UPDATE SET value = excluded.value",
        )
        .bind(key)
        .bind(serde_json::to_string(value)?)
        .execute(&self.db.pool)
        .await?;
        Ok(())
    }

    pub async fn is_configured(&self) -> bool {
        self.get::<bool>("setup_completed").await.ok().flatten() == Some(true)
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
            (settings.default_id.is_nil() && settings.setup.is_some()) || settings.selected().is_some(),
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

    pub async fn instructions(&self) -> Result<agent_proto::instructions::Instructions> {
        Ok(self.get("instructions").await?.unwrap_or_default())
    }
    pub async fn set_instructions(&self, value: &agent_proto::instructions::Instructions) -> Result<()> {
        anyhow::ensure!(
            value.content.chars().count() <= agent_proto::instructions::MAX_CHARS,
            "Instructions exceed 16000 characters"
        );
        self.put("instructions", value).await
    }

    pub async fn features(&self) -> Result<agent_proto::features::FeatureSettings> {
        Ok(self.get("features").await?.unwrap_or_default())
    }
    pub async fn set_features(&self, settings: &agent_proto::features::FeatureSettings) -> Result<()> {
        self.put("features", settings).await
    }

    pub async fn skill_access(&self) -> agent_proto::skills::SkillAccess {
        self.get(SKILL_ACCESS)
            .await
            .unwrap_or(Some(agent_proto::skills::SkillAccess::Read))
            .unwrap_or_default()
    }

    pub async fn set_skill_access(&self, access: agent_proto::skills::SkillAccess) -> Result<()> {
        self.put(SKILL_ACCESS, &access).await
    }

    pub async fn mcp_access(&self) -> agent_proto::mcp::McpAccess {
        self.get(MCP_ACCESS).await.unwrap_or(Some(agent_proto::mcp::McpAccess::Use)).unwrap_or_default()
    }

    pub async fn set_mcp_access(&self, access: agent_proto::mcp::McpAccess) -> Result<()> {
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
        let policy = crate::policy::Policy {
            mode: Some(mode.unwrap_or(crate::policy::Mode::Auto)),
            ..Default::default()
        };
        sqlx::query("INSERT INTO settings (key,value) VALUES ($1,$2) ON CONFLICT (key) DO NOTHING")
            .bind(POLICY)
            .bind(serde_json::to_string(&policy)?)
            .execute(&mut *tx)
            .await?;
        if let Some(hash) = hash {
            sqlx::query("INSERT INTO settings (key,value) VALUES ($1,$2) ON CONFLICT (key) DO UPDATE SET value=excluded.value").bind(ADMIN_PASSWORD).bind(serde_json::to_string(&hash)?).execute(&mut *tx).await?;
        }
        tx.commit().await?;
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

    pub async fn authenticate(&self, token: &str) -> Option<Session> {
        let hash = sha256(token);
        let row = sqlx::query(
            "SELECT id, name, token_hash, created_at, last_seen, identity_hash FROM sessions WHERE token_hash = $1",
        )
        .bind(&hash)
        .fetch_optional(&self.db.pool)
        .await
        .ok()??;
        let mut session = session_from(&row).ok()?;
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
        Some(session)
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
        Ok(n > 0)
    }
}

fn session_from(row: &sqlx::any::AnyRow) -> Result<Session> {
    Ok(Session {
        id: row.get::<String, _>("id").parse()?,
        name: row.get("name"),
        token_hash: row.get("token_hash"),
        created_at: row.get::<i64, _>("created_at") as u64,
        last_seen: row.get::<i64, _>("last_seen") as u64,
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
