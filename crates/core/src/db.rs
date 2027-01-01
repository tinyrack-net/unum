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
    migrate::{Migration, Migrator},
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

    #[cfg(test)]
    pub async fn migrate_until(&self, version: i64) -> Result<()> {
        migrate_pool(&self.pool, Some(version)).await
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

// A new installation need not replay obsolete capsule stores. The selected
// baseline is atomic: a failed bootstrap cannot leave half a migration chain.
// Existing installations retain their original SQL and checksum validation.
fn migration_plan(fresh: bool, portable_search: bool) -> Migrator {
    let migrations = POSTGRES
        .iter()
        .map(|m| {
            let sql = match m.version {
                34 if portable_search => include_str!("../compat/postgres_34_portable.sql"),
                13 | 20..=28 | 30 | 31 if fresh => "SELECT 1;",
                32 if fresh => include_str!("../compat/stateless_projects.sql"),
                42 if fresh => include_str!("../compat/stateless_owners.sql"),
                51 if fresh => {
                    "ALTER TABLE capsule_projects ADD COLUMN refresh_digest TEXT NOT NULL DEFAULT '';"
                }
                _ => return m.clone(),
            };
            Migration::new(
                m.version,
                m.description.clone(),
                m.migration_type,
                sqlx::SqlStr::from_static(sql),
                false,
            )
        })
        .collect();
    let mut plan = Migrator::with_migrations(migrations);
    // The transaction lock below covers selection, the 0033 bridge and DDL.
    plan.set_locking(false);
    plan
}

async fn migrate_pool(pool: &AnyPool, target: Option<i64>) -> Result<()> {
    let mut tx = pool.begin().await?;
    sqlx::query("SELECT pg_advisory_xact_lock(731224041)").execute(&mut *tx).await?;
    let ledger: bool = sqlx::query_scalar("SELECT to_regclass('public._sqlx_migrations') IS NOT NULL")
        .fetch_one(&mut *tx)
        .await?;
    let mut fresh = target.is_none();
    let mut portable_search = true;
    if ledger {
        let rows: Vec<(i64, Vec<u8>)> =
            sqlx::query_as("SELECT version,checksum FROM public._sqlx_migrations WHERE version IN (13,34)")
                .fetch_all(&mut *tx)
                .await?;
        for (v, checksum) in rows {
            let published = POSTGRES.iter().any(|m| m.version == v && m.checksum.as_ref() == checksum);
            if v == 13 {
                fresh = !published;
            } else {
                portable_search = !published;
            }
        }
    }
    let plan = migration_plan(fresh, portable_search);
    let limit = target.unwrap_or(i64::MAX);
    if limit >= 33 {
        plan.run_direct(Some(32), &mut *tx, false).await?;
        if sqlx::query("SELECT 1 FROM _sqlx_migrations WHERE version=33")
            .fetch_optional(&mut *tx)
            .await?
            .is_none()
        {
            sqlx::query(include_str!("../compat/postgres_before_33.sql")).execute(&mut *tx).await?;
        }
    }
    plan.run_direct(Some(limit), &mut *tx, false).await?;
    tx.commit().await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn postgres_connect_to_resources() -> Result<()> {
        let url = unum_test_db::fresh().await?;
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
            assert!(sqlx::query_scalar::<_,bool>("SELECT to_regclass('public.runtime_resource_history') IS NOT NULL AND EXISTS(SELECT FROM _sqlx_migrations WHERE version=66 AND success) AND to_regclass('public.unum_capsule_stores') IS NULL AND to_regclass('public.capsule_imports') IS NULL AND EXISTS(SELECT FROM _sqlx_migrations WHERE version=67 AND success)").fetch_one(&db.pool).await?);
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
    async fn populated_legacy_storage_is_not_discarded_on_startup() -> Result<()> {
        let url = unum_test_db::fresh().await?;
        let db = Db::connect_until(&url, 65).await?;
        sqlx::query("INSERT INTO capsule_projects(owner_id,id,title,code,db_image) VALUES($1,'old','Legacy','','fixture')").bind(crate::PRIMARY.to_string()).execute(&db.pool).await?;
        assert!(db.migrate().await.is_err());
        assert_eq!(
            sqlx::query_scalar::<_, String>("SELECT db_image FROM capsule_projects WHERE id='old'")
                .fetch_one(&db.pool)
                .await?,
            "fixture"
        );
        assert_eq!(
            sqlx::query_scalar::<_, i64>("SELECT max(version) FROM _sqlx_migrations")
                .fetch_one(&db.pool)
                .await?,
            65
        );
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
