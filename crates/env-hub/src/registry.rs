//! SQL-backed environment registry. Only the legacy import reads a local file.

use sqlx::{AnyPool, Row, any::AnyPoolOptions};
use std::{collections::BTreeMap, path::Path};

use agent_proto::hub::ProviderKind;
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnvRecord {
    #[serde(default = "enabled_by_default")]
    pub enabled: bool,
    pub name: String,
    pub provider: ProviderKind,
    /// Token envd presents when it dials home.
    pub token: String,
}

fn enabled_by_default() -> bool {
    true
}

pub struct Registry {
    pool: AnyPool,
}

impl Registry {
    pub async fn load(dir: &Path, url: Option<&str>) -> Result<Self> {
        sqlx::any::install_default_drivers();
        let default_url;
        let url = match url.filter(|s| !s.is_empty()) {
            Some(url) => url,
            None => {
                tokio::fs::create_dir_all(dir).await?;
                default_url = format!("sqlite://{}", dir.join("hub.db").display());
                &default_url
            }
        };
        let sqlite = url.starts_with("sqlite:");
        let url = if sqlite && !url.contains("mode=") {
            format!("{url}{}mode=rwc", if url.contains('?') { "&" } else { "?" })
        } else {
            url.to_owned()
        };
        let pool = AnyPoolOptions::new()
            .max_connections(if sqlite { 1 } else { 5 })
            .connect(&url)
            .await
            .context("connect hub database")?;
        sqlx::migrate!("./migrations").run(&pool).await?;
        let registry = Self { pool };
        registry.import(&dir.join("envs.json")).await?;
        Ok(registry)
    }

    async fn import(&self, path: &Path) -> Result<()> {
        if !tokio::fs::try_exists(path).await? {
            return Ok(());
        }
        let mut tx = self.pool.begin().await?;
        if sqlx::query("INSERT INTO registry_imports (source) VALUES ('envs.json') ON CONFLICT DO NOTHING")
            .execute(&mut *tx)
            .await?
            .rows_affected()
            == 0
        {
            return Ok(());
        }
        let records: BTreeMap<String, EnvRecord> =
            serde_json::from_slice(&tokio::fs::read(path).await?).context("parse envs.json")?;
        for (name, rec) in records {
            validate_name(&name)?;
            anyhow::ensure!(name == rec.name, "inconsistent environment name in envs.json");
            sqlx::query("INSERT INTO environments (name, record) VALUES ($1, $2)")
                .bind(name)
                .bind(serde_json::to_string(&rec)?)
                .execute(&mut *tx)
                .await?;
        }
        tx.commit().await?;
        Ok(())
    }

    pub async fn get(&self, name: &str) -> Result<Option<EnvRecord>> {
        sqlx::query("SELECT record FROM environments WHERE name = $1")
            .bind(name)
            .fetch_optional(&self.pool)
            .await?
            .map(|row| Ok(serde_json::from_str(row.try_get("record")?)?))
            .transpose()
    }

    pub async fn list(&self) -> Result<Vec<EnvRecord>> {
        sqlx::query("SELECT record FROM environments ORDER BY name")
            .fetch_all(&self.pool)
            .await?
            .iter()
            .map(|row| Ok(serde_json::from_str(row.try_get("record")?)?))
            .collect()
    }

    pub async fn insert(&self, rec: EnvRecord) -> Result<()> {
        if sqlx::query("INSERT INTO environments (name, record) VALUES ($1, $2) ON CONFLICT DO NOTHING")
            .bind(&rec.name)
            .bind(serde_json::to_string(&rec)?)
            .execute(&self.pool)
            .await?
            .rows_affected()
            == 0
        {
            bail!("environment {} already exists", rec.name);
        }
        Ok(())
    }

    /// Bootstrap once per database, not once per process. Never take over an existing name.
    pub async fn seed(&self, token: &str) -> Result<()> {
        anyhow::ensure!(token.trim().len() >= 32, "HUB_INITIAL_TOKEN must be at least 32 characters");
        let mut tx = self.pool.begin().await?;
        if sqlx::query("INSERT INTO registry_imports (source) VALUES ('initial-envd') ON CONFLICT DO NOTHING")
            .execute(&mut *tx)
            .await?
            .rows_affected()
            == 1
        {
            let rec = EnvRecord {
                enabled: true,
                name: "sandbox-1".into(),
                provider: ProviderKind::Sandbox,
                token: token.into(),
            };
            let added =
                sqlx::query("INSERT INTO environments (name,record) VALUES ($1,$2) ON CONFLICT DO NOTHING")
                    .bind(&rec.name)
                    .bind(serde_json::to_string(&rec)?)
                    .execute(&mut *tx)
                    .await?;
            if added.rows_affected() == 0 {
                tracing::warn!("sandbox-1 already registered; preserving existing pairing");
            }
        }
        tx.commit().await?;
        Ok(())
    }
    // Caller serializes pairing changes. Never insert or recreate a removed pairing.
    pub async fn update(&self, rec: &EnvRecord) -> Result<()> {
        let result = sqlx::query("UPDATE environments SET record = $1 WHERE name = $2")
            .bind(serde_json::to_string(rec)?)
            .bind(&rec.name)
            .execute(&self.pool)
            .await?;
        anyhow::ensure!(result.rows_affected() == 1, "pairing no longer exists");
        Ok(())
    }

    pub async fn remove(&self, name: &str) -> Result<()> {
        sqlx::query("DELETE FROM environments WHERE name = $1").bind(name).execute(&self.pool).await?;
        Ok(())
    }
}

/// Environment names are URL path segments.
pub fn validate_name(name: &str) -> Result<()> {
    let ok = !name.is_empty()
        && name.len() <= 40
        && name.starts_with(|c: char| c.is_ascii_lowercase() || c.is_ascii_digit())
        && name.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-');
    if !ok {
        bail!("invalid name {name:?}: use 1-40 lowercase letters, digits and '-'");
    }
    Ok(())
}

pub fn new_token() -> String {
    format!("{}{}", uuid::Uuid::new_v4().simple(), uuid::Uuid::new_v4().simple())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn import_once_and_reopen_without_local_state() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let dir = tmp.path();
        let rec = EnvRecord {
            enabled: true,
            name: "desktop".into(),
            provider: ProviderKind::Node,
            token: new_token(),
        };
        let legacy = dir.join("envs.json");
        std::fs::write(&legacy, serde_json::to_vec(&BTreeMap::from([(&rec.name, &rec)]))?)?;
        let db = Registry::load(dir, None).await?;
        assert_eq!(db.list().await?[0].token, rec.token);
        assert!(db.insert(rec.clone()).await.is_err());
        db.remove(&rec.name).await?;
        db.pool.close().await;
        let db = Registry::load(dir, None).await?;
        assert!(db.list().await?.is_empty());
        db.insert(rec.clone()).await?;
        db.update(&EnvRecord { enabled: false, ..rec.clone() }).await?;
        db.seed(&new_token()).await?;
        db.remove("sandbox-1").await?;
        db.pool.close().await;
        let fresh = dir.join("empty");
        let url = format!("sqlite://{}", dir.join("hub.db").display());
        let db = Registry::load(&fresh, Some(&url)).await?;
        let saved = db.get(&rec.name).await?.unwrap();
        assert_eq!(saved.token, rec.token);
        assert!(!saved.enabled);
        db.seed(&new_token()).await?;
        assert!(db.get("sandbox-1").await?.is_none());
        assert!(!fresh.exists());
        Ok(())
    }
}
