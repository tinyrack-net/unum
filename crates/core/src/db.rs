//! Database access. One code path for SQLite and Postgres through sqlx's
//! `Any` driver; each backend has its own migration directory so DDL can use
//! the dialect it needs.
//!
//! `DATABASE_URL` picks the backend:
//! * `sqlite:///data/core.db` (default, created when missing)
//! * `postgres://user:pass@host/db`
//!
//! Queries use `$1`-style placeholders, which both backends accept.

use std::str::FromStr;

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
    pub pool: AnyPool,
}

impl Db {
    pub async fn connect(url: &str) -> Result<Self> {
        install_default_drivers();
        let sqlite = url.starts_with("sqlite:");
        let url = if sqlite && !url.contains("mode=") {
            // Create the file on first start.
            format!("{url}{}mode=rwc", if url.contains('?') { "&" } else { "?" })
        } else {
            url.to_string()
        };
        if sqlite
            && let Some(path) = url.strip_prefix("sqlite://").map(|p| p.split('?').next().unwrap_or(p))
            && let Some(dir) = std::path::Path::new(path).parent()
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
        let migrator = if sqlite { &SQLITE } else { &POSTGRES };
        migrator.run(&pool).await.context("database migration failed")?;
        info!(backend = if sqlite { "sqlite" } else { "postgres" }, "database ready");
        Ok(Self { pool })
    }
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
        assert_eq!(redact("postgres://agent:secret@db/agent"), "postgres://agent:***@db/agent");
        assert_eq!(redact("sqlite:///data/core.db"), "sqlite:///data/core.db");
    }
}
