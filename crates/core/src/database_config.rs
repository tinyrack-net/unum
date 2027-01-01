//! Fail before opening any pool or running migrations. Never print a DSN.
use anyhow::{Context, Result, ensure};
fn target(raw: Option<&str>) -> Result<(String, String)> {
    let raw = raw.context("PostgreSQL URL required")?;
    ensure!(raw.starts_with("postgres://") || raw.starts_with("postgresql://"), "PostgreSQL URL required");
    let url = reqwest::Url::parse(raw).map_err(|_| anyhow::anyhow!("invalid PostgreSQL URL"))?;
    ensure!(
        url.fragment().is_none()
            && !url.username().is_empty()
            && url.path().len() > 1
            && !url.path()[1..].contains('/'),
        "explicit PostgreSQL role and database required"
    );
    ensure!(
        !url.query_pairs().any(|(k, _)| matches!(k.as_ref(), "dbname" | "database" | "user" | "username")),
        "specify PostgreSQL user and database in the URL authority and path"
    );
    let pg = raw
        .parse::<sqlx::postgres::PgConnectOptions>()
        .map_err(|_| anyhow::anyhow!("invalid PostgreSQL configuration"))?;
    Ok((pg.get_database().context("database required")?.into(), pg.get_username().into()))
}
pub(super) fn validate<'a>(
    core: Option<&'a str>,
    hub: Option<&str>,
    vault: Option<&str>,
    maintenance: bool,
) -> Result<&'a str> {
    let primary = target(core).context("Core database configuration")?;
    if !maintenance {
        let hub = target(hub).context("Hub database configuration")?;
        let vault = target(vault).context("Vault database configuration")?;
        for (a, b) in [(&primary, &hub), (&primary, &vault), (&hub, &vault)] {
            ensure!(
                a.0 != b.0 && a.1 != b.1,
                "Core, Hub and Vault require separate PostgreSQL database names and login roles"
            );
        }
    }
    core.context("Core database required")
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn require_three_stores_before_startup() {
        let c = Some("postgres://core@db/core");
        let h = Some("postgresql://hub@db/hub");
        let v = Some("postgres://vault@db/vault");
        assert!(validate(c, h, v, false).is_ok());
        assert!(validate(c, None, None, true).is_ok());
        for bad in [
            None,
            Some(""),
            Some("sqlite::memory:"),
            Some("postgres://db/"),
            Some("postgres://core@db/other"),
            Some("postgres://other@db/core"),
            Some("postgres://other@db/other?dbname=core"),
        ] {
            assert!(validate(c, bad, v, false).is_err());
        }
        assert!(validate(None, h, v, false).is_err());
        assert!(validate(c, h, None, false).is_err());
        assert!(validate(c, h, h, false).is_err());
    }
    #[test]
    fn diagnostics_do_not_include_input() {
        let err = validate(Some("postgres://private-fixture@db:bad/core"), None, None, true).unwrap_err();
        assert!(!format!("{err:#}").contains("private-fixture"));
    }
}
