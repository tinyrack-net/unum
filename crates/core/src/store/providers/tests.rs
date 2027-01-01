use super::*;
use crate::{db::Db, store::Store};
use serde_json::json;
use sha2::{Digest, Sha256};

/// Identifies catalog rows and continuation parts, exactly as written before version 2.
fn old_window_key(provider: &Value, key: &str, model: &str) -> String {
    let credential: Option<Uuid> = serde_json::from_value(provider["credential"].clone()).unwrap();
    let base = provider["base_url"].as_str().unwrap();
    let binding = hex::encode(Sha256::digest(format!("{base}\n{key}\n{credential:?}")));
    format!("{}:{binding}:{model}", provider["id"].as_str().unwrap())
}

fn old(preset: &str, base_url: &str, protocol: &str, extra: Value) -> Value {
    let (auth, header) = match preset {
        "anthropic" => ("header", "x-api-key"),
        "gemini" => ("header", "x-goog-api-key"),
        "codex" | "claude" => ("account", ""),
        _ => ("bearer", ""),
    };
    let templates = match preset {
        "anthropic" => json!({"anthropic-version":"2023-06-01"}),
        "opencode-go" => json!({"x-opencode-session":"$SESSION_ID"}),
        _ => json!({}),
    };
    let mut p = json!({
        "id":Uuid::new_v4(), "name":format!("My {preset}"), "preset":preset, "base_url":base_url,
        "protocol":protocol, "auth":auth, "auth_header":header, "header_templates":templates,
        "extra_body":{}, "model":"some-model", "model_overrides":{"some-model":{"context_window":4096}},
        "model_efforts":{"some-model":"high"}, "credential":Uuid::new_v4(),
        "bearer":auth != "account", "header_names":[]
    });
    p.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
    p
}

fn migrate(raw: &Value) -> Result<Connections> {
    Ok(Connections::migrate(&raw.to_string())?.expect("an old row"))
}

const OPENAI: &str = "https://api.openai.com/v1";

#[test]
fn every_old_shape_keeps_its_identity_and_behaviour() {
    let preset = |id: &str| json!({"kind":"preset", "preset":id});
    let local = |id: &str, url: &str| json!({"kind":"preset", "preset":id, "base_url":url});
    let account = |id: &str| json!({"kind":"account", "vendor":id});
    let custom = Value::Null;
    let mut cases = vec![
        (old("openai-responses", OPENAI, "responses", json!({})), preset("openai"), "openai-responses"),
        (old("openai", OPENAI, "chat", json!({})), custom.clone(), "openai"),
        // The same id and protocol as today's preset, but bound under the old rule.
        (old("openai", OPENAI, "responses", json!({})), custom.clone(), "openai:responses"),
        (
            old("codex", "https://chatgpt.com/backend-api/codex", "responses", json!({})),
            account("codex"),
            "codex:responses",
        ),
        (
            old("claude", "https://api.anthropic.com/v1", "messages", json!({})),
            account("claude"),
            "claude:messages",
        ),
        (
            old("ollama", "http://10.0.0.2:11434/v1", "chat", json!({})),
            local("ollama", "http://10.0.0.2:11434/v1"),
            "ollama",
        ),
        (
            old("lmstudio", "http://localhost:1234/v1", "chat", json!({})),
            local("lmstudio", "http://localhost:1234/v1"),
            "lmstudio",
        ),
        (
            old("bifrost", "https://gw.test/v1", "chat", json!({})),
            local("bifrost", "https://gw.test/v1"),
            "bifrost",
        ),
        (
            old(
                "custom",
                "https://x.test",
                "messages",
                json!({"auth":"none","credential":null,"bearer":false}),
            ),
            custom.clone(),
            "custom:messages",
        ),
        (old("retired", "https://gone.test/v1", "chat", json!({})), custom.clone(), "retired:chat"),
        // Edited presets keep the edited behaviour.
        (old("deepseek", "https://proxy.test/v1", "chat", json!({})), custom.clone(), "deepseek"),
        (
            old("groq", "https://api.groq.com/openai/v1", "responses", json!({})),
            custom.clone(),
            "groq:responses",
        ),
        (
            old("anthropic", "https://api.anthropic.com/v1", "messages", json!({"header_templates":{}})),
            custom.clone(),
            "anthropic",
        ),
        (
            old(
                "anthropic",
                "https://api.anthropic.com/v1",
                "messages",
                json!({"auth":"bearer","auth_header":""}),
            ),
            custom.clone(),
            "anthropic",
        ),
        (
            old("xai", "https://api.x.ai/v1", "chat", json!({"extra_body":{"temperature":0.2}})),
            custom.clone(),
            "xai",
        ),
        (
            old("mistral", "https://api.mistral.ai/v1", "chat", json!({"header_names":["x-private"]})),
            custom.clone(),
            "mistral",
        ),
        (old("bifrost", "https://gw.test/v1", "messages", json!({})), custom.clone(), "bifrost:messages"),
    ];
    for (id, url, protocol) in [
        ("anthropic", "https://api.anthropic.com/v1", "messages"),
        ("gemini", "https://generativelanguage.googleapis.com/v1beta", "gemini"),
        ("opencode-go", "https://opencode.ai/inference/go/openai/v1", "chat"),
        ("openrouter", "https://openrouter.ai/api/v1", "chat"),
        ("deepseek", "https://api.deepseek.com/v1", "chat"),
        ("groq", "https://api.groq.com/openai/v1", "chat"),
        ("mistral", "https://api.mistral.ai/v1", "chat"),
        ("xai", "https://api.x.ai/v1", "chat"),
    ] {
        cases.push((old(id, url, protocol, json!({})), preset(id), id));
    }
    let raw = json!({
        "providers":cases.iter().map(|c| c.0.clone()).collect::<Vec<_>>(), "default_id":cases[3].0["id"]
    });
    let new = migrate(&raw).unwrap();
    assert_eq!(new.providers.len(), cases.len());
    let default = new.default_model.as_ref().unwrap();
    assert_eq!((json!(default.provider), default.model.as_str()), (cases[3].0["id"].clone(), "some-model"));
    for (p, (old, config, key)) in new.providers.iter().zip(&cases) {
        let saved = serde_json::to_value(p).unwrap();
        for field in
            ["id", "name", "credential", "bearer", "header_names", "model_overrides", "model_efforts"]
        {
            assert_eq!(saved[field], old[field], "{field}: {old}");
        }
        if config.is_null() {
            assert_eq!(saved["config"]["kind"], "custom", "{old}");
        } else {
            assert_eq!(&saved["config"], config, "{old}");
        }
        let endpoint = serde_json::to_value(p.endpoint()).unwrap();
        for field in ["base_url", "protocol", "auth", "auth_header", "header_templates", "extra_body"] {
            assert_eq!(endpoint[field], old[field], "{field}: {old}");
        }
        assert_eq!(p.endpoint().bifrost, old["preset"] == "bifrost");
        assert_eq!(p.window_key("some-model"), old_window_key(old, key, "some-model"), "{old}");
        let id = p.id;
        let saved =
            TurnModel { agent_id: None, provider: id, model: "m".into(), context_window: None, effort: None };
        assert_eq!(new.route(Some(&saved)).unwrap().0.id, id, "conversations still resolve");
    }
    // Rerunning is a no-op.
    assert!(Connections::migrate(&serde_json::to_string(&new).unwrap()).unwrap().is_none());
}

#[test]
fn rows_without_transport_fields_use_the_defaults_of_their_time() {
    for (preset, url, kind, protocol) in [
        ("anthropic", "https://api.anthropic.com/v1", "preset", "messages"),
        ("gemini", "https://generativelanguage.googleapis.com/v1beta", "preset", "gemini"),
        ("opencode-go", "https://opencode.ai/inference/go/openai/v1", "preset", "chat"),
        ("openai-responses", OPENAI, "preset", "responses"),
        ("openai", OPENAI, "custom", "chat"),
        ("retired", "https://gone.test", "custom", "chat"),
    ] {
        let id = Uuid::new_v4();
        let row = json!({"id":id,"name":"n","preset":preset,"base_url":url,"model":"m",
            "credential":null,"bearer":false,"header_names":[]});
        let new = migrate(&json!({"providers":[row.clone()],"default_id":id})).unwrap();
        let p = &new.providers[0];
        assert_eq!(serde_json::to_value(&p.config).unwrap()["kind"], kind, "{preset}");
        assert_eq!(p.endpoint().protocol, protocol);
        let key = if preset == "retired" { "retired:chat" } else { preset };
        assert_eq!(p.window_key("m"), old_window_key(&row, key, "m"));
    }
}

#[test]
fn a_new_key_never_matches_another_protocol() {
    let id = Uuid::new_v4();
    let mut chat = old("openai", OPENAI, "chat", json!({"id":id,"credential":null}));
    chat["bearer"] = false.into();
    let chat = migrate(&json!({"providers":[chat],"default_id":id})).unwrap().providers.remove(0);
    let mut now = Provider {
        config: Config::Preset { preset: "openai".into(), base_url: None },
        binding_key: None,
        ..chat.clone()
    };
    assert_eq!(now.endpoint().protocol, "responses");
    assert_ne!(now.window_key("m"), chat.window_key("m"));
    now.bind(now.natural_key());
    assert!(now.binding_key.is_none());
}

#[test]
fn unknown_or_corrupt_settings_fail_without_quoting_them() {
    let id = Uuid::new_v4();
    let good = old("deepseek", "https://api.deepseek.com/v1", "chat", json!({"id":id}));
    let with = |extra: Value| {
        let mut p = good.clone();
        p.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        json!({"providers":[p],"default_id":id}).to_string()
    };
    let account = old("codex", "https://evil.test", "responses", json!({"id":id}));
    let keyless =
        old("claude", "https://api.anthropic.com/v1", "messages", json!({"id":id,"credential":null}));
    for raw in [
        "PRIVATE".into(),
        "[]".into(),
        "null".into(),
        json!({"version":3,"providers":[],"default_model":null}).to_string(),
        json!({"version":2,"providers":[],"default_id":null}).to_string(),
        json!({"version":2,"providers":[],"default_model":{"provider":id,"model":"m"}}).to_string(),
        json!({"providers":[good],"default_id":null}).to_string(),
        json!({"providers":[good],"default_id":Uuid::new_v4()}).to_string(),
        json!({"providers":[good, good],"default_id":id}).to_string(),
        json!({"providers":[account],"default_id":id}).to_string(),
        json!({"providers":[keyless],"default_id":id}).to_string(),
        with(json!({"surprise":"PRIVATE"})),
        with(json!({"protocol":"PRIVATE"})),
        with(json!({"auth":"PRIVATE"})),
        with(json!({"model":""})),
        with(json!({"base_url":""})),
        with(json!({"credential":"PRIVATE"})),
    ] {
        let error = Connections::migrate(&raw).unwrap_err();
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
    let row = || old("openai-responses", OPENAI, "responses", json!({}));
    let rows: Vec<_> = (0..2).map(|_| row()).collect();
    for (owner, p) in owners.iter().zip(&rows) {
        put(&db, *owner, &json!({"providers":[p],"default_id":p["id"]}).to_string()).await?;
    }
    put(&db, owners[2], r#"{"providers":[],"default_id":null}"#).await?;
    put(&db, owners[3], r#"{"providers":[{"broken":1}],"default_id":null}"#).await?;
    let before = stored(&db).await?;
    // One corrupt account stops the upgrade and nothing is written for any.
    let error = format!("{:#}", store.migrate_llm().await.unwrap_err());
    assert!(error.contains(&owners[3].to_string()), "{error}");
    assert_eq!(stored(&db).await?, before);
    assert!(store.llm().await.is_err(), "an old row is never read as empty");

    sqlx::query("DELETE FROM settings WHERE key='llm' AND owner_id=$1")
        .bind(owners[3].to_string())
        .execute(&db.pool)
        .await?;
    store.migrate_llm().await?;
    let after = stored(&db).await?;
    store.migrate_llm().await?;
    assert_eq!(stored(&db).await?, after);
    for (owner, p) in owners.iter().zip(&rows) {
        let c = store.scoped(*owner).llm().await?;
        let (selected, model) = c.selected().unwrap();
        assert_eq!(
            (json!(selected.id), json!(selected.credential), model),
            (p["id"].clone(), p["credential"].clone(), "some-model")
        );
        assert_eq!(selected.config.preset_id(), Some("openai"));
    }
    assert_eq!(store.scoped(owners[2]).llm().await?, Connections::default());
    assert_eq!(store.scoped(owners[3]).llm().await?, Connections::default());
    db.pool.close().await;
    Ok(())
}

#[tokio::test]
async fn accounts_migrate_together_or_not_at_all() -> Result<()> {
    let dir = tempfile::tempdir()?;
    exercise(&unum_test_db::for_path(&dir.path().join("core.db")).await?).await
}

#[tokio::test]
#[ignore = "requires an empty disposable UNUM_TEST_POSTGRES_URL"]
async fn accounts_migrate_together_or_not_at_all_postgres() -> Result<()> {
    exercise(&std::env::var("UNUM_TEST_POSTGRES_URL")?).await
}
