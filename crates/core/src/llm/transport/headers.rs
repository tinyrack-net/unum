use super::*;
use axum::{
    Json, Router,
    routing::{get, post},
};
use serde_json::{Value, json};
use uuid::Uuid;

#[tokio::test]
async fn vault_requests_apply_settings_without_expanding_secrets() -> anyhow::Result<()> {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let base = format!("http://{}", listener.local_addr()?);
    let app = Router::new()
        .route("/models", get(|h: HeaderMap| async move { Json(observe(h, Value::Null)) }))
        .route(
            "/chat/completions",
            post(|h: HeaderMap, Json(body): Json<Value>| async move { Json(observe(h, body)) }),
        );
    let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let dir = tempfile::tempdir()?;
    let (vault, _) = Vault::open(dir.path().into(), None, None).await.unwrap();
    let secret = unum_proto::vault::PutSecret {
        origins: vec![base.clone()],
        name: "test".into(),

        kind: unum_proto::vault::SecretKind::ApiToken,
        fields: [
            ("token".into(), "fixture".into()),
            ("x-static".into(), "$SESSION_ID".into()),
            ("um-secret-2".into(), "part$MODEL_ID".into()),
        ]
        .into(),
    };
    let credential = vault.proxy_client().create_connection_draft(&secret, &base).await.unwrap();
    let p: Provider = serde_json::from_value(json!({
        "id":Uuid::new_v4(),"name":"mock","credential":credential,"bearer":true,"header_names":["x-static","um-secret-2"],
        "model_overrides":{},"model_efforts":{},
        "config":{"kind":"custom","base_url":base,"protocol":"chat","auth":"header","auth_header":"x-test-key",
            "header_templates":{"x-session":"$SESSION_ID","x-req":"$REQUEST_ID","x-req-copy":"$REQUEST_ID","x-model":"$MODEL_ID","x-mixed":"$API_KEY/${SECRET_2}/$MODEL_ID/$$/{token}"},
            "extra_body":{"temperature":0.45,"stream":false}}
    }))?;
    let session = Uuid::new_v4();
    let mut requests = std::collections::HashSet::new();
    for _ in 0..2 {
        let mut t = Transport::provider(&p, p.endpoint(), &vault, session, "default".into());
        let models = t.send(t.get("models")).await?.json::<Value>().await?;
        assert!(models["body"].is_null());
        assert_eq!(models["model"], "default");
        t.context.model = "active{token}$SECRET_2".into();
        let req = t.inference_request("chat/completions", &json!({"stream":true}))?;
        let reply = t.send_stream(req).await?.json::<Value>().await?;
        assert_eq!(reply["model"], "active{token}$SECRET_2");
        assert_eq!(reply["body"], json!({"stream":true,"temperature":0.45}));
        for result in [models, reply] {
            assert_eq!(result["session"], session.to_string());
            assert_eq!(result["request"], result["copy"]);
            assert!(requests.insert(Uuid::parse_str(result["request"].as_str().unwrap())?));
            assert_eq!(result["ok"], true);
        }
    }
    server.abort();
    Ok(())
}
fn observe(h: HeaderMap, body: Value) -> Value {
    let header = |name: &str| h.get(name).and_then(|v| v.to_str().ok()).unwrap_or_default();
    json!({"session":header("x-session"),"request":header("x-req"),"copy":header("x-req-copy"),"model":header("x-model"),"body":body,
        "ok":header("x-test-key")=="fixture" && header("x-static")=="$SESSION_ID" && !h.contains_key("authorization") && !h.contains_key("um-secret-2")
        && header("x-mixed") == format!("fixture/part$MODEL_ID/{}/$/{{token}}",header("x-model"))})
}

#[tokio::test]
async fn vault_blocks_reflected_credentials_and_other_origins() -> anyhow::Result<()> {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let base = format!("http://{}", listener.local_addr()?);
    let app = Router::new().route(
        "/models",
        get(|headers: HeaderMap| async move {
            let key = headers["x-key"].clone();
            let chunks = futures::stream::iter([Ok::<_, std::io::Error>("public fixt"), Ok("ure-value")]);
            ([("retry-after", key)], axum::body::Body::from_stream(chunks))
        }),
    );
    let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let dir = tempfile::tempdir()?;
    let (vault, _) = Vault::open(dir.path().into(), None, None).await?;
    let secret = unum_proto::vault::PutSecret {
        origins: vec![base.clone()],
        name: "mock".into(),
        kind: unum_proto::vault::SecretKind::ApiToken,
        fields: [("um-secret-1".into(), "fixture-value".into())].into(),
    };
    let credential = vault.proxy_client().create_connection_draft(&secret, &base).await?;
    let p: Provider = serde_json::from_value(json!({
        "id":Uuid::new_v4(),"name":"mock","credential":credential,"bearer":false,"header_names":["um-secret-1"],
        "model_overrides":{},"model_efforts":{},
        "config":{"kind":"custom","base_url":base,"protocol":"chat","auth":"none","auth_header":"",
        "header_templates":{"x-key":"$SECRET_1"},"extra_body":{}}
    }))?;
    let t = Transport::provider(&p, p.endpoint(), &vault, Uuid::new_v4(), "test".into());
    let resp = t.send_stream(t.get("models")).await?;
    assert!(!resp.headers().contains_key("retry-after"));
    let err = resp.text().await.unwrap_err();
    assert!(!format!("{err:?}").contains("fixture-value"));
    let mut legacy = p.clone();
    legacy.header_names.push("um-secret-42".into());
    let legacy = Transport::provider(&legacy, legacy.endpoint(), &vault, Uuid::new_v4(), "test".into());
    assert!(legacy.send(legacy.get("models")).await.unwrap_err().to_string().contains("legacy reserved"));
    let other = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let url = format!("http://{}/models", other.local_addr()?);
    let err = t.send(t.http.get(&url)).await.unwrap_err();
    assert!(err.to_string().contains("cannot be sent"));
    assert!(vault.proxy_client().derive_connection_draft(credential, secret, &url, &[]).await.is_err());
    server.abort();
    Ok(())
}
