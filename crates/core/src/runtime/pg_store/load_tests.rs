//! Opt-in end-to-end load probe. Timings include disposable JS workers, the
//! host bridge and commit, not just PostgreSQL statement execution.
use super::*;
use crate::{UserScope, runtime::pods::Access, test_app::TestApp};
use unum_proto::pods::{PodHttpInput, PodRequest, PodSource};

const ID: &str = "load";
const BATCH: i64 = 10_000;

// Four ten-row inputs keep each request inside the SQL budget without
// generate_series, a large VALUES list or a privileged data loading path.
const SERVER: &str = r#"export default {async fetch(request,{db}) {
    const [, , route, arg] = new URL(request.url).pathname.split('/');
    switch (route) {
    case 'setup':
        await db.migrate(1,'CREATE TABLE digits(n int primary key)');
        await db.migrate(2,'CREATE TABLE items(id bigint primary key, bucket int not null, title text not null)');
        await db.migrate(3,'CREATE INDEX items_bucket_id ON items(bucket,id)');
        return Response.json(true);
    case 'seed':
        return Response.json(await db.execute('INSERT INTO digits VALUES (0),(1),(2),(3),(4),(5),(6),(7),(8),(9)'));
    case 'batch':
        return Response.json(await db.execute(`INSERT INTO items(id,bucket,title)
            SELECT $1 + d.n*1000 + c.n*100 + b.n*10 + a.n,
                   c.n*100 + b.n*10 + a.n, 'synthetic'
            FROM digits a CROSS JOIN digits b CROSS JOIN digits c CROSS JOIN digits d`, [Number(arg)]));
    case 'summary':
        return Response.json(await db.one('SELECT count(*) AS n,min(id) AS lo,max(id) AS hi FROM items'));
    case 'filter':
        return Response.json(await db.query('SELECT id,title FROM items WHERE bucket=$1 ORDER BY id DESC LIMIT 3',[Number(arg)]));
    case 'update':
        return Response.json(await db.execute('UPDATE items SET title=$1 WHERE bucket=$2',['updated',Number(arg)]));
    case 'cancel':
        await db.execute("UPDATE items SET title='discard' WHERE id=0");
        await db.execute("UPDATE items SET title='discard' WHERE id=1");
        return Response.json(true);
    case 'probe':
        return Response.json(await db.query('SELECT id,title FROM items WHERE id<2 ORDER BY id'));
    default: throw Error('unknown load route');
    }
}}"#;

async fn call(app: &UserScope, generation: i64, method: &str, path: &str) -> Result<Value> {
    let input = PodHttpInput {
        revision: 1,
        generation: Some(generation),
        request: PodRequest {
            method: method.into(),
            path: format!("/api/{path}"),
            content_type: None,
            body: None,
        },
    };
    let policy = app.store.policy().await?;
    let out = Box::pin(app.runtime.pod_http(app, ID, input, Access::Owner(&policy))).await?;
    assert_eq!(out.response.status, 200, "{path}: {}", out.response.body);
    assert_eq!(out.generation, generation + i64::from(method == "POST"), "{path}");
    Ok(serde_json::from_str(&out.response.body)?)
}

async fn session(app: &UserScope, read_only: bool) -> Result<Session> {
    let mut session = Session::bind(
        &app.store.db,
        ID,
        read_only,
        app.runtime.control.policy(),
        &app.runtime.control,
        &app.runtime.snapshot(ID).await?.generation,
    )
    .await?;
    session.start(false).await?;
    Ok(session)
}

async fn cancel_and_recover(app: &UserScope, generation: i64) -> Result<()> {
    // Use the fixture writer to block only the second statement. Observe a
    // real waiter before dropping the caller, not a guessed startup delay.
    let mut blocker = session(app, false).await?;
    let pid: i32 = sqlx::query_scalar("SELECT pg_backend_pid() FROM items WHERE id=1 FOR UPDATE")
        .fetch_one(blocker.conn.as_deref_mut().unwrap())
        .await?;
    let start = Instant::now();
    let waiter = async {
        loop {
            let waiting: i64 = sqlx::query_scalar(
                "SELECT count(*) FROM pg_stat_activity WHERE usename='p_a_write' AND $1=ANY(pg_blocking_pids(pid))",
            ).bind(i64::from(pid)).fetch_one(&app.store.db.pool).await?;
            if waiting > 0 {
                return Ok::<_, anyhow::Error>(());
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    };
    tokio::select! {
        result = Box::pin(call(app, generation, "POST", "cancel")) => anyhow::bail!("unexpected completion before cancellation: {result:?}"),
        ready = tokio::time::timeout(Duration::from_secs(10), waiter) => ready??,
    }
    let blocked = start.elapsed();
    drop(blocker);
    let recovery = Instant::now();
    assert_eq!(
        call(app, generation, "GET", "probe").await?,
        json!([{"id":0,"title":"synthetic"},{"id":1,"title":"synthetic"}])
    );
    // A new writer must acquire the previously modified row too.
    let mut check = session(app, false).await?;
    let rows: Vec<String> = tokio::time::timeout(
        Duration::from_secs(5),
        sqlx::query_scalar("SELECT title FROM items WHERE id<2 FOR UPDATE")
            .fetch_all(check.conn.as_deref_mut().unwrap()),
    )
    .await??;
    assert_eq!(rows, ["synthetic", "synthetic"]);
    eprintln!("load cancel_at={blocked:?} recovery_with_lock_check={:?}", recovery.elapsed());
    Ok(())
}

async fn costs(app: &UserScope, rows: i64) -> Result<()> {
    let mut observer = session(app, true).await?;
    let (total, indexes, filter): (i64, i64, i64) = sqlx::query_as(
        "SELECT pg_total_relation_size('items'),pg_indexes_size('items'),pg_relation_size('items_bucket_id')",
    )
    .fetch_one(observer.conn.as_deref_mut().unwrap())
    .await?;
    assert!(total > indexes && indexes >= filter && filter > 0);
    eprintln!("load rows={rows} total_bytes={total} indexes_bytes={indexes} filter_index_bytes={filter}");
    // Process-wide snapshots; neither child workers nor PostgreSQL are included.
    #[cfg(target_os = "linux")]
    if let Ok(status) = std::fs::read_to_string("/proc/self/status") {
        for line in status.lines().filter(|s| s.starts_with("VmRSS:") || s.starts_with("VmHWM:")) {
            eprintln!("load rows={rows} test_process {line}");
        }
    }
    Ok(())
}

#[tokio::test]
#[ignore = "requires fresh tools/pg-capsule-fixture/fixture.py"]
async fn native_capsule_load() -> Result<()> {
    let socket = std::env::var("UNUM_TEST_PG_SOCKET")?;
    let suffix = socket.strip_prefix("/tmp/unum-pg-").and_then(|s| s.strip_suffix("/s"));
    let url = std::env::var("UNUM_TEST_PG_CORE")?;
    ensure!(
        suffix.is_some_and(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_'))
            && url == format!("postgres://core@localhost:54891/lab?host={socket}&sslmode=disable"),
        "isolated fixture only"
    );
    crate::runtime::pg_store::configure(&url, None)?;
    let test = TestApp::open(&url, None).await?;
    let app = &test.app;
    let source: PodSource = serde_json::from_value(json!({
        "id":ID,"title":"Load","revision":0,"files":{
            "server.js":SERVER,"capsule.json":json!({"database":true,"tools":{}}).to_string()
        }
    }))?;
    app.runtime.put_pod(source, false).await?;
    provision::provision(&app.store.db, ID, ["p_a_read", "p_a_write", "p_a_migrate"]).await?;
    let setup = Instant::now();
    assert_eq!(call(app, 0, "POST", "setup").await?, json!(true));
    assert_eq!(call(app, 1, "POST", "seed").await?, json!(10));
    eprintln!("load setup_and_seed={:?}", setup.elapsed());
    let mut generation = 2;
    let mut loaded = 0;
    for target in [100_000_i64, 1_000_000] {
        let added = target - loaded;
        let start = Instant::now();
        let mut slowest = Duration::ZERO;
        while loaded < target {
            let batch = Instant::now();
            assert_eq!(call(app, generation, "POST", &format!("batch/{loaded}")).await?, json!(BATCH));
            slowest = slowest.max(batch.elapsed());
            loaded += BATCH;
            generation += 1;
        }
        let elapsed = start.elapsed();
        eprintln!(
            "load rows={target} added={added} insert={elapsed:?} rows_per_sec={:.0} max_batch={slowest:?}",
            added as f64 / elapsed.as_secs_f64()
        );
        let start = Instant::now();
        assert_eq!(call(app, generation, "GET", "summary").await?, json!({"n":target,"lo":0,"hi":target-1}));
        let summary = start.elapsed();
        let bucket: i64 = if target == 100_000 { 17 } else { 23 };
        let path = format!("filter/{bucket}");
        let expected = |title: &str| {
            json!((1_i64..=3).map(|i| json!({"id":target-i*1000+bucket,"title":title})).collect::<Vec<_>>())
        };
        let start = Instant::now();
        assert_eq!(call(app, generation, "GET", &path).await?, expected("synthetic"));
        let filter = start.elapsed();
        cancel_and_recover(app, generation).await?;
        let start = Instant::now();
        assert_eq!(call(app, generation, "POST", &format!("update/{bucket}")).await?, json!(target / 1000));
        generation += 1;
        let update = start.elapsed();
        let get = || Box::pin(call(app, generation, "GET", &path));
        let start = Instant::now();
        let (a, b, c, d) = tokio::join!(get(), get(), get(), get());
        let concurrent = start.elapsed();
        for response in [a, b, c, d] {
            assert_eq!(response?, expected("updated"));
        }
        eprintln!(
            "load rows={target} summary={summary:?} filter={filter:?} update={update:?} four_gets={concurrent:?}"
        );
        costs(app, target).await?;
    }
    Ok(())
}
