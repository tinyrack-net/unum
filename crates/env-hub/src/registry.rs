//! Persistent environment registry (a JSON file in the data directory).

use std::{collections::BTreeMap, path::PathBuf};

use agent_proto::hub::ProviderKind;
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use tokio::sync::Mutex;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnvRecord {
    pub name: String,
    pub provider: ProviderKind,
    /// Docker: OCI runtime (`runc`, `runsc`).
    pub runtime: Option<String>,
    /// Docker: image used by L4 rebuild.
    pub base_image: Option<String>,
    /// Docker: image the container currently runs (base or a snapshot).
    pub current_image: Option<String>,
    /// Token envd presents when it dials home.
    pub token: String,
    /// Snapshot labels, oldest first.
    #[serde(default)]
    pub snapshots: Vec<String>,
}

pub struct Registry {
    path: PathBuf,
    envs: Mutex<BTreeMap<String, EnvRecord>>,
}

impl Registry {
    pub async fn load(path: PathBuf) -> Result<Self> {
        let envs = match tokio::fs::read(&path).await {
            Ok(bytes) => serde_json::from_slice(&bytes)
                .with_context(|| format!("parse {}", path.display()))?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => BTreeMap::new(),
            Err(e) => return Err(e).with_context(|| format!("read {}", path.display())),
        };
        Ok(Self {
            path,
            envs: Mutex::new(envs),
        })
    }

    pub async fn get(&self, name: &str) -> Option<EnvRecord> {
        self.envs.lock().await.get(name).cloned()
    }

    pub async fn list(&self) -> Vec<EnvRecord> {
        self.envs.lock().await.values().cloned().collect()
    }

    pub async fn insert(&self, rec: EnvRecord) -> Result<()> {
        let mut envs = self.envs.lock().await;
        if envs.contains_key(&rec.name) {
            bail!("environment {} already exists", rec.name);
        }
        envs.insert(rec.name.clone(), rec);
        self.save(&envs).await
    }

    pub async fn update(&self, name: &str, f: impl FnOnce(&mut EnvRecord)) -> Result<EnvRecord> {
        let mut envs = self.envs.lock().await;
        let rec = envs
            .get_mut(name)
            .with_context(|| format!("environment {name} not found"))?;
        f(rec);
        let rec = rec.clone();
        self.save(&envs).await?;
        Ok(rec)
    }

    pub async fn remove(&self, name: &str) -> Result<Option<EnvRecord>> {
        let mut envs = self.envs.lock().await;
        let removed = envs.remove(name);
        self.save(&envs).await?;
        Ok(removed)
    }

    async fn save(&self, envs: &BTreeMap<String, EnvRecord>) -> Result<()> {
        let tmp = self.path.with_extension("json.tmp");
        tokio::fs::write(&tmp, serde_json::to_vec_pretty(envs)?).await?;
        tokio::fs::rename(&tmp, &self.path).await?;
        Ok(())
    }
}

/// Environment names become container and volume names.
pub fn validate_name(name: &str) -> Result<()> {
    let ok = !name.is_empty()
        && name.len() <= 40
        && name.starts_with(|c: char| c.is_ascii_lowercase() || c.is_ascii_digit())
        && name
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-');
    if !ok {
        bail!("invalid name {name:?}: use 1-40 lowercase letters, digits and '-'");
    }
    Ok(())
}

/// Snapshot labels become image tags.
pub fn validate_label(label: &str) -> Result<()> {
    let ok = !label.is_empty()
        && label.len() <= 64
        && label.starts_with(|c: char| c.is_ascii_alphanumeric())
        && label
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'));
    if !ok {
        bail!("invalid snapshot label {label:?}: use letters, digits, '-', '_' and '.'");
    }
    Ok(())
}

pub fn new_token() -> String {
    format!(
        "{}{}",
        uuid::Uuid::new_v4().simple(),
        uuid::Uuid::new_v4().simple()
    )
}
