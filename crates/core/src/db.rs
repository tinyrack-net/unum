//! Core uses PostgreSQL.

use std::{
    collections::HashMap,
    str::FromStr,
    sync::{Arc, RwLock, Weak},
};
use uuid::Uuid;
type Sidebars = Arc<RwLock<HashMap<Uuid, Weak<crate::chat::Sidebar>>>>;

use anyhow::{Context, Result};
use sqlx::{
    AnyPool,
    any::{AnyConnectOptions, AnyPoolOptions, install_default_drivers},
    migrate::Migrator,
};
use tracing::info;

static POSTGRES: Migrator = sqlx::migrate!("./migrations/postgres");

#[derive(Clone)]
pub struct Db {
    pub owner: Uuid,
    pub pool: AnyPool,
    pub(crate) chat_settings_lock: std::sync::Arc<tokio::sync::Mutex<()>>,
    // Shared by HTTP, agent and background writers. Never retain conversations via the database.
    sidebar: Sidebars,
}

impl Db {
    /// A cheap handle to the same pool; never open another connection here.
    pub fn scoped(&self, owner: Uuid) -> Self {
        Self { owner, ..self.clone() }
    }
    pub fn observe(&self, sidebar: &std::sync::Arc<crate::chat::Sidebar>) {
        let mut live = self.sidebar.write().unwrap();
        live.retain(|_, v| v.strong_count() != 0);
        live.insert(self.owner, Arc::downgrade(sidebar));
    }

    /// Call after the transaction commits, never for reads or polling ticks.
    pub fn changed(&self, collection: &'static str) {
        let current = self.sidebar.read().unwrap().get(&self.owner).and_then(Weak::upgrade);
        if let Some(sidebar) = current {
            sidebar.collection_changed(collection);
        }
    }

    pub async fn connect(url: &str) -> Result<Self> {
        Self::connect_to(url, None).await
    }

    /// Migrates only up to `version` so tests can seed pre-migration rows.
    #[cfg(test)]
    pub async fn connect_until(url: &str, version: i64) -> Result<Self> {
        Self::connect_to(url, Some(version)).await
    }

    #[cfg(test)]
    pub async fn migrate(&self) -> Result<()> {
        migrate_pool(&self.pool, None).await
    }

    async fn connect_to(url: &str, target: Option<i64>) -> Result<Self> {
        install_default_drivers();
        anyhow::ensure!(
            url.starts_with("postgres://") || url.starts_with("postgresql://"),
            "Core requires PostgreSQL"
        );
        let options = AnyConnectOptions::from_str(url).context("invalid DATABASE_URL")?;
        let pool = AnyPoolOptions::new()
            .max_connections(10)
            .connect_with(options)
            .await
            .context("connect Core database")?;
        migrate_pool(&pool, target).await.context("database migration failed")?;
        info!(backend = "postgres", "database ready");
        Ok(Self {
            owner: crate::PRIMARY,
            pool,
            chat_settings_lock: Default::default(),
            sidebar: Default::default(),
        })
    }
}

async fn migrate_pool(pool: &AnyPool, target: Option<i64>) -> Result<()> {
    let migrator = &POSTGRES;
    let target = target.unwrap_or(i64::MAX);
    if target >= 33 {
        // Keep the published migration and its SQLx checksum intact. Only legacy
        // arrays need this bridge; migration 33 drops the source columns.
        POSTGRES.run_to(32, pool).await?;
        let applied =
            sqlx::query("SELECT 1 FROM _sqlx_migrations WHERE version=33").fetch_optional(pool).await?;
        if applied.is_none() {
            sqlx::query(include_str!("../compat/postgres_before_33.sql")).execute(pool).await?;
        }
    }
    migrator.run_to(target, pool).await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    #[ignore = "fresh isolated tools/pg-capsule-fixture only"]
    async fn postgres_connect_to_resources() -> Result<()> {
        let url = std::env::var("UNUM_TEST_PG_CORE")?;
        anyhow::ensure!(
            url.starts_with("postgres://core@localhost:") && url.contains("/lab?host=/tmp/unum-pg-")
        );
        let db = Db::connect_until(&url, 65).await?;
        let migrations = async |db: &Db| {
            sqlx::query_as::<_,(i64,String)>("SELECT version,encode(checksum,'hex') FROM _sqlx_migrations WHERE version<=65 AND success ORDER BY version").fetch_all(&db.pool).await
        };
        let baseline = migrations(&db).await?;
        assert_eq!(baseline.len(), 65);
        sqlx::query("INSERT INTO connect_settings(slot,enabled,remote_access_enabled,mobile_notifications_enabled,origin,policy,revision) VALUES(1,1,0,1,'https://test.invalid',2,7) ON CONFLICT(slot) DO UPDATE SET enabled=1,remote_access_enabled=0,mobile_notifications_enabled=1,origin=excluded.origin,policy=2,revision=7").execute(&db.pool).await?;
        db.pool.close().await;
        for _ in 0..2 {
            let db = Db::connect(&url).await?;
            assert_eq!(migrations(&db).await?, baseline);
            let state:(i64,i64,i64)=sqlx::query_as("SELECT remote_access_enabled,mobile_notifications_enabled,revision FROM connect_settings WHERE slot=1").fetch_one(&db.pool).await?;
            assert_eq!(state, (0, 1, 7));
            assert!(sqlx::query_scalar::<_,bool>("SELECT to_regclass('public.runtime_resource_history') IS NOT NULL AND EXISTS(SELECT FROM _sqlx_migrations WHERE version=66 AND success) AND to_regclass('public.unum_capsule_stores') IS NOT NULL AND EXISTS(SELECT FROM _sqlx_migrations WHERE version=67 AND success)").fetch_one(&db.pool).await?);
            db.pool.close().await;
        }
        Ok(())
    }

    #[test]
    fn migration_versions_are_unique() {
        let mut versions = std::collections::HashSet::new();
        for migration in POSTGRES.iter() {
            assert!(versions.insert(migration.version));
        }
    }
}
