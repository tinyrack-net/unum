//! SQL-backed environment registry.

use sqlx::{AnyPool, Row, any::AnyPoolOptions};
use std::path::Path;

use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use unum_proto::hub::ProviderKind;
use uuid::Uuid;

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

pub const PRIMARY: Uuid = Uuid::from_u128(0x00000000_0000_4000_8000_000000000001);

pub struct Registry {
    owner: Uuid,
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
        let migrator = if sqlite {
            sqlx::migrate!("./migrations/sqlite")
        } else {
            sqlx::migrate!("./migrations/postgres")
        };
        migrator.run(&pool).await?;
        Ok(Self { pool, owner: PRIMARY })
    }

    pub fn scoped(&self, owner: Uuid) -> Self {
        Self { pool: self.pool.clone(), owner }
    }

    // Only the daemon handshake may resolve an owner across scopes.
    pub async fn authenticate(&self, name: &str, token: &str) -> Result<Option<(Uuid, EnvRecord)>> {
        sqlx::query("SELECT owner, record FROM environments WHERE token = $1 AND name = $2")
            .bind(token)
            .bind(name)
            .fetch_optional(&self.pool)
            .await?
            .map(|row| {
                Ok((row.try_get::<&str, _>("owner")?.parse()?, serde_json::from_str(row.try_get("record")?)?))
            })
            .transpose()
    }

    pub async fn get(&self, name: &str) -> Result<Option<EnvRecord>> {
        sqlx::query("SELECT record FROM environments WHERE name = $1 AND owner = $2")
            .bind(name)
            .bind(self.owner.to_string())
            .fetch_optional(&self.pool)
            .await?
            .map(|row| Ok(serde_json::from_str(row.try_get("record")?)?))
            .transpose()
    }

    pub async fn list(&self) -> Result<Vec<EnvRecord>> {
        sqlx::query("SELECT record FROM environments WHERE owner = $1 ORDER BY name")
            .bind(self.owner.to_string())
            .fetch_all(&self.pool)
            .await?
            .iter()
            .map(|row| Ok(serde_json::from_str(row.try_get("record")?)?))
            .collect()
    }

    async fn try_insert(&self, conn: &mut sqlx::AnyConnection, rec: &EnvRecord) -> Result<bool> {
        let result = sqlx::query(
            "INSERT INTO environments (owner, name, token, record) VALUES ($1, $2, $3, $4) \
             ON CONFLICT DO NOTHING",
        )
        .bind(self.owner.to_string())
        .bind(&rec.name)
        .bind(&rec.token)
        .bind(serde_json::to_string(rec)?)
        .execute(conn)
        .await?;
        Ok(result.rows_affected() == 1)
    }

    pub async fn insert(&self, rec: &EnvRecord) -> Result<()> {
        let mut conn = self.pool.acquire().await?;
        if !self.try_insert(&mut conn, rec).await? {
            bail!("environment {} already exists", rec.name);
        }
        Ok(())
    }

    /// Bootstrap once per database, not once per process. Never take over an existing name.
    pub async fn seed(&self, token: &str) -> Result<()> {
        anyhow::ensure!(self.owner == PRIMARY, "only the primary account may seed");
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
            if !self.try_insert(&mut tx, &rec).await? {
                tracing::warn!("sandbox-1 name or token already registered; preserving existing pairing");
            }
        }
        tx.commit().await?;
        Ok(())
    }
    // Caller serializes pairing changes. Never insert or recreate a removed pairing.
    pub async fn update(&self, rec: &EnvRecord) -> Result<()> {
        let result =
            sqlx::query("UPDATE environments SET record = $1 WHERE name = $2 AND owner = $3 AND token = $4")
                .bind(serde_json::to_string(rec)?)
                .bind(&rec.name)
                .bind(self.owner.to_string())
                .bind(&rec.token)
                .execute(&self.pool)
                .await?;
        anyhow::ensure!(result.rows_affected() == 1, "pairing no longer exists");
        Ok(())
    }

    pub async fn remove(&self, name: &str) -> Result<()> {
        sqlx::query("DELETE FROM environments WHERE name = $1 AND owner = $2")
            .bind(name)
            .bind(self.owner.to_string())
            .execute(&self.pool)
            .await?;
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

    async fn upgrade(url: &str) -> Result<()> {
        sqlx::any::install_default_drivers();
        let pool = AnyPool::connect(url).await?;
        let migrations = if url.starts_with("sqlite:") {
            sqlx::migrate!("./migrations/sqlite")
        } else {
            sqlx::migrate!("./migrations/postgres")
        };
        migrations.run_to(1, &pool).await?;
        let token = new_token();
        let legacy =
            serde_json::json!({"enabled":true,"name":"sandbox-1","provider":"sandbox","token":token});
        sqlx::query("INSERT INTO environments (name, record) VALUES ('sandbox-1', $1)")
            .bind(legacy.to_string())
            .execute(&pool)
            .await?;
        sqlx::query("INSERT INTO registry_imports (source) VALUES ('initial-envd')").execute(&pool).await?;
        pool.close().await;

        let db = Registry::load(Path::new("."), Some(url)).await?;
        let (owner, mut record) = db.authenticate("sandbox-1", &token).await?.unwrap();
        assert_eq!(owner, PRIMARY);
        assert_eq!(db.list().await?.len(), 1);
        let id = Uuid::new_v4();
        let other = db.scoped(id);
        assert!(other.list().await?.is_empty());
        assert!(other.insert(&record).await.is_err());
        record.token = new_token();
        other.insert(&record).await?;
        assert_eq!(db.authenticate("sandbox-1", &record.token).await?.unwrap().0, id);
        assert!(db.authenticate("wrong", &token).await?.is_none());
        record.enabled = false;
        other.update(&record).await?;
        assert!(db.get("sandbox-1").await?.unwrap().enabled);
        db.remove("sandbox-1").await?;
        db.seed(&new_token()).await?;
        assert!(db.list().await?.is_empty());
        assert!(!other.list().await?[0].enabled);
        assert!(db.authenticate("sandbox-1", &token).await?.is_none());
        Ok(())
    }

    #[tokio::test]
    async fn upgrade_sqlite() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let url = unum_proto::sqlite::url(&tmp.path().join("hub.db"));
        upgrade(&format!("{url}?mode=rwc")).await
    }

    #[tokio::test]
    #[ignore = "requires an empty disposable UNUM_TEST_POSTGRES_URL"]
    async fn scoped_postgres() -> Result<()> {
        upgrade(&std::env::var("UNUM_TEST_POSTGRES_URL")?).await
    }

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
        db.insert(&rec).await?;
        assert_eq!(db.list().await?[0].token, rec.token);
        assert!(db.insert(&rec).await.is_err());
        db.remove(&rec.name).await?;
        db.pool.close().await;
        let db = Registry::load(dir, None).await?;
        assert!(db.list().await?.is_empty());
        db.insert(&rec).await?;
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
