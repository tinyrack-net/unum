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
    PgPool,
    migrate::Migrator,
    postgres::{PgConnectOptions, PgPoolOptions},
};
use tracing::info;

static POSTGRES: Migrator = sqlx::migrate!("./migrations");

#[derive(Clone)]
pub struct Db {
    pub owner: Uuid,
    pub pool: PgPool,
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
        anyhow::ensure!(
            url.starts_with("postgres://") || url.starts_with("postgresql://"),
            "Core requires PostgreSQL"
        );
        let options = PgConnectOptions::from_str(url).context("invalid DATABASE_URL")?;
        let pool = PgPoolOptions::new()
            .max_connections(10)
            .after_connect(|conn, _| {
                Box::pin(async move {
                    sqlx::query("SET search_path TO public").execute(&mut *conn).await?;
                    sqlx::query("SET application_name TO 'unum-core'").execute(conn).await?;
                    Ok(())
                })
            })
            .connect_with(options)
            .await
            .context("connect Core database")?;
        POSTGRES.run(&pool).await.context("database migration failed")?;
        info!(backend = "postgres", "database ready");
        Ok(Self {
            owner: crate::PRIMARY,
            pool,
            chat_settings_lock: Default::default(),
            sidebar: Default::default(),
        })
    }
    #[cfg(test)]
    pub async fn migrate(&self) -> Result<()> {
        POSTGRES.run(&self.pool).await?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn reopening_preserves_connect_policy_and_ledger() -> Result<()> {
        let url = unum_test_db::fresh().await?;
        let db = Db::connect(&url).await?;
        let migrations = async |db: &Db| {
            sqlx::query_as::<_, (i64, String)>(
                "SELECT version,encode(checksum,'hex') FROM _sqlx_migrations WHERE success ORDER BY version",
            )
            .fetch_all(&db.pool)
            .await
        };
        let baseline = migrations(&db).await?;
        assert_eq!(baseline.len(), POSTGRES.iter().count());
        sqlx::query("INSERT INTO connect_settings(slot,enabled,remote_access_enabled,mobile_notifications_enabled,origin,policy,revision) VALUES(1,1,0,1,'https://test.invalid',2,7) ON CONFLICT(slot) DO UPDATE SET enabled=1,remote_access_enabled=0,mobile_notifications_enabled=1,origin=excluded.origin,policy=2,revision=7").execute(&db.pool).await?;
        db.pool.close().await;
        for _ in 0..2 {
            let db = Db::connect(&url).await?;
            assert_eq!(migrations(&db).await?, baseline);
            let state:(i64,i64,i64)=sqlx::query_as("SELECT remote_access_enabled,mobile_notifications_enabled,revision FROM connect_settings WHERE slot=1").fetch_one(&db.pool).await?;
            assert_eq!(state, (0, 1, 7));
            assert!(sqlx::query_scalar::<_,bool>("SELECT to_regclass('public.runtime_resource_history') IS NOT NULL AND EXISTS(SELECT FROM _sqlx_migrations WHERE version=1 AND success) AND to_regclass('public.unum_capsule_stores') IS NULL AND to_regclass('public.capsule_imports') IS NULL").fetch_one(&db.pool).await?);
            db.pool.close().await;
        }
        Ok(())
    }

    #[tokio::test]
    async fn fresh_database_is_stateless_and_concurrent_start_is_safe() -> Result<()> {
        let url = unum_test_db::fresh().await?;
        let (a, b) = tokio::try_join!(Db::connect(&url), Db::connect(&url))?;
        for db in [a, b] {
            let count:i64=sqlx::query_scalar("SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='capsule_projects' AND column_name IN ('storage','db_image','generation','feed_state')").fetch_one(&db.pool).await?;
            assert_eq!(count, 0);
            assert!(sqlx::query_scalar::<_,bool>("SELECT to_regclass('public.capsule_projects') IS NOT NULL AND to_regclass('public.capsule_imports') IS NULL AND to_regnamespace('unum_broker') IS NULL AND current_setting('application_name')='unum-core'").fetch_one(&db.pool).await?);
            db.pool.close().await;
        }
        Ok(())
    }

    #[tokio::test]
    async fn rejects_newer_database_without_changing_its_history() -> Result<()> {
        let url = unum_test_db::fresh().await?;
        let db = Db::connect(&url).await?;
        sqlx::query("INSERT INTO _sqlx_migrations(version,description,success,checksum,execution_time) VALUES(9223372036854775807,'future',true,'test',0)").execute(&db.pool).await?;
        assert!(Db::connect(&url).await.is_err());
        let latest: i64 =
            sqlx::query_scalar("SELECT max(version) FROM _sqlx_migrations").fetch_one(&db.pool).await?;
        assert_eq!(latest, i64::MAX);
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
