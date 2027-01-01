//! Opt-in PostgreSQL execution. No privileged connection ever executes guest SQL.
//! Each transaction owns its physical connection; drop cannot return a session to a pool.
mod provision;
mod retire;
mod validate;
pub(super) const STATEMENT_BYTES: usize = 64 * 1024;
pub(super) const MAX_TOKENS: usize = 256;
pub(super) const MAX_DEPTH: i32 = 10;
pub(super) const PARSER_DEPTH: usize = 16;
pub(super) const CURSOR_ROWS: usize = 128;
use super::{Reply, access};
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use sqlx::{
    Arguments, AssertSqlSafe, Connection, PgConnection, Row,
    postgres::{PgArguments, PgConnectOptions},
};
use std::{
    collections::BTreeMap,
    time::{Duration, Instant},
};
use unum_proto::runtime::{ResourcePolicy, RuntimeFault};
use uuid::Uuid;

/// Offline maintenance only: no model-facing route and no role names in source.
pub(crate) async fn maintenance(db: &crate::db::Db, args: &[String]) -> Result<()> {
    match args {
        [op, owner, id] if op == "provision" => {
            let scoped = db.scoped(Uuid::parse_str(owner)?);
            let store = provision::enroll(&scoped, id, None).await?;
            println!("Provisioned capsule store {store}");
        }
        [op, owner, store] if op == "retire" => {
            let scoped = db.scoped(Uuid::parse_str(owner)?);
            println!("{}", retire::retire(&scoped, store).await?);
        }
        _ => anyhow::bail!("expected provision OWNER_ID CAPSULE or retire OWNER_ID STORE_ID"),
    }
    Ok(())
}

fn fault(code: &str) -> RuntimeFault {
    RuntimeFault { code: code.into(), actual: None, limit: None, unit: None }
}
fn safe(error: sqlx::Error) -> anyhow::Error {
    let code = match error.as_database_error().and_then(|e| e.code()).as_deref() {
        Some("42501") => "SQL_DENIED",
        Some("25006") => "SQL_READ_ONLY",
        Some("40001" | "40P01") => "SQL_CONFLICT",
        Some("57014" | "55P03") => "SQL_TIMEOUT",
        Some("53100") => "SQL_DISK_FULL",
        Some(c) if c.starts_with("23") => "SQL_CONSTRAINT",
        Some(c) if c.starts_with("42") || c.starts_with("22") => "SQL_INVALID",
        _ => "SQL_UNAVAILABLE",
    };
    fault(code).into()
}
fn arguments(input: &Value) -> Result<PgArguments> {
    let mut args = PgArguments::default();
    for item in input.as_array().context("expected SQL arguments")? {
        match item {
            Value::Null => args.add(None::<String>),
            Value::Bool(v) => args.add(*v),
            Value::String(v) => args.add(v.clone()),
            Value::Number(v) if v.is_i64() => args.add(v.as_i64().unwrap()),
            Value::Number(n) => args.add(n.as_f64().ok_or_else(|| fault("SQL_INVALID"))?),
            v => args.add(sqlx::types::Json(v.clone())),
        }
        .map_err(|_| fault("SQL_INVALID"))?;
    }
    Ok(args)
}
mod transport;
use transport::Config;
pub(crate) fn configure(url: &str, key_file: Option<&std::path::Path>) -> Result<()> {
    Config::configure(url, key_file)
}
#[derive(Clone)]
struct Binding {
    host: String,
    config: Config,
    store: String,
    namespace: String,
    role: String,
    migrator: String,
}
fn valid_ident(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 63
        && s.bytes().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'_')
}
pub(super) fn requested(files: &BTreeMap<String, String>) -> bool {
    files
        .get("capsule.json")
        .and_then(|s| serde_json::from_str::<Value>(s).ok())
        .is_some_and(|v| v["database"] == true)
}
pub(super) struct Session {
    binding: Binding,
    conn: Option<Box<PgConnection>>,
    permit: Option<super::control::ConnectionPermit>,
    control: std::sync::Arc<super::control::Control>,
    read_only: bool,
    policy: ResourcePolicy,
    calls: u64,
    elapsed: Duration,
    savepoint: bool,
    cursor: Option<String>,
    dirty: bool,
}
impl Session {
    pub(super) async fn bind(
        db: &crate::db::Db,
        id: &str,
        read_only: bool,
        policy: ResourcePolicy,
        control: &std::sync::Arc<super::control::Control>,
        stamp: &str,
    ) -> Result<Self> {
        let config = Config::load()?;
        let a = access::load_db(db, id).await?;
        let mut conn = db.pool.acquire().await.map_err(safe)?;
        let host:String=sqlx::query_scalar("SELECT extract(epoch FROM pg_postmaster_start_time())::text||':'||coalesce(host(inet_server_addr()),'') WHERE current_user=session_user AND session_user='core' AND (coalesce(host(inet_server_addr()),'')=$2 OR ($2='tls' AND EXISTS(SELECT FROM pg_stat_ssl WHERE pid=pg_backend_pid() AND ssl))) AND current_setting('port')=$1 AND current_database()::text=$3").bind(config.port.to_string()).bind(config.addr()).bind(&config.database).fetch_one(&mut *conn).await.map_err(safe)?;
        let scope = access::account_scope(&mut conn, &db.owner.to_string(), &a).await?;
        let lookup = || {
            sqlx::query("SELECT r.store_id,r.namespace,r.reader,r.writer,r.migrator FROM unum_capsule_stores r JOIN capsule_projects p ON p.owner_id=r.owner_id AND p.id=r.capsule AND p.epoch=r.epoch WHERE r.owner_id=$1 AND r.capsule=$2 AND r.account_scope=$3 AND r.state='active' AND current_database()::text=$4 AND p.active_pg_store_id=r.store_id AND p.epoch||':'||p.revision||':'||p.generation=$5")
            .bind(db.owner.to_string()).bind(id).bind(&scope).bind(&config.database).bind(stamp)
        };
        let row = lookup().fetch_optional(&mut *conn).await.map_err(safe)?;
        drop(conn);
        let row = match row {
            Some(row) => row,
            None if !read_only => {
                // Never upgrade a legacy image or allocate for GET.
                Box::pin(provision::enroll_checked(db, id, None, Some((stamp, &scope)))).await.map_err(
                    |e| e.downcast::<RuntimeFault>().unwrap_or_else(|_| fault("SQL_STORE_UNBOUND")),
                )?;
                lookup()
                    .fetch_optional(&db.pool)
                    .await
                    .map_err(safe)?
                    .ok_or_else(|| fault("SQL_STORE_UNBOUND"))?
            }
            None => return Err(fault("SQL_STORE_UNBOUND").into()),
        };
        let store: String = row.try_get("store_id").map_err(safe)?;
        let namespace: String = row.try_get("namespace").map_err(safe)?;
        let reader: String = row.try_get("reader").map_err(safe)?;
        let writer: String = row.try_get("writer").map_err(safe)?;
        let migrator: String = row.try_get("migrator").map_err(safe)?;
        ensure!(
            Uuid::parse_str(&store).is_ok()
                && [&namespace, &reader, &writer, &migrator].into_iter().all(|s| valid_ident(s)),
            fault("SQL_DENIED")
        );
        let role = if read_only { reader.clone() } else { writer.clone() };
        Ok(Self {
            binding: Binding { host, config, store, namespace, role, migrator },
            conn: None,
            permit: None,
            control: control.clone(),
            read_only,
            policy,
            calls: 0,
            elapsed: Duration::ZERO,
            savepoint: false,
            cursor: None,
            dirty: false,
        })
    }
    pub(super) fn external(&self, frame: &unum_proto::runtime::Frame) -> Result<()> {
        use unum_proto::runtime::Frame;
        ensure!(
            !self.active()
                || matches!(
                    frame,
                    Frame::Db(_) | Frame::ViewBody { .. } | Frame::Push { .. } | Frame::Finish { .. }
                ),
            fault("SQL_EXTERNAL_WAIT")
        );
        Ok(())
    }
    pub(super) fn active(&self) -> bool {
        self.conn.is_some()
    }
    pub(super) fn dirty(&self) -> bool {
        self.dirty
    }
    pub(super) fn install(req: &mut unum_proto::runtime::Execution) {
        req.code = req.code.replacen(include_str!("capsule_db.js"), include_str!("pg_db.js"), 1);
        req.capsule = true;
        req.pg_host = true;
    }
    async fn start(&mut self, migration: bool) -> Result<()> {
        if self.active() {
            ensure!(!migration || self.binding.role == self.binding.migrator, fault("SQL_DENIED"));
            return Ok(());
        }
        let permit = self.control.acquire_connection().inspect_err(|e| self.control.report(e))?;
        let b = &mut self.binding;
        if migration {
            ensure!(!self.read_only, fault("SQL_READ_ONLY"));
            b.role.clone_from(&b.migrator);
        }
        let options = b.config.options(&b.role);
        let mut conn = tokio::time::timeout(
            Duration::from_secs(self.policy.connect_seconds),
            PgConnection::connect_with(&options),
        )
        .await
        .map_err(|_| fault("SQL_TIMEOUT"))?
        .map_err(safe)?;
        let valid:bool=sqlx::query_scalar("SELECT current_user=session_user AND current_user::text=$1 AND extract(epoch FROM pg_postmaster_start_time())::text||':'||coalesce(host(inet_server_addr()),'')=$2 AND (coalesce(host(inet_server_addr()),'')=$3 OR ($3='tls' AND EXISTS(SELECT FROM pg_stat_ssl WHERE pid=pg_backend_pid() AND ssl))) AND current_database()::text=$4 AND NOT (rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls) AND NOT has_database_privilege(current_database(),'TEMP') AND NOT has_schema_privilege('public','CREATE') AND NOT EXISTS (SELECT FROM pg_auth_members WHERE member=pg_roles.oid) FROM pg_roles WHERE rolname=session_user").bind(&b.role).bind(&b.host).bind(b.config.addr()).bind(&b.config.database).fetch_one(&mut conn).await.map_err(safe)?;
        ensure!(valid, fault("SQL_DENIED"));
        sqlx::query(if self.read_only {
            "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY"
        } else {
            "BEGIN ISOLATION LEVEL REPEATABLE READ"
        })
        .execute(&mut conn)
        .await
        .map_err(safe)?;
        sqlx::query("SELECT set_config('search_path',$1,true),set_config('standard_conforming_strings','on',true),set_config('idle_in_transaction_session_timeout',$2,true)").bind(format!("{},pg_catalog",b.namespace)).bind(format!("{}s",self.policy.active_seconds)).execute(&mut conn).await.map_err(safe)?;
        let ok: bool = sqlx::query_scalar("SELECT current_schema()::text=$1")
            .bind(&b.namespace)
            .fetch_one(&mut conn)
            .await
            .map_err(safe)?;
        ensure!(ok, fault("SQL_DENIED"));
        self.conn = Some(Box::new(conn));
        self.permit = Some(permit);
        Ok(())
    }
    pub(super) async fn call(&mut self, frame: Value) -> Result<Reply> {
        self.calls += 1;
        if self.policy.sql_calls != 0 && self.calls > self.policy.sql_calls {
            return Err(RuntimeFault {
                code: "SQL_CALL_LIMIT".into(),
                actual: Some(self.calls),
                limit: Some(self.policy.sql_calls),
                unit: Some("calls".into()),
            }
            .into());
        }
        let max = if self.policy.sql_millis == 0 {
            self.policy.active_seconds * 1000
        } else {
            self.policy.sql_millis.min(self.policy.active_seconds * 1000)
        };
        let remaining =
            Duration::from_millis(max).checked_sub(self.elapsed).ok_or_else(|| fault("SQL_TIMEOUT"))?;
        let now = Instant::now();
        let result = tokio::time::timeout(remaining, self.operation(frame, remaining))
            .await
            .map_err(|_| fault("SQL_TIMEOUT"))??;
        self.elapsed += now.elapsed();
        Ok(Reply::Data(json!({"value":result})))
    }
    async fn operation(&mut self, frame: Value, remaining: Duration) -> Result<Value> {
        let op = frame["op"].as_str().ok_or_else(|| fault("SQL_INVALID"))?;
        let sql = if matches!(op, "open" | "query" | "one" | "execute" | "migrate") {
            let raw = frame["sql"].as_str().ok_or_else(|| fault("SQL_INVALID"))?;
            RuntimeFault::check_bytes("SQL_TEXT_LIMIT", raw.len(), STATEMENT_BYTES)?;
            let raw = raw.to_owned();
            let mode = op.to_owned();
            tokio::task::spawn_blocking(move || validate::validate(&raw, &mode))
                .await
                .map_err(|_| fault("SQL_INVALID"))?
                .map_err(|error| {
                    if let Some(limit) = error.downcast_ref::<validate::Complexity>() {
                        RuntimeFault {
                            code: "SQL_COMPLEXITY".into(),
                            actual: Some(limit.actual),
                            limit: Some(limit.max),
                            unit: Some(limit.unit.into()),
                        }
                    } else {
                        fault("SQL_DENIED")
                    }
                })?
        } else {
            String::new()
        };
        ensure!(!self.read_only || !matches!(op, "execute" | "migrate"), fault("SQL_READ_ONLY"));
        // Never run guest DML with schema-creation privileges, even in the
        // same JS invocation. Install migrations as a separate operation.
        ensure!(
            !self.active() || self.binding.role != self.binding.migrator || op == "migrate",
            fault("SQL_MIGRATION_SCOPE")
        );
        self.start(op == "migrate").await?;
        let conn = self.conn.as_deref_mut().unwrap();
        sqlx::query("SELECT set_config('statement_timeout',$1,true)")
            .bind(format!("{}ms", remaining.as_millis().max(1)))
            .execute(&mut *conn)
            .await
            .map_err(safe)?;
        match op {
            "begin" => {
                ensure!(!self.savepoint, fault("SQL_INVALID"));
                sqlx::query("SAVEPOINT unum_callback").execute(&mut *conn).await.map_err(safe)?;
                self.savepoint = true;
            }
            "commit" | "rollback" => {
                ensure!(self.savepoint && self.cursor.is_none(), fault("SQL_INVALID"));
                if op == "rollback" {
                    sqlx::query("ROLLBACK TO SAVEPOINT unum_callback")
                        .execute(&mut *conn)
                        .await
                        .map_err(safe)?;
                }
                sqlx::query("RELEASE SAVEPOINT unum_callback").execute(&mut *conn).await.map_err(safe)?;
                self.savepoint = false;
            }
            "execute" => {
                let result = sqlx::query_with(AssertSqlSafe(sql), arguments(&frame["params"])?)
                    .execute(&mut *conn)
                    .await
                    .map_err(safe)?;
                self.dirty = true;
                return Ok(json!(result.rows_affected()));
            }
            "query" | "one" | "open" => {
                let limit = if op == "one" { " LIMIT 1" } else { "" };
                let projection =
                    format!("SELECT row_to_json(unum_row)::text FROM ({sql}) AS unum_row{limit}");
                let params = arguments(&frame["params"])?;
                if op == "open" {
                    ensure!(self.cursor.is_none(), fault("SQL_INVALID"));
                    sqlx::query_with(
                        AssertSqlSafe(format!("DECLARE unum_cursor NO SCROLL CURSOR FOR {projection}")),
                        params,
                    )
                    .execute(&mut *conn)
                    .await
                    .map_err(safe)?;
                    let id = Uuid::new_v4().to_string();
                    self.cursor = Some(id.clone());
                    return Ok(json!({"cursor":id}));
                }
                return rows(conn, projection, params).await;
            }
            "next" | "close" => {
                ensure!(
                    self.cursor.is_some() && frame["cursor"].as_str() == self.cursor.as_deref(),
                    fault("SQL_INVALID")
                );
                if op == "next" {
                    let page = rows(
                        conn,
                        format!("FETCH FORWARD {CURSOR_ROWS} FROM unum_cursor"),
                        PgArguments::default(),
                    )
                    .await?;
                    let done = page.as_array().unwrap().len() < CURSOR_ROWS;
                    return Ok(json!({"rows":page,"done":done}));
                }
                sqlx::query("CLOSE unum_cursor").execute(&mut *conn).await.map_err(safe)?;
                self.cursor = None;
            }
            "migrate" => {
                let version =
                    frame["version"].as_i64().filter(|v| *v > 0).ok_or_else(|| fault("SQL_INVALID"))?;
                let digest = super::script_digest(&json!(sql));
                let old: Option<String> =
                    sqlx::query_scalar("SELECT digest FROM unum_migrations WHERE version=$1")
                        .bind(version)
                        .fetch_optional(&mut *conn)
                        .await
                        .map_err(safe)?;
                if let Some(old) = old {
                    ensure!(old == digest, fault("SQL_CONFLICT"));
                    return Ok(json!(false));
                }
                let last: i64 = sqlx::query_scalar("SELECT COALESCE(MAX(version),0) FROM unum_migrations")
                    .fetch_one(&mut *conn)
                    .await
                    .map_err(safe)?;
                ensure!(version == last + 1, fault("SQL_CONFLICT"));
                sqlx::query(AssertSqlSafe(sql)).execute(&mut *conn).await.map_err(safe)?;
                sqlx::query("INSERT INTO unum_migrations(version,digest) VALUES($1,$2)")
                    .bind(version)
                    .bind(digest)
                    .execute(&mut *conn)
                    .await
                    .map_err(safe)?;
                self.dirty = true;
                return Ok(json!(true));
            }
            _ => return Err(fault("SQL_DENIED").into()),
        }
        Ok(Value::Null)
    }
    pub(super) async fn finish(
        mut self,
        stamp: &str,
        policy_revision: u64,
        storage: &BTreeMap<String, Value>,
    ) -> Result<()> {
        ensure!(!self.savepoint && self.cursor.is_none(), fault("SQL_INVALID"));
        if !self.read_only {
            self.start(false).await?;
            let limit = if self.policy.sql_millis == 0 {
                self.policy.active_seconds * 1000
            } else {
                self.policy.sql_millis.min(self.policy.active_seconds * 1000)
            };
            let remaining = limit.saturating_sub(self.elapsed.as_millis() as u64);
            ensure!(remaining > 0, fault("SQL_TIMEOUT"));
            sqlx::query("SELECT set_config('statement_timeout',$1,true)")
                .bind(format!("{remaining}ms"))
                .execute(self.conn.as_deref_mut().unwrap())
                .await
                .map_err(safe)?;
            let kv = serde_json::to_string(storage)?;
            super::catalog::storage(kv.len())?;
            sqlx::query("SELECT unum_api.finish($1,$2,$3,$4)")
                .bind(&self.binding.store)
                .bind(stamp)
                .bind(policy_revision as i64)
                .bind(kv)
                .execute(self.conn.as_deref_mut().unwrap())
                .await
                .map_err(safe)?;
        }
        if let Some(mut conn) = self.conn.take() {
            sqlx::query("COMMIT").execute(&mut *conn).await.map_err(|_| fault("SQL_COMMIT_UNKNOWN"))?;
        }
        Ok(())
    }
}
async fn rows(conn: &mut PgConnection, sql: String, params: PgArguments) -> Result<Value> {
    use futures::TryStreamExt;
    let mut result = Vec::new();
    let mut size = 0usize;
    let mut stream = sqlx::query_with(AssertSqlSafe(sql), params).fetch(conn);
    while let Some(row) = stream.try_next().await.map_err(safe)? {
        let raw: String = row.try_get(0).map_err(safe)?;
        size = size.saturating_add(raw.len() + 1);
        RuntimeFault::check_bytes("SQL_RESULT_LIMIT", size, unum_runtime::limits::OUTPUT)?;
        result.push(serde_json::from_str(&raw).map_err(|_| fault("SQL_INVALID"))?);
    }
    Ok(Value::Array(result))
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod radar_tests;

#[cfg(test)]
mod load_tests;

#[cfg(test)]
mod managed_tests;
