//! Disposable, private SQLite image. No server DB handle, filesystem or SQL host call.
use anyhow::{Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use rusqlite::{
    Connection, MAIN_DB, PrepFlags,
    config::DbConfig,
    hooks::{AuthAction, AuthContext, Authorization},
    limits::Limit::*,
    params_from_iter,
    types::{Value as Param, ValueRef},
};
use serde_json::{Value, json};
use std::time::{Duration, Instant};

const MAX_BYTES: usize = 256 * 1024;
pub(super) struct Database {
    conn: Connection,
    remaining: usize,
    failed: bool,
    dirty: bool,
}

fn authorize(context: AuthContext<'_>, writable: bool) -> Authorization {
    use AuthAction::*;
    let ok = match context.action {
        Select | Read { .. } => true,
        Function { function_name } => matches!(
            function_name.to_ascii_lowercase().as_str(),
            "abs"
                | "avg"
                | "coalesce"
                | "count"
                | "date"
                | "datetime"
                | "ifnull"
                | "instr"
                | "length"
                | "like"
                | "lower"
                | "max"
                | "min"
                | "nullif"
                | "round"
                | "strftime"
                | "substr"
                | "sum"
                | "time"
                | "total"
                | "trim"
                | "unixepoch"
                | "upper"
                | "current_timestamp"
        ),
        Insert { .. }
        | Update { .. }
        | Delete { .. }
        | CreateTable { .. }
        | CreateIndex { .. }
        | Reindex { .. }
        | DropIndex { .. }
        | DropTable { .. } => writable,
        _ => false,
    };
    if ok && context.accessor.is_none() && context.database_name.is_none_or(|v| v == "main") {
        Authorization::Allow
    } else {
        Authorization::Deny
    }
}

impl Database {
    pub fn open(image: &str, writable: bool) -> Result<Self> {
        let mut conn = Connection::open_in_memory()?;
        if !image.is_empty() {
            let data = STANDARD.decode(image)?;
            ensure!(data.len() <= MAX_BYTES && data.starts_with(b"SQLite format 3\0"), "invalid pod DB");
            conn.deserialize_read_exact(MAIN_DB, data.as_slice(), data.len(), !writable)?;
        }
        conn.set_db_config(DbConfig::SQLITE_DBCONFIG_DEFENSIVE, true)?;
        conn.set_db_config(DbConfig::SQLITE_DBCONFIG_TRUSTED_SCHEMA, false)?;
        conn.execute_batch("PRAGMA hard_heap_limit=16777216; PRAGMA temp_store=MEMORY; PRAGMA foreign_keys=ON; PRAGMA page_size=4096; PRAGMA max_page_count=64;")?;
        for (limit, value) in [
            (SQLITE_LIMIT_ATTACHED, 0),
            (SQLITE_LIMIT_LENGTH, 65536),
            (SQLITE_LIMIT_SQL_LENGTH, 8192),
            (SQLITE_LIMIT_COLUMN, 64),
            (SQLITE_LIMIT_EXPR_DEPTH, 32),
            (SQLITE_LIMIT_COMPOUND_SELECT, 8),
            (SQLITE_LIMIT_VARIABLE_NUMBER, 64),
            (SQLITE_LIMIT_VDBE_OP, 10000),
            (SQLITE_LIMIT_LIKE_PATTERN_LENGTH, 128),
            (SQLITE_LIMIT_WORKER_THREADS, 0),
            (SQLITE_LIMIT_TRIGGER_DEPTH, 0),
        ] {
            conn.set_limit(limit, value)?;
        }
        let start = Instant::now();
        let mut ticks = 0;
        conn.progress_handler(
            1000,
            Some(move || {
                ticks += 1;
                ticks > 500 || start.elapsed() > Duration::from_secs(2)
            }),
        )?;
        conn.authorizer(Some(move |ctx: AuthContext<'_>| authorize(ctx, writable)))?;
        Ok(Self { conn, remaining: 32, failed: false, dirty: false })
    }
    pub fn call(&mut self, sql: &str, params: &str) -> Result<String> {
        ensure!(!self.failed, "aborted pod SQL");
        self.failed = true;
        ensure!(
            self.remaining > 0 && !sql.contains('\0') && sql.len() <= 8192 && params.len() <= 65536,
            "pod SQL limit"
        );
        self.remaining -= 1;
        let args = serde_json::from_str::<Vec<Value>>(params)?
            .into_iter()
            .map(|v| {
                Ok(match v {
                    Value::String(s) => Param::Text(s),
                    Value::Bool(b) => Param::Integer(i64::from(b)),
                    Value::Number(n) => {
                        if let Some(i) = n.as_i64() {
                            Param::Integer(i)
                        } else {
                            Param::Real(n.as_f64().unwrap())
                        }
                    }
                    Value::Null => Param::Null,
                    _ => bail!("expected scalar parameters"),
                })
            })
            .collect::<Result<Vec<_>>>()?;
        let mut stmt = self.conn.prepare_with_flags(sql, PrepFlags::SQLITE_PREPARE_NO_VTAB)?;
        let write = !stmt.readonly();
        let before = self.conn.total_changes();
        let columns = stmt.column_names().map(str::to_owned).collect::<Vec<_>>();
        let mut rows = stmt.query(params_from_iter(args))?;
        let mut results = Vec::new();
        let mut bytes = 0;
        while let Some(row) = rows.next()? {
            ensure!(results.len() < 256, "too many rows");
            let mut record = serde_json::Map::new();
            for (i, name) in columns.iter().enumerate() {
                let v = match row.get_ref(i)? {
                    ValueRef::Null => Value::Null,
                    ValueRef::Integer(n) => json!(n),
                    ValueRef::Real(x) => json!(x),
                    ValueRef::Text(s) => Value::String(std::str::from_utf8(s)?.into()),
                    ValueRef::Blob(_) => bail!("binary columns are unsupported"),
                };
                ensure!(record.insert(name.clone(), v).is_none(), "duplicate column name");
            }
            bytes += serde_json::to_vec(&record)?.len();
            ensure!(bytes <= 65536, "query result too large");
            results.push(record);
        }
        self.dirty |= write;
        self.failed = false;
        Ok(json!({"results":results,"meta":{"changes":self.conn.total_changes()-before}}).to_string())
    }
    pub fn finish(&mut self) -> Result<Option<String>> {
        ensure!(!self.failed, "pod SQL failed; changes discarded");
        if !self.dirty {
            return Ok(None);
        }
        // Serialization runs SQLite internal PRAGMAs after JS has finished. Seal the adapter first.
        self.failed = true;
        self.conn.authorizer(None::<fn(AuthContext<'_>) -> Authorization>)?;
        let data = self.conn.serialize(MAIN_DB)?;
        ensure!(data.len() <= MAX_BYTES, "pod DB full");
        Ok(Some(STANDARD.encode(&*data)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn populated() -> Result<String> {
        let mut db = Database::open("", true)?;
        db.call("CREATE TABLE tasks(id INTEGER PRIMARY KEY, title TEXT NOT NULL)", "[]")?;
        db.call("INSERT INTO tasks(title) VALUES (?)", r#"["여행 ' 준비"]"#)?;
        Ok(db.finish()?.unwrap())
    }

    #[test]
    fn snapshot_round_trip_and_isolation() -> Result<()> {
        let image = populated()?;
        let mut db = Database::open(&image, true)?;
        db.call("INSERT INTO tasks(title) VALUES (?)", r#"["pack"]"#)?;
        let next = db.finish()?.unwrap();
        for (image, count) in [(&image, 1), (&next, 2)] {
            let mut read = Database::open(image, false)?;
            let response: Value =
                serde_json::from_str(&read.call("SELECT title FROM tasks ORDER BY id", "[]")?)?;
            assert_eq!(response["results"][0]["title"], "여행 ' 준비");
            assert_eq!(response["results"].as_array().unwrap().len(), count);
            assert!(read.finish()?.is_none());
            assert!(read.call("DELETE FROM tasks", "[]").is_err());
        }
        let mut fresh = Database::open("", false)?;
        assert!(fresh.call("SELECT * FROM tasks", "[]").is_err());
        Ok(())
    }

    #[test]
    fn disallowed_actions_abort_the_whole_proposal() -> Result<()> {
        let image = populated()?;
        for sql in [
            "ATTACH ':memory:' AS other",
            "PRAGMA user_version",
            "BEGIN",
            "CREATE TEMP TABLE foo(id)",
            "CREATE VIEW v AS SELECT * FROM tasks",
            "SELECT * FROM settings",
            "SELECT * FROM pods",
            "SELECT 1; SELECT 2",
            "SELECT zeroblob(20)",
            "SELECT ?65",
            "SELECT NULL AS a, 1 AS a",
        ] {
            let mut db = Database::open(&image, true)?;
            db.call("DELETE FROM tasks", "[]")?;
            assert!(db.call(sql, "[]").is_err(), "{sql}");
            assert!(db.finish().is_err());
        }
        Ok(())
    }

    #[test]
    fn query_budget_and_rows_are_bounded() -> Result<()> {
        let mut db = Database::open("", true)?;
        for _ in 0..32 {
            db.call("SELECT 1", "[]")?;
        }
        assert!(db.call("SELECT 1", "[]").is_err());
        let mut db = Database::open("", true)?;
        db.call("CREATE TABLE t(n)", "[]")?;
        db.call("INSERT INTO t VALUES(1),(2),(3),(4),(5)", "[]")?;
        assert!(db.call("SELECT a.n FROM t a,t b,t c,t d", "[]").is_err());
        assert!(db.finish().is_err());
        Ok(())
    }
}
