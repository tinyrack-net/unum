//! SQL-backed environment registry.

use sqlx::{
    PgPool, Row,
    postgres::{PgConnectOptions, PgPoolOptions},
};
use std::path::Path;

use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnvRecord {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wsl: Option<unum_proto::hub::WslOrigin>,
    #[serde(default)]
    pub details: Option<unum_proto::hub::EnvDetails>,
    pub enabled: bool,
    pub name: String,
    /// Token envd presents when it dials home.
    pub token: String,
    /// Local MCP servers last reported, shown while the environment is offline.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub mcp_servers: Vec<unum_proto::envd::LocalServer>,
}

pub const PRIMARY: Uuid = Uuid::from_u128(0x00000000_0000_4000_8000_000000000001);

pub struct Registry {
    owner: Uuid,
    pool: PgPool,
}

async fn migrated_pool(url: &str) -> Result<PgPool> {
    let options: PgConnectOptions = url.parse().context("invalid database URL")?;
    let pool = PgPoolOptions::new()
        .max_connections(5)
        .after_connect(|conn, _| {
            Box::pin(async move {
                sqlx::query("SET search_path TO unum_hub").execute(conn).await?;
                Ok(())
            })
        })
        .connect_with(options.application_name("unum-hub"))
        .await
        .context("connect hub database")?;
    let mut conn = pool.acquire().await?;
    let mut migrator = sqlx::migrate!("./migrations");
    migrator.dangerous_set_table_name("unum_hub._sqlx_migrations");
    // Even IF NOT EXISTS requires database CREATE. Skip DDL for provisioned schemas;
    // otherwise SQLx creates the schema under its database-wide migration lock.
    if !sqlx::query_scalar::<_, bool>("SELECT to_regnamespace('unum_hub') IS NOT NULL")
        .fetch_one(&mut *conn)
        .await?
    {
        migrator.create_schema("unum_hub");
    }
    migrator.run_direct(None, &mut *conn, false).await.context("migrate unum_hub schema")?;
    Ok(pool)
}

impl Registry {
    pub async fn load(_dir: &Path, url: Option<&str>) -> Result<Self> {
        #[cfg(any(test, feature = "test-postgres"))]
        let test_url = match url {
            None => Some(unum_test_db::for_path(&_dir.join("hub")).await?),
            Some(_) => None,
        };
        #[cfg(any(test, feature = "test-postgres"))]
        let url = url.or(test_url.as_deref());

        let url = url
            .filter(|s| s.starts_with("postgres://") || s.starts_with("postgresql://"))
            .context("hub PostgreSQL URL required")?;
        let pool = migrated_pool(url).await?;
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

    pub async fn insert(&self, rec: &EnvRecord) -> Result<()> {
        let result = sqlx::query(
            "INSERT INTO environments (owner, name, token, record) VALUES ($1, $2, $3, $4) \
             ON CONFLICT DO NOTHING",
        )
        .bind(self.owner.to_string())
        .bind(&rec.name)
        .bind(&rec.token)
        .bind(serde_json::to_string(rec)?)
        .execute(&self.pool)
        .await?;
        if result.rows_affected() == 0 {
            bail!("environment {} already exists", rec.name);
        }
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

    async fn exercise_scopes(url: &str) -> Result<()> {
        let db = Registry::load(Path::new("."), Some(url)).await?;
        let token = new_token();
        db.insert(&EnvRecord {
            enabled: true,
            name: "workstation".into(),
            token: token.clone(),
            wsl: None,
            details: None,
            mcp_servers: vec![],
        })
        .await?;
        db.pool.close().await;

        let db = Registry::load(Path::new("."), Some(url)).await?;
        let (owner, mut record) = db.authenticate("workstation", &token).await?.unwrap();
        assert_eq!(owner, PRIMARY);
        assert_eq!(db.list().await?.len(), 1);
        let id = Uuid::new_v4();
        let other = db.scoped(id);
        assert!(other.list().await?.is_empty());
        assert!(other.insert(&record).await.is_err());
        record.token = new_token();
        other.insert(&record).await?;
        assert_eq!(db.authenticate("workstation", &record.token).await?.unwrap().0, id);
        assert!(db.authenticate("wrong", &token).await?.is_none());
        record.enabled = false;
        other.update(&record).await?;
        db.pool.close().await;
        let db = Registry::load(Path::new("."), Some(url)).await?;
        let other = db.scoped(id);
        assert_eq!(db.authenticate("workstation", &record.token).await?.unwrap().0, id);
        assert!(db.get("workstation").await?.unwrap().enabled);
        db.remove("workstation").await?;
        assert!(db.list().await?.is_empty());
        assert!(!other.list().await?[0].enabled);
        assert!(db.authenticate("workstation", &token).await?.is_none());
        Ok(())
    }

    #[tokio::test]
    async fn concurrent_bootstrap_keeps_public_history_separate() -> Result<()> {
        let url = unum_test_db::fresh().await?;
        let public = PgPool::connect(&url).await?;
        sqlx::query("CREATE TABLE public._sqlx_migrations (marker integer)").execute(&public).await?;
        let (first, second) = tokio::try_join!(migrated_pool(&url), migrated_pool(&url))?;
        for pool in [&first, &second] {
            let mut held = pool.acquire().await?;
            let mut extra = pool.acquire().await?;
            for conn in [&mut *held, &mut *extra] {
                let (path, app): (String, String) = sqlx::query_as(
                    "SELECT current_setting('search_path'), current_setting('application_name')",
                )
                .fetch_one(conn)
                .await?;
                assert_eq!(app, "unum-hub");
                assert_eq!(path, "unum_hub");
            }
        }
        let history: Vec<(i64, String, bool, Vec<u8>)> = sqlx::query_as(
            "SELECT version, description, success, checksum FROM unum_hub._sqlx_migrations ORDER BY version",
        )
        .fetch_all(&public)
        .await?;
        let migrations = sqlx::migrate!("./migrations");
        let expected: Vec<_> = migrations
            .iter()
            .filter(|m| !m.migration_type.is_down_migration())
            .map(|m| (m.version, m.description.to_string(), true, m.checksum.to_vec()))
            .collect();
        assert!(!expected.is_empty());
        assert_eq!(history, expected);
        assert!(
            sqlx::query("SELECT marker FROM public._sqlx_migrations").fetch_all(&public).await?.is_empty()
        );
        Ok(())
    }

    #[tokio::test]
    async fn scoped_pairings_survive_reopen() -> Result<()> {
        exercise_scopes(&unum_test_db::fresh().await?).await
    }

    #[tokio::test]
    #[ignore = "requires an empty disposable UNUM_TEST_POSTGRES_URL"]
    async fn scoped_postgres() -> Result<()> {
        exercise_scopes(&std::env::var("UNUM_TEST_POSTGRES_URL")?).await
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
        db.pool.close().await;
        let fresh = dir.join("empty");
        let url = unum_test_db::for_path(&dir.join("hub")).await?;
        let db = Registry::load(&fresh, Some(&url)).await?;
        let saved = db.get(&rec.name).await?.unwrap();
        assert_eq!(saved.token, rec.token);
        let details = saved.details.unwrap();
        assert_eq!(details.display_name, "개발");
        assert_eq!(details.description, "Builds");
        assert!(!saved.enabled);
        assert_eq!(db.list().await?.len(), 1);
        assert!(!fresh.exists());
        Ok(())
    }
}
