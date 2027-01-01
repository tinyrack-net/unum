use super::*;
use crate::runtime::pods::Access;
use crate::test_app::TestApp;
use unum_proto::pods::{PodHttpInput, PodRequest, PodSource};

const SERVER: &str = r#"export default {async fetch(request,{db}) {
    switch (new URL(request.url).pathname) {
        case '/api/setup':
            await db.migrate(1,'CREATE TABLE items(id bigint primary key)');
            return Response.json(true);
        case '/api/write':
            await db.execute('INSERT INTO items(id) VALUES($1)',[42]);
            return Response.json(true);
        case '/api/read':
            return Response.json(await db.query('SELECT id FROM items'));
        default: return new Response(null,{status:404});
    }
}}"#;

async fn request(app: &crate::UserScope, id: &str, path: &str, generation: i64) -> Result<Value> {
    let input = PodHttpInput {
        revision: 1,
        generation: Some(generation),
        request: PodRequest {
            method: if path == "read" { "GET" } else { "POST" }.into(),
            path: format!("/api/{path}"),
            content_type: None,
            body: None,
        },
    };
    let policy = app.store.policy().await?;
    let out = Box::pin(app.runtime.pod_http(app, id, input, Access::Owner(&policy))).await?;
    assert_eq!(out.response.status, 200, "{id}/{path}: {}", out.response.body);
    Ok(serde_json::from_str(&out.response.body)?)
}

// Exercise PostgreSQL ACLs directly, independently of the guest SQL validator.
async fn check_guest(role: &str, sid: &str) -> Result<()> {
    let config = Config::load()?;
    let options = config.options(role);
    let mut guest = PgConnection::connect_with(&options).await?;
    let executable: bool = sqlx::query_scalar(
        "SELECT EXISTS(SELECT FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
         WHERE n.nspname='unum_broker' AND p.proname IN ('issue','issue_scram','fence')
         AND has_function_privilege(p.oid,'EXECUTE'))",
    )
    .fetch_one(&mut guest)
    .await?;
    assert!(!executable, "{role} has broker EXECUTE");
    for (sql, target) in [
        ("SELECT unum_broker.issue($1::text::uuid)", Uuid::new_v4().to_string()),
        ("SELECT unum_broker.fence($1::text::uuid)", sid.to_owned()),
    ] {
        let error = sqlx::query(sql).bind(target).execute(&mut guest).await.unwrap_err();
        assert_eq!(
            error.as_database_error().and_then(|e| e.code()).as_deref(),
            Some("42501"),
            "{role}: {sql}"
        );
    }
    let error = sqlx::query("SELECT 1 FROM unum_broker.issued").execute(&mut guest).await.unwrap_err();
    assert_eq!(error.as_database_error().and_then(|e| e.code()).as_deref(), Some("42501"));
    guest.close().await?;
    Ok(())
}

async fn logins(db: &crate::db::Db, sid: &str) -> Result<Vec<(String, bool)>> {
    Ok(sqlx::query_as(
        "SELECT r.rolname::text, r.rolcanlogin FROM pg_roles r
         JOIN public.unum_role_reservations v ON v.role_name=r.rolname::text
         WHERE v.store_id=$1 ORDER BY v.role_name",
    )
    .bind(sid)
    .fetch_all(&db.pool)
    .await?)
}

#[tokio::test]
#[ignore = "requires fresh tools/pg-capsule-fixture/fixture.py with role broker"]
async fn native_managed_roles() -> Result<()> {
    let url = std::env::var("UNUM_TEST_PG_CORE")?;
    ensure!(
        url.starts_with("postgres://core@localhost:") && url.contains("/lab?host=/tmp/unum-pg-"),
        "isolated fixture only"
    );
    crate::runtime::pg_store::configure(&url, None)?;
    exercise(&url).await
}
async fn exercise(url: &str) -> Result<()> {
    let test = TestApp::open(url, None).await?;
    let app = &test.app;
    let db = &app.store.db;
    let owner = db.owner.to_string();
    assert!(
        sqlx::query_scalar::<_, bool>("SELECT to_regclass('public.unum_conversion') IS NULL")
            .fetch_one(&db.pool)
            .await?
    );
    assert!(sqlx::query_scalar::<_, bool>(
        "SELECT current_user='core' AND NOT rolsuper AND NOT rolcreaterole
         AND NOT pg_has_role(current_user,'unum_role_admin','SET')
         AND NOT has_table_privilege(current_user,'unum_broker.issued','SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
         AND (SELECT relowner='unum_role_admin'::regrole FROM pg_class WHERE oid='unum_broker.issued'::regclass)
         FROM pg_roles WHERE rolname=current_user",
    ).fetch_one(&db.pool).await?);

    let mut denied = db.pool.begin().await?;
    let error =
        sqlx::query("CREATE ROLE unum_fixture_denied NOLOGIN").execute(&mut *denied).await.unwrap_err();
    assert_eq!(error.as_database_error().and_then(|e| e.code()).as_deref(), Some("42501"));
    denied.rollback().await?;
    let unknown =
        sqlx::query("SELECT unum_broker.fence(gen_random_uuid())").execute(&db.pool).await.unwrap_err();
    assert_eq!(unknown.as_database_error().and_then(|e| e.code()).as_deref(), Some("42501"));
    for id in ["a", "b"] {
        let source: PodSource = serde_json::from_value(json!({
            "id":id, "title":"Managed", "revision":0,
            "files": {"server.js":SERVER, "capsule.json":json!({"database":true,"tools":{}}).to_string()}
        }))?;
        app.runtime.put_pod(source, false).await?;
        if id == "a" {
            maintenance(db, &["provision".into(), owner.clone(), id.into()]).await?;
        } else {
            let stamp = app.runtime.snapshot(id).await?.generation;
            let open = |read_only| {
                Session::bind(db, id, read_only, app.runtime.control.policy(), &app.runtime.control, &stamp)
            };
            assert!(open(true).await.is_err());
            let unselected: bool = sqlx::query_scalar(
                "SELECT active_pg_store_id IS NULL FROM capsule_projects WHERE owner_id=$1 AND id=$2",
            )
            .bind(&owner)
            .bind(id)
            .fetch_one(&db.pool)
            .await?;
            assert!(unselected);
            let (first, second) = tokio::join!(Box::pin(open(false)), Box::pin(open(false)));
            assert_eq!(first?.binding.store, second?.binding.store);
        }
    }
    let store = async |id: &str| -> Result<String> {
        Ok(sqlx::query_scalar(
            "SELECT active_pg_store_id FROM public.capsule_projects WHERE owner_id=$1 AND id=$2",
        )
        .bind(&owner)
        .bind(id)
        .fetch_one(&db.pool)
        .await?)
    };
    let sid = store("a").await?;
    let other = store("b").await?;
    assert_ne!(sid, other);
    let roles = logins(db, &sid).await?;
    let preserved = logins(db, &other).await?;
    assert_eq!(roles.len(), 3);
    assert_eq!(preserved.len(), 3);
    for (role, enabled) in roles.iter().chain(&preserved) {
        assert!(*enabled);
        check_guest(role, &sid).await?;
    }

    // Include unreserved roles: a failed provision must not leak orphan logins.
    let inventory = async || {
        sqlx::query_as::<_, (String, i64, i64)>(
            "SELECT string_agg(oid::text, ',' ORDER BY oid),
             (SELECT count(*) FROM public.unum_capsule_stores),
             (SELECT count(*) FROM public.unum_role_reservations) FROM pg_roles",
        )
        .fetch_one(&db.pool)
        .await
    };
    let before = inventory().await?;
    assert_eq!((before.1, before.2), (2, 6));
    // The broker and the Core catalog share the transaction, even when a
    // caller fails after role creation but before reserving the namespace.
    let mut interrupted = db.pool.begin().await?;
    sqlx::query("SELECT unum_broker.issue(gen_random_uuid())").execute(&mut *interrupted).await?;
    interrupted.rollback().await?;
    assert_eq!(inventory().await?, before);
    let duplicate = sqlx::query("SELECT unum_broker.issue($1::text::uuid)")
        .bind(&sid)
        .execute(&db.pool)
        .await
        .unwrap_err();
    assert_eq!(duplicate.as_database_error().and_then(|e| e.code()).as_deref(), Some("42501"));
    assert!(maintenance(db, &["provision".into(), owner.clone(), "a".into()]).await.is_err());
    assert_eq!(inventory().await?, before);
    assert_eq!(store("a").await?, sid);
    for id in ["a", "b"] {
        assert_eq!(request(app, id, "setup", 0).await?, json!(true));
        assert_eq!(request(app, id, "read", 1).await?, json!([]));
        assert_eq!(request(app, id, "write", 1).await?, json!(true));
        assert_eq!(request(app, id, "read", 2).await?, json!([{"id":42}]));
    }

    // Simulate a replacement generation without deleting either project's data.
    let mut tx = db.pool.begin().await?;
    let retired = sqlx::query(
        "UPDATE public.unum_capsule_stores SET state='retired' WHERE store_id=$1 AND state='active'",
    )
    .bind(&sid)
    .execute(&mut *tx)
    .await?;
    assert_eq!(retired.rows_affected(), 1);
    let changed = sqlx::query(
        "UPDATE public.capsule_projects SET active_pg_store_id=NULL, epoch=$3
         WHERE owner_id=$1 AND id='a' AND active_pg_store_id=$2",
    )
    .bind(&owner)
    .bind(&sid)
    .bind(Uuid::new_v4().to_string())
    .execute(&mut *tx)
    .await?;
    assert_eq!(changed.rows_affected(), 1);
    tx.commit().await?;
    assert!(logins(db, &sid).await?.iter().all(|(_, enabled)| !*enabled));
    retire::retire(db, &sid).await?;
    let fenced: Vec<_> = roles.into_iter().map(|(role, _)| (role, false)).collect();
    assert_eq!(logins(db, &sid).await?, fenced);
    let cfg = Config::load()?;
    for (name, _) in &fenced {
        let opts = cfg.options(name);
        let err = PgConnection::connect_with(&opts).await.err().context("fenced login succeeded")?;
        assert_eq!(err.as_database_error().and_then(|e| e.code()).as_deref(), Some("28000"));
    }
    assert_eq!(store("b").await?, other);
    assert_eq!(logins(db, &other).await?, preserved);
    assert_eq!(request(app, "b", "read", 2).await?, json!([{"id":42}]));
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
#[ignore = "tools/pg-capsule-fixture/fixture.py --tls only"]
async fn native_tls_scram() -> Result<()> {
    let dir = std::path::PathBuf::from(std::env::var("UNUM_LAB_TLS_DIR")?);
    ensure!(
        dir.parent() == Some(std::path::Path::new("/tmp"))
            && dir.file_name().unwrap().to_string_lossy().starts_with("unum-pg-")
    );
    let port = std::env::var("UNUM_TEST_PG_PORT")?.parse::<u16>()?;
    let mut auth = String::new();
    std::io::stdin().read_line(&mut auth)?;
    let auth = auth.trim();
    ensure!(auth.len() == 64 && auth.bytes().all(|b| b.is_ascii_hexdigit()));
    let ca = dir.join("ca.pem");
    let key = rand::random();
    let path = dir.join("capsule-test.key");
    let key: [u8; 32] = key;
    {
        use std::io::Write;
        std::fs::File::create_new(&path)?.write_all(&key)?;
    }
    let url = format!(
        "postgres://core:{auth}@lab.invalid:{port}/lab?hostaddr=127.0.0.1&sslmode=verify-full&sslrootcert={}",
        ca.display()
    );
    assert!(configure(&url.replace("verify-full", "require"), Some(&path)).is_err());
    assert!(configure(&url, None).is_err());
    configure(&url, Some(&path))?;
    exercise(&url).await?;
    let db = crate::db::Db::connect(&url).await?;
    let role: String =
        sqlx::query_scalar("SELECT reader FROM unum_capsule_stores WHERE capsule='b' AND state='active'")
            .fetch_one(&db.pool)
            .await?;
    for (name, file) in [("wrong.invalid", ca), ("lab.invalid", dir.join("other.pem"))] {
        let cfg = Config::tls_lab(port, name, file, &key);
        let err =
            PgConnection::connect_with(&cfg.options(&role)).await.err().context("invalid TLS accepted")?;
        ensure!(
            err.as_database_error().is_none(),
            "unexpected database response before certificate verification"
        );
    }
    Ok(())
}
