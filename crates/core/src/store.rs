//! Persistent server settings: admin password, LLM settings and signed-in
//! devices. Stored as JSON in the data directory.

use std::{
    path::PathBuf,
    time::{SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, bail};
use argon2::{
    Argon2, PasswordHash, PasswordHasher, PasswordVerifier,
    password_hash::{SaltString, rand_core::OsRng},
};
use rand::Rng;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio::sync::RwLock;
use uuid::Uuid;

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
struct Stored {
    admin_password_hash: Option<String>,
    llm: Option<LlmSettings>,
    #[serde(default)]
    sessions: Vec<Session>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LlmSettings {
    pub base_url: String,
    /// `None` means "use the key from the server environment".
    pub api_key: Option<String>,
    pub model: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Session {
    pub id: Uuid,
    pub name: String,
    token_hash: String,
    pub created_at: u64,
    pub last_seen: u64,
}

pub struct Store {
    path: PathBuf,
    data: RwLock<Stored>,
}

impl Store {
    pub async fn load(path: PathBuf) -> Result<Self> {
        let data = match tokio::fs::read(&path).await {
            Ok(b) => serde_json::from_slice(&b).with_context(|| format!("parse {}", path.display()))?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Stored::default(),
            Err(e) => return Err(e).with_context(|| format!("read {}", path.display())),
        };
        Ok(Self { path, data: RwLock::new(data) })
    }

    pub async fn is_configured(&self) -> bool {
        let d = self.data.read().await;
        d.admin_password_hash.is_some() && d.llm.is_some()
    }

    pub async fn llm(&self) -> Option<LlmSettings> {
        self.data.read().await.llm.clone()
    }

    pub async fn set_llm(&self, llm: LlmSettings) -> Result<()> {
        let mut d = self.data.write().await;
        d.llm = Some(llm);
        self.save(&d).await
    }

    /// Completes first-run setup. Fails if setup already happened.
    pub async fn setup(&self, password: &str, llm: LlmSettings) -> Result<()> {
        let mut d = self.data.write().await;
        if d.admin_password_hash.is_some() {
            bail!("this server is already set up");
        }
        d.admin_password_hash = Some(hash_password(password)?);
        d.llm = Some(llm);
        self.save(&d).await
    }

    pub async fn verify_password(&self, password: &str) -> bool {
        let d = self.data.read().await;
        let Some(hash) = &d.admin_password_hash else { return false };
        let Ok(parsed) = PasswordHash::new(hash) else { return false };
        Argon2::default().verify_password(password.as_bytes(), &parsed).is_ok()
    }

    pub async fn change_password(&self, password: &str) -> Result<()> {
        let mut d = self.data.write().await;
        d.admin_password_hash = Some(hash_password(password)?);
        self.save(&d).await
    }

    /// Creates a device session and returns its bearer token.
    pub async fn create_session(&self, name: &str) -> Result<(Session, String)> {
        let token = hex::encode(rand::thread_rng().r#gen::<[u8; 32]>());
        let now = now();
        let session = Session {
            id: Uuid::new_v4(),
            name: name.chars().take(80).collect(),
            token_hash: sha256(&token),
            created_at: now,
            last_seen: now,
        };
        let mut d = self.data.write().await;
        d.sessions.push(session.clone());
        self.save(&d).await?;
        Ok((session, token))
    }

    pub async fn authenticate(&self, token: &str) -> Option<Session> {
        let hash = sha256(token);
        let mut d = self.data.write().await;
        let s = d.sessions.iter_mut().find(|s| s.token_hash == hash)?;
        // Only persist last_seen occasionally to avoid a write per request.
        let now = now();
        let stale = now.saturating_sub(s.last_seen) > 300;
        s.last_seen = now;
        let session = s.clone();
        if stale {
            let _ = self.save(&d).await;
        }
        Some(session)
    }

    pub async fn sessions(&self) -> Vec<Session> {
        self.data.read().await.sessions.clone()
    }

    pub async fn delete_session(&self, id: Uuid) -> Result<bool> {
        let mut d = self.data.write().await;
        let before = d.sessions.len();
        d.sessions.retain(|s| s.id != id);
        let removed = d.sessions.len() != before;
        self.save(&d).await?;
        Ok(removed)
    }

    async fn save(&self, d: &Stored) -> Result<()> {
        if let Some(dir) = self.path.parent() {
            tokio::fs::create_dir_all(dir).await?;
        }
        let tmp = self.path.with_extension("json.tmp");
        tokio::fs::write(&tmp, serde_json::to_vec_pretty(d)?).await?;
        tokio::fs::rename(&tmp, &self.path).await?;
        Ok(())
    }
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
