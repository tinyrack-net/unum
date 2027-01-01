use super::*;
use crate::runtime::pods::Access;
use crate::test_app::TestApp;
use unum_proto::pods::{PodHttpInput, PodRequest, PodSource};

async fn provision(app: &crate::UserScope, id: &str, team: &str) -> Result<()> {
    ensure!(matches!(team, "a" | "b" | "c" | "d" | "e" | "f" | "g" | "h"), "invalid team");
    let read = format!("p_{team}_read");
    let write = format!("p_{team}_write");
    let migrate = format!("p_{team}_migrate");
    super::provision::provision(&app.store.db, id, [&read, &write, &migrate]).await?;
    Ok(())
}

async fn checked_session(app: &crate::UserScope, id: &str, team: &str, read_only: bool) -> Result<Session> {
    let mut session = Session::bind(
        &app.store.db,
        id,
        read_only,
        app.runtime.control.policy(),
        &app.runtime.control,
        &app.runtime.snapshot(id).await?.generation,
    )
    .await?;
    session.start(false).await?;
    // Inspect the actual connection from the host, never through guest SQL.
    let (login, role, mode): (String, String, bool) = sqlx::query_as(
        "SELECT session_user::text, current_user::text, current_setting('transaction_read_only')::bool",
    )
    .fetch_one(session.conn.as_deref_mut().unwrap())
    .await?;
    let expected = format!("p_{team}_{}", if read_only { "read" } else { "write" });
    assert_eq!(login, expected);
    assert_eq!(role, expected);
    assert_eq!(mode, read_only);
    Ok(session)
}

#[tokio::test]
#[ignore = "requires fresh tools/pg-capsule-fixture/fixture.py"]
async fn native_capsule_roundtrip() -> Result<()> {
    let url = std::env::var("UNUM_TEST_PG_CORE")?;
    ensure!(
        url.starts_with("postgres://core@localhost:") && url.contains("/lab?host=/tmp/unum-pg-"),
        "isolated fixture only"
    );
    crate::runtime::pg_store::configure(&url, None)?;
    let test = TestApp::open(&url, None).await?;
    let app = &test.app;
    let code = r#"export default {async fetch(r,{db,storage}){
        const path=new URL(r.url).pathname;
        if(path==='/api/setup'){
            await db.migrate(1,'CREATE TABLE items(id bigint primary key,title text not null)');
            await db.migrate(2,'CREATE INDEX items_title ON items(title)');
            return Response.json(true);
        }
        if(path==='/api/write'){
            await db.transaction(async tx=>{await tx.execute('INSERT INTO items(id,title) VALUES($1,$2) ON CONFLICT (id) DO UPDATE SET title=excluded.title',[1,"한글 ' 값"]);});
            await storage.set('n',1);return Response.json(true);
        }
        if(path==='/api/savepoint'){
            try{await db.transaction(async tx=>{await storage.set('n',999);await tx.execute("INSERT INTO items VALUES(99,'discard')");throw Error('discard');});}catch{}
            return Response.json(await storage.get('n'));
        }
        if(path==='/api/fail'){
            await db.execute('INSERT INTO items VALUES(2,$1)',['no']);await storage.set('n',2);return new Response('abort',{status:400});
        }
        if(['/api/syntax','/api/multi','/api/invalid','/api/recover'].includes(path)){
            await db.execute('INSERT INTO items VALUES(2,$1)',['second']);
            await storage.set('n',2);
            if(path==='/api/syntax')await db.query('SELECT 1 +');
            if(path==='/api/multi')await db.execute('DELETE FROM items; DELETE FROM items');
            if(path==='/api/invalid')await db.query('SELECT missing_column FROM items');
            return Response.json(true);
        }
        if(path==='/api/conflict'){
            await db.migrate(2,'CREATE INDEX items_other ON items(title)');
            return Response.json(true);
        }
        if(path==='/api/cursor'){
            // More than one page. A second open must work after an early break.
            const many=`WITH bits AS (SELECT 0 AS n UNION ALL SELECT 1 AS n)
                SELECT 7 AS n FROM bits a CROSS JOIN bits b CROSS JOIN bits c CROSS JOIN bits d
                CROSS JOIN bits e CROSS JOIN bits f CROSS JOIN bits g CROSS JOIN bits h`;
            const rows=[];
            for await(const row of db.iterate(many)){rows.push(row);break;}
            const joined=`WITH labels AS (SELECT 1 AS id, $1::jsonb AS data)
                SELECT i.id,i.title,l.data->>'name' AS name,l.data AS payload
                FROM items i JOIN labels l ON i.id=l.id`;
            for await(const row of db.iterate(joined,[{name:'한글',flags:[true,null]}]))rows.push(row);
            return Response.json(rows);
        }
        if(path==='/api/denied'){await db.query('SELECT * FROM public.capsule_projects');}
        if(path==='/api/readonly'){await db.execute('DELETE FROM items');}
        const rows=[];for await(const row of db.iterate('SELECT id,title FROM items ORDER BY id'))rows.push(row);
        return Response.json({rows,n:await storage.get('n')??0});
    }}"#;
    let other = test.root.for_owner(app.runtime.test_user().await?.db.owner);
    for (owner, id, team) in [(app, "a", "a"), (app, "b", "b"), (&other, "a", "c")] {
        let source: PodSource = serde_json::from_value(
            json!({"id":id,"title":"Fixture","revision":0,"files":{"server.js":code,"capsule.json":json!({"database":true,"permissions":{"credentials":{"account":{"title":"Fixture","kind":"login"}}},"tools":{}}).to_string()}}),
        )?;
        owner.runtime.put_pod(source, false).await?;
        provision(owner, id, team).await?;
        drop(checked_session(owner, id, team, true).await?);
        drop(checked_session(owner, id, team, false).await?);
    }
    let request = async |app: &crate::UserScope,
                         id: &str,
                         method: &str,
                         path: &str,
                         generation: i64|
           -> Result<(u16, String)> {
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
        let out = Box::pin(app.runtime.pod_http(app, id, input, Access::Owner(&policy))).await?;
        Ok((out.response.status, out.response.body))
    };
    let call = async |id: &str, method: &str, path: &str, generation: i64| {
        request(app, id, method, path, generation).await
    };
    for id in ["a", "b"] {
        assert_eq!(call(id, "POST", "setup", 0).await?, (200, "true".into()));
    }
    assert_eq!(request(&other, "a", "POST", "setup", 0).await?, (200, "true".into()));

    // A writer already in flight must also lose at finish, not just at HTTP admission.
    let mut old = app.runtime.snapshot("a").await?;
    let mut stale = checked_session(app, "a", "a", false).await?;
    stale.call(json!({"op":"execute","sql":"INSERT INTO items VALUES(3,'stale')","params":[]})).await?;
    old.storage.insert("n".into(), json!(3));
    assert_eq!(call("a", "POST", "write", 1).await?, (200, "true".into()));
    let revision = app.store.policy().await?.revision;
    let err = stale.finish(&old.generation, revision, &old.storage).await.unwrap_err();
    assert_eq!(err.downcast_ref::<RuntimeFault>().unwrap().code, "SQL_CONFLICT");
    let err = call("a", "POST", "write", 1).await.unwrap_err();
    assert!(err.is::<crate::runtime::pods::Changed>());

    assert_eq!(call("a", "POST", "fail", 2).await?.0, 400);
    assert!(call("a", "GET", "denied", 2).await?.1.contains("SQL_DENIED"));
    assert!(call("a", "GET", "readonly", 2).await?.1.contains("SQL_READ_ONLY"));
    let first = json!({"id":1,"title":"한글 ' 값"});
    let state = json!({"n":1,"rows":[first]});
    assert_eq!(serde_json::from_str::<Value>(&call("a", "GET", "read", 2).await?.1)?, state);
    for (path, code) in [
        ("syntax", "SQL_DENIED"),
        ("multi", "SQL_DENIED"),
        ("invalid", "SQL_INVALID"),
        ("conflict", "SQL_CONFLICT"),
    ] {
        let (status, body) = call("a", "POST", path, 2).await?;
        assert_eq!(status, 500, "{path}: {body}");
        assert_eq!(serde_json::from_str::<Value>(&body)?["cause"], code, "{path}");
        assert_eq!(serde_json::from_str::<Value>(&call("a", "GET", "read", 2).await?.1)?, state, "{path}");
    }
    assert_eq!(call("a", "POST", "recover", 2).await?, (200, "true".into()));
    assert_eq!(call("a", "POST", "setup", 3).await?, (200, "true".into()));
    assert_eq!(
        serde_json::from_str::<Value>(&call("a", "GET", "cursor", 4).await?.1)?,
        json!([{"n":7},{"id":1,"title":"한글 ' 값","name":"한글","payload":{"name":"한글","flags":[true,null]}}])
    );
    assert_eq!(
        serde_json::from_str::<Value>(&request(&other, "a", "GET", "read", 1).await?.1)?,
        json!({"n":0,"rows":[]})
    );
    assert_eq!(request(&other, "a", "POST", "write", 1).await?, (200, "true".into()));
    assert_eq!(serde_json::from_str::<Value>(&request(&other, "a", "GET", "read", 2).await?.1)?, state);
    assert_eq!(
        serde_json::from_str::<Value>(&call("a", "GET", "read", 4).await?.1)?,
        json!({"n":2,"rows":[first,{"id":2,"title":"second"}]})
    );
    assert_eq!(
        serde_json::from_str::<Value>(&call("b", "GET", "read", 1).await?.1)?,
        json!({"n":0,"rows":[]})
    );
    assert_eq!(call("a", "POST", "savepoint", 4).await?, (200, "2".into()));
    assert_eq!(
        serde_json::from_str::<Value>(&call("a", "GET", "read", 5).await?.1)?["rows"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    assert!(provision(app, "a", "d").await.is_err(), "no replacement for an active scope");
    assert!(provision(app, "b", "a").await.is_err(), "cannot reuse another store role");
    // Switching the same capsule between credential scopes must switch both SQL and KV.
    let login = app
        .vault
        .create(&unum_proto::vault::PutSecret {
            kind: unum_proto::vault::SecretKind::Login,
            name: "Synthetic account".into(),
            origins: vec![],
            fields: [("username".into(), "fixture".into())].into(),
        })
        .await?
        .id;
    let inactive = Session::bind(
        &app.store.db,
        "a",
        false,
        app.runtime.control.policy(),
        &app.runtime.control,
        &app.runtime.snapshot("a").await?.generation,
    )
    .await?;
    let mut a = access::load(app, "a").await?;
    a.credentials.get_mut("account").unwrap().id = Some(login);
    let mut a = access::save(app, "a", a).await?;
    assert!(
        call("a", "GET", "read", 6)
            .await
            .unwrap_err()
            .downcast_ref::<RuntimeFault>()
            .is_some_and(|f| f.code == "SQL_STORE_UNBOUND")
    );
    provision(app, "a", "d").await?;
    assert_eq!(call("a", "POST", "setup", 6).await?, (200, "true".into()));
    assert_eq!(
        serde_json::from_str::<Value>(&call("a", "GET", "read", 7).await?.1)?,
        json!({"rows":[],"n":0})
    );
    // Even a newly opened old login with the *current* stamp cannot publish.
    let now = app.runtime.snapshot("a").await?;
    let denied =
        inactive.finish(&now.generation, app.store.policy().await?.revision, &now.storage).await.unwrap_err();
    assert_eq!(denied.downcast_ref::<RuntimeFault>().unwrap().code, "SQL_CONFLICT");
    a.credentials.get_mut("account").unwrap().id = None;
    access::save(app, "a", a).await?;
    let restored = serde_json::from_str::<Value>(&call("a", "GET", "read", 8).await?.1)?;
    assert_eq!(restored["n"], 2);
    assert_eq!(restored["rows"].as_array().unwrap().len(), 2);
    assert!(call("a", "POST", "write", 5).await.is_err());
    Ok(())
}
