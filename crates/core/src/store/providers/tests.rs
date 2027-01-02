use super::*;
use crate::{db::Db, store::Store};
use serde_json::json;

fn current() -> Value {
    let id = Uuid::new_v4();
    json!({
        "version":2,
        "providers":[{
            "id":id, "name":"OpenAI", "config":{"kind":"preset","preset":"openai"},
            "credential":Uuid::new_v4(), "bearer":true, "header_names":[],
            "model_overrides":{"m":{"context_window":4096}},
            "model_input_overrides":{"m":3072}, "model_output_overrides":{"m":1024},
            "model_efforts":{"m":"high"}, "binding_key":"openai-responses"
        }],
        "default_model":{"provider":id,"model":"m"}
    })
}

#[test]
fn current_connections_preserve_binding_and_saved_routes() -> Result<()> {
    let mut raw = current();
    for config in [
        json!({"kind":"account","vendor":"codex"}),
        json!({"kind":"preset","preset":"ollama","base_url":"http://localhost:11434/v1"}),
        json!({"kind":"custom","base_url":"https://example.org/v1","protocol":"chat",
            "auth":"header","auth_header":"x-api-key","header_templates":{"x-session":"$SESSION_ID"},
            "extra_body":{"stream":true},"bifrost":true}),
    ] {
        let mut provider = current()["providers"][0].clone();
        provider["config"] = config;
        provider.as_object_mut().unwrap().remove("binding_key");
        provider["bearer"] = json!(provider["config"]["kind"] == "custom");
        raw["providers"].as_array_mut().unwrap().push(provider);
    }
    let connections = Connections::parse(&raw.to_string())?;
    assert_eq!(serde_json::to_value(&connections)?, raw);
    let (default, model) = connections.selected().unwrap();
    assert_eq!(model, "m");
    assert_eq!(default.binding_key(), "openai-responses");
    let mut natural = default.clone();
    natural.bind(natural.natural_key());
    assert!(natural.binding_key.is_none());
    assert_ne!(natural.window_key(model), default.window_key(model));
    for p in &connections.providers {
        let saved = TurnModel {
            agent_id: None,
            provider: p.id,
            model: "other".into(),
            context_window: Some(8192),
            effort: None,
        };
        assert_eq!(connections.route(Some(&saved)), Some((p, "other".to_owned(), Some(8192))));
    }
    Ok(())
}

#[test]
fn unknown_or_corrupt_settings_fail_without_quoting_them() {
    let good = current();
    let with = |extra: Value| {
        let mut raw = good.clone();
        raw["providers"][0].as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        raw.to_string()
    };
    let p = &good["providers"][0];
    for raw in [
        "PRIVATE".into(),
        "[]".into(),
        "null".into(),
        json!({"providers":[],"default_id":null}).to_string(),
        json!({"providers":[p]}).to_string(),
        json!({"version":1,"providers":[]}).to_string(),
        json!({"version":3,"providers":[]}).to_string(),
        json!({"version":2,"providers":[],"default_id":null}).to_string(),
        json!({"version":2,"providers":[],"default_model":good["default_model"]}).to_string(),
        json!({"version":2,"providers":[p,p]}).to_string(),
        json!({"version":2,"providers":[p],"default_model":{"provider":p["id"],"model":""}}).to_string(),
        with(json!({"surprise":"PRIVATE"})),
        with(json!({"credential":"PRIVATE"})),
        with(json!({"codex_version":"PRIVATE"})),
        with(json!({"config":{"kind":"account","vendor":"claude"},"credential":null})),
        with(json!({"config":{"kind":"account","vendor":"codex","base_url":"PRIVATE"}})),
        with(json!({"config":{"kind":"preset","preset":"openai","base_url":"PRIVATE"}})),
        with(json!({"config":{"kind":"preset","preset":"PRIVATE"}})),
    ] {
        let error = Connections::parse(&raw).unwrap_err();
        assert!(!format!("{error:#}").contains("PRIVATE"), "{error:#}");
    }
}

async fn put(db: &Db, owner: Uuid, raw: &str) -> Result<()> {
    sqlx::query("INSERT INTO settings (owner_id,key,value) VALUES ($1,'llm',$2) ON CONFLICT (owner_id,key) DO UPDATE SET value=excluded.value")
        .bind(owner.to_string())
        .bind(raw)
        .execute(&db.pool)
        .await?;
    Ok(())
}

async fn stored(db: &Db) -> Result<Vec<(String, String)>> {
    Ok(sqlx::query_as("SELECT owner_id,value FROM settings WHERE key='llm' ORDER BY owner_id")
        .fetch_all(&db.pool)
        .await?)
}

async fn exercise(url: &str) -> Result<()> {
    let db = Db::connect(url).await?;
    let store = Store::new(db.clone());
    let mut owners = vec![crate::PRIMARY];
    for i in 0..3 {
        let id = Uuid::new_v4();
        sqlx::query(
            "INSERT INTO accounts(id,email,display_name,role,status) VALUES($1,$2,'M','user','active')",
        )
        .bind(id.to_string())
        .bind(format!("m{i}@example.org"))
        .execute(&db.pool)
        .await?;
        owners.push(id);
    }
    let rows = [current(), current()];
    for (owner, row) in owners.iter().zip(&rows) {
        put(&db, *owner, &serde_json::to_string_pretty(row)?).await?;
    }
    put(&db, owners[2], r#"{"version":2,"providers":[]}"#).await?;
    let before = stored(&db).await?;
    store.validate_llm().await?;
    assert_eq!(stored(&db).await?, before);
    for (owner, row) in owners.iter().zip(&rows) {
        assert_eq!(&serde_json::to_value(store.scoped(*owner).llm().await?)?, row);
    }
    assert_eq!(store.scoped(owners[2]).llm().await?, Connections::default());
    assert_eq!(store.scoped(owners[3]).llm().await?, Connections::default());

    for invalid in [r#"{"providers":[],"default_id":null}"#, r#"{"version":3,"providers":[]}"#, "PRIVATE"] {
        put(&db, owners[3], invalid).await?;
        let before = stored(&db).await?;
        let error = format!("{:#}", store.validate_llm().await.unwrap_err());
        assert!(error.contains(&owners[3].to_string()), "{error}");
        assert!(!error.contains("PRIVATE"));
        assert!(store.scoped(owners[3]).llm().await.is_err());
        assert_eq!(stored(&db).await?, before);
    }
    db.pool.close().await;
    Ok(())
}

#[tokio::test]
async fn accounts_validate_without_rewriting() -> Result<()> {
    exercise(&unum_test_db::fresh().await?).await
}

#[tokio::test]
#[ignore = "requires an empty disposable UNUM_TEST_POSTGRES_URL"]
async fn accounts_validate_without_rewriting_postgres() -> Result<()> {
    exercise(&std::env::var("UNUM_TEST_POSTGRES_URL")?).await
}
