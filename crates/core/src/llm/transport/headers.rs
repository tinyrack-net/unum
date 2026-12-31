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
        fields: [("token".into(), "fixture".into()), ("x-static".into(), "$SESSION_ID".into())].into(),
    };
    let credential = vault.proxy_client().create_connection_draft(&secret, &base).await.unwrap();
    let p: Provider = serde_json::from_value(json!({
        "id":Uuid::new_v4(),"name":"mock","credential":credential,"bearer":true,"header_names":["x-static"],
        "model_overrides":{},"model_efforts":{},
        "config":{"kind":"custom","base_url":base,"protocol":"chat","auth":"header","auth_header":"x-test-key",
            "header_templates":{"x-session":"$SESSION_ID","x-req":"$REQUEST_ID","x-req-copy":"$REQUEST_ID","x-model":"$MODEL_ID"},
            "extra_body":{"temperature":0.45,"stream":false}}
    }))?;
    let session = Uuid::new_v4();
    let mut requests = std::collections::HashSet::new();
    for _ in 0..2 {
        let mut t = Transport::provider(&p, p.endpoint(), &vault, session, "default".into());
        let models = t.send(t.get("models")).await?.json::<Value>().await?;
        assert!(models["body"].is_null());
        assert_eq!(models["model"], "default");
        t.context.model = "active".into();
        let req = t.inference_request("chat/completions", &json!({"stream":true}))?;
        let reply = t.send_stream(req).await?.json::<Value>().await?;
        assert_eq!(reply["model"], "active");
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
        "ok":header("x-test-key")=="fixture" && header("x-static")=="$SESSION_ID" && !h.contains_key("authorization")})
}
