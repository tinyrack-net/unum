//! Test-only PostgreSQL databases. Never use the deployment DATABASE_URL.
use anyhow::{Context, Result, ensure};
use sqlx::{AssertSqlSafe, Connection, PgConnection};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::OnceLock,
};
use tokio::sync::Mutex;

pub async fn fresh() -> Result<String> {
    let url = std::env::var("UNUM_TEST_CLUSTER_URL")
        .context("start a private test cluster using tools/pg-capsule-fixture/workspace.py")?;
    let (prefix, suffix) = url.split_once("/unum_test?").context("invalid disposable test URL")?;
    ensure!(
        prefix.starts_with("postgres://unum_test@localhost:")
            && suffix.starts_with("host=/tmp/unum-workspace-")
            && suffix.ends_with("/s&sslmode=disable")
            && !suffix.contains("..")
            && suffix.matches('&').count() == 1,
        "private fixture required"
    );
    let mut admin = PgConnection::connect(&url).await?;
    let verified:bool=sqlx::query_scalar("SELECT current_database()='unum_test' AND session_user='unum_test' AND inet_server_addr() IS NULL AND rolcreatedb AND NOT rolsuper AND NOT rolcreaterole AND to_regclass('public.unum_disposable') IS NOT NULL FROM pg_roles WHERE rolname=current_user").fetch_one(&mut admin).await?;
    ensure!(verified, "refusing non-fixture cluster");
    let db = format!("test_{}", uuid::Uuid::new_v4().simple());
    sqlx::query(AssertSqlSafe(format!("CREATE DATABASE {db} OWNER unum TEMPLATE template0")))
        .execute(&mut admin)
        .await?;
    admin.close().await?;
    let owner = prefix.replacen("unum_test@", "unum@", 1);
    let url = format!("{owner}/{db}?{suffix}");
    let mut conn = PgConnection::connect(&url).await?;
    let ordinary_owner: bool = sqlx::query_scalar(
        "SELECT r.rolname=current_user AND NOT r.rolsuper AND NOT r.rolcreatedb AND NOT r.rolcreaterole
         FROM pg_database d JOIN pg_roles r ON d.datdba=r.oid WHERE d.datname=current_database()",
    )
    .fetch_one(&mut conn)
    .await?;
    ensure!(ordinary_owner, "test database requires ordinary owner");
    sqlx::query("CREATE FUNCTION public.unum_test_fail() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION USING MESSAGE=TG_ARGV[0]; END $$").execute(&mut conn).await?;
    conn.close().await?;
    Ok(url)
}

/// Reopening the same test directory within one process reuses its database.
pub async fn for_path(path: &Path) -> Result<String> {
    static DBS: OnceLock<Mutex<HashMap<PathBuf, String>>> = OnceLock::new();
    let mut dbs = DBS.get_or_init(Default::default).lock().await;
    if let Some(url) = dbs.get(path) {
        return Ok(url.clone());
    }
    let url = fresh().await?;
    dbs.insert(path.to_owned(), url.clone());
    Ok(url)
}
