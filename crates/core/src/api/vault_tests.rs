use crate::{runtime::access, test_app::TestApp};
use reqwest::StatusCode;
use serde_json::{Value, json};
use uuid::Uuid;

#[tokio::test]
async fn vault_metadata_and_current_bindings() -> anyhow::Result<()> {
    let fixture = TestApp::new().await?;
    let app = &fixture.app;
    let (_, token) = fixture.root.store.create_session("test", None).await?;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let url = format!("http://{}/api/vault/secrets", listener.local_addr()?);
    let router = super::router(fixture.root.clone());
    let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    let http = reqwest::Client::builder().no_proxy().build()?;
    let origin = "https://fixture.test";
    let body =
        json!({"kind":"api_token", "name":"Fixture", "origins":[origin], "fields":{"token":Uuid::new_v4()}});
    let created = http
        .post(&url)
        .bearer_auth(&token)
        .json(&body)
        .send()
        .await?
        .error_for_status()?
        .json::<Value>()
        .await?;
    let id: Uuid = serde_json::from_value(created["id"].clone())?;
    let item = format!("{url}/{id}");
    let usage = format!("{item}/usage");
    let edit = format!("{item}?expected_updated_at={}", created["updated_at"]);
    assert_eq!(http.get(&usage).send().await?.status(), StatusCode::UNAUTHORIZED);
    let foreign = app.vault.scoped(Uuid::new_v4()).create(&serde_json::from_value(body.clone())?).await?;
    assert_eq!(
        http.get(format!("{url}/{}/usage", foreign.id)).bearer_auth(&token).send().await?.status(),
        StatusCode::NOT_FOUND
    );

    // Suggestions may be empty or unrelated to a registration. Neither a rename
    // nor editing these addresses replaces any sealed fields.
    let meta = json!({"kind":"api_token","name":"Generic","origins":[],"fields":{"token":Uuid::new_v4()}});
    let entry = http
        .post(&url)
        .bearer_auth(&token)
        .json(&meta)
        .send()
        .await?
        .error_for_status()?
        .json::<Value>()
        .await?;
    let target =
        format!("{url}/{}?expected_updated_at={}", entry["id"].as_str().unwrap(), entry["updated_at"]);
    let update = json!({"kind":"api_token","name":"Shared","origins":["https://FIRST.test/path","https://first.test","http://localhost:8181"],"fields":{}});
    let updated = http
        .put(&target)
        .bearer_auth(&token)
        .json(&update)
        .send()
        .await?
        .error_for_status()?
        .json::<Value>()
        .await?;
    assert_eq!(updated["name"], "Shared");
    assert_eq!(updated["fields"], entry["fields"]);
    assert_eq!(updated["origins"], json!(["https://first.test", "http://localhost:8181"]));
    assert!(updated.get("origin").is_none());
    assert_eq!(
        http.put(&target).bearer_auth(&token).json(&update).send().await?.status(),
        StatusCode::CONFLICT
    );

    // Seed local references without running capsule code or MCP discovery.
    let manifest = json!({"tools":{},"permissions":{"credentials":{"api":{"kind":"api_token","origins":[origin],"title":"API"}}}});
    let db = &app.store.db;
    sqlx::query("INSERT INTO capsule_projects(owner_id,id,title,code,files,epoch,has_view) VALUES ($1,'demo','Demo','',$2,'initial',0)")
        .bind(db.owner.to_string()).bind(json!({"capsule.json":manifest.to_string()}).to_string()).execute(&db.pool).await?;
    let mut policy = access::load(app, "demo").await?;
    policy.credentials.get_mut("api").unwrap().id = Some(id);
    access::save(app, "demo", policy).await?;
    sqlx::query("INSERT INTO mcp_servers(id,name,title,url,auth,secret_id,enabled,source,created_at,updated_at,owner_id) VALUES ($1,'fixture','Fixture MCP',$2,'token',$3,0,'user',1,1,$4)")
        .bind(Uuid::new_v4().to_string()).bind(origin).bind(id.to_string()).bind(db.owner.to_string()).execute(&db.pool).await?;
    let bindings =
        http.get(&usage).bearer_auth(&token).send().await?.error_for_status()?.json::<Value>().await?;
    assert_eq!(bindings, json!([{"kind":"capsule","name":"demo"},{"kind":"mcp","name":"Fixture MCP"}]));
    let rename = json!({"name":"New"});
    assert_eq!(
        http.patch(&item).bearer_auth(&token).json(&rename).send().await?.status(),
        StatusCode::BAD_REQUEST
    );
    let saved = http
        .patch(&edit)
        .bearer_auth(&token)
        .json(&rename)
        .send()
        .await?
        .error_for_status()?
        .json::<Value>()
        .await?;
    assert_eq!(saved["name"], "New");
    assert_eq!(saved["fields"], json!(["token"]));
    assert_eq!(http.put(&edit).bearer_auth(&token).json(&body).send().await?.status(), StatusCode::CONFLICT);
    assert_eq!(http.delete(&edit).bearer_auth(&token).send().await?.status(), StatusCode::CONFLICT);
    assert_eq!(access::load(app, "demo").await?.credentials["api"].id, Some(id));
    let update = format!("{item}?expected_updated_at={}", saved["updated_at"]);
    let replaced: Value =
        http.put(&update).bearer_auth(&token).json(&body).send().await?.error_for_status()?.json().await?;
    assert_eq!(access::load(app, "demo").await?.credentials["api"].id, Some(id));
    let remove = format!("{item}?expected_updated_at={}", replaced["updated_at"]);
    assert_eq!(http.delete(&remove).bearer_auth(&token).send().await?.status(), StatusCode::NO_CONTENT);
    assert_eq!(access::load(app, "demo").await?.credentials["api"].id, None);
    server.abort();
    Ok(())
}
