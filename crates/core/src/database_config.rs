//! Fail before opening any pool or running migrations. Never print a DSN.
use anyhow::{Context, Result, ensure};
pub(super) fn validate(raw: Option<&str>) -> Result<&str> {
    let raw = raw.context("DATABASE_URL is required")?;
    ensure!(raw.starts_with("postgres://") || raw.starts_with("postgresql://"), "PostgreSQL URL required");
    let options = raw
        .parse::<sqlx::postgres::PgConnectOptions>()
        .map_err(|_| anyhow::anyhow!("invalid PostgreSQL configuration"))?;
    ensure!(options.get_database().is_some_and(|db| !db.is_empty()), "explicit database required");
    Ok(raw)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn one_database_with_operator_selected_transport() {
        for url in [
            "postgres://owner@db/app?sslmode=disable",
            "postgresql://owner@db/app?sslmode=verify-full",
            "postgres://owner@localhost/app?host=/tmp/socket",
        ] {
            assert_eq!(validate(Some(url)).unwrap(), url);
        }
        for bad in [None, Some(""), Some("sqlite::memory:"), Some("postgres://user@database/")] {
            assert!(validate(bad).is_err());
        }
    }
    #[test]
    fn diagnostics_do_not_include_input() {
        let err = validate(Some("postgres://private-fixture@db:bad/core")).unwrap_err();
        assert!(!format!("{err:#}").contains("private-fixture"));
    }
}
