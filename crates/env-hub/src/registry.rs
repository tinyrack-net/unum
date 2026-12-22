//! SQL-backed environment registry.

use sqlx::{AnyPool, Row, any::AnyPoolOptions};
use std::path::Path;

use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use unum_proto::hub::ProviderKind;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnvRecord {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wsl: Option<unum_proto::hub::WslOrigin>,
    #[serde(default)]
    pub details: Option<unum_proto::hub::EnvDetails>,
    pub enabled: bool,
    pub name: String,
    pub provider: ProviderKind,
    /// Token envd presents when it dials home.
    pub token: String,
    /// Local MCP servers last reported, shown while the environment is offline.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub mcp_servers: Vec<unum_proto::envd::LocalServer>,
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
                default_url = unum_proto::sqlite::url(&dir.join("hub.db"));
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
        Ok(Self { pool })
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
                wsl: None,
                details: None,
                name: "sandbox-1".into(),
                provider: ProviderKind::Sandbox,
                token: token.into(),
                mcp_servers: vec![],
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
    async fn reopen_without_local_state() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let dir = tmp.path();
        let rec = EnvRecord {
            enabled: true,
            wsl: None,
            details: Some(unum_proto::hub::EnvDetails {
                display_name: "개발".into(),
                description: "Builds".into(),
            }),
            name: "desktop".into(),
            provider: ProviderKind::Node,
            token: new_token(),
            mcp_servers: vec![],
        };
        let db = Registry::load(dir, None).await?;
        db.insert(rec.clone()).await?;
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
        let url = unum_proto::sqlite::url(&dir.join("hub.db"));
        let db = Registry::load(&fresh, Some(&url)).await?;
        let saved = db.get(&rec.name).await?.unwrap();
        assert_eq!(saved.token, rec.token);
        let details = saved.details.unwrap();
        assert_eq!(details.display_name, "개발");
        assert_eq!(details.description, "Builds");
        assert!(!saved.enabled);
        db.seed(&new_token()).await?;
        assert!(db.get("sandbox-1").await?.is_none());
        assert!(!fresh.exists());
        Ok(())
    }
}
