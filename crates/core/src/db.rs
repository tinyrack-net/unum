//! Database access. One code path for SQLite and Postgres through sqlx's
//! `Any` driver; each backend has its own migration directory so DDL can use
//! the dialect it needs.
//!
//! `DATABASE_URL` picks the backend:
//! * `sqlite:///data/core.db` (default, created when missing)
//! * `postgres://user:pass@host/db`
//!
//! Queries use `$1`-style placeholders, which both backends accept.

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

static SQLITE: Migrator = sqlx::migrate!("./migrations/sqlite");
static POSTGRES: Migrator = sqlx::migrate!("./migrations/postgres");

#[derive(Clone)]
pub struct Db {
    pub owner: Uuid,
    pub pool: AnyPool,
    /// Selects dialect-specific SQL, e.g. the transcript search index.
    pub sqlite: bool,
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
        migrate_pool(&self.pool, self.sqlite, None).await
    }

    async fn connect_to(url: &str, target: Option<i64>) -> Result<Self> {
        install_default_drivers();
        let sqlite = url.starts_with("sqlite:");
        let url = if sqlite && !url.contains("mode=") {
            // Create the file on first start.
            format!("{url}{}mode=rwc", if url.contains('?') { "&" } else { "?" })
        } else {
            url.to_string()
        };
        if let Some(path) = unum_proto::sqlite::path(&url)
            && let Some(dir) = path.parent()
            && !dir.as_os_str().is_empty()
        {
            tokio::fs::create_dir_all(dir).await.ok();
        }
        let options = AnyConnectOptions::from_str(&url).context("invalid DATABASE_URL")?;
        let pool = AnyPoolOptions::new()
            // SQLite serializes writers; one connection avoids "database is
            // locked" under concurrent turns.
            .max_connections(if sqlite { 1 } else { 10 })
            .connect_with(options)
            .await
            .with_context(|| format!("connect {}", redact(&url)))?;
        if sqlite {
            sqlx::query("PRAGMA journal_mode = WAL").execute(&pool).await?;
            sqlx::query("PRAGMA foreign_keys = ON").execute(&pool).await?;
        }
        migrate_pool(&pool, sqlite, target).await.context("database migration failed")?;
        info!(backend = if sqlite { "sqlite" } else { "postgres" }, "database ready");
        Ok(Self {
            owner: crate::PRIMARY,
            pool,
            sqlite,
            chat_settings_lock: Default::default(),
            sidebar: Default::default(),
        })
    }
}

async fn migrate_pool(pool: &AnyPool, sqlite: bool, target: Option<i64>) -> Result<()> {
    let migrator = if sqlite { &SQLITE } else { &POSTGRES };
    let target = target.unwrap_or(i64::MAX);
    if !sqlite && target >= 33 {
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

/// Hides a password in a connection URL for logs and errors.
fn redact(url: &str) -> String {
    match (url.find("://"), url.find('@')) {
        (Some(scheme), Some(at)) if at > scheme => {
            let creds = &url[scheme + 3..at];
            match creds.find(':') {
                Some(colon) => format!("{}{}:***{}", &url[..scheme + 3], &creds[..colon], &url[at..]),
                None => url.to_string(),
            }
        }
        _ => url.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redacts_passwords() {
        assert_eq!(redact("postgres://unum:secret@db/unum"), "postgres://unum:***@db/unum");
        assert_eq!(redact("sqlite:///data/core.db"), "sqlite:///data/core.db");
    }
}
