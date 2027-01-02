//! The real router, storage and Vault against a loopback provider.
use super::*;
use crate::{App, Args, db::Db, tenants::Accounts};
use axum::routing::any;
use clap::Parser;
use serde_json::{Value, json};
use std::sync::atomic::{AtomicU16, Ordering::SeqCst};

/// Part of every credential, code and token in these tests.
const SECRET: &str = "FIXTURE-SECRET";
const CODE: &str = "TEST-CODE";

struct Upstream {
    base: String,
    /// Status of the account vendor's model list.
    account: Arc<AtomicU16>,
}

async fn upstream() -> Upstream {
    let account = Arc::new(AtomicU16::new(200));
    let status = account.clone();
    let list = || {
        json!({"data":[{"id":"model-b"},{"id":"model-a","context_window":123456,
        "max_input_tokens":120000,"max_output_tokens":8192}]})
    };
    let router = Router::new()
        .route(
            "/token",
            post(|| async {
                Json(json!({"access_token":format!("{SECRET}-access"),
                    "refresh_token":format!("{SECRET}-refresh"),"expires_in":3600}))
            }),
        )
        // The account vendors' own list.
        .route(
            "/models",
            get(move |uri: axum::http::Uri, headers: axum::http::HeaderMap| async move {
                let status = StatusCode::from_u16(status.load(SeqCst)).unwrap();
                let version = headers["version"].to_str().unwrap();
                assert_eq!(uri.query().unwrap(), format!("client_version={version}"));
                let slug = if version == "0.180.0" { "account-model" } else { version };
                (status, Json(json!({"models":[{"slug":slug,"context_window":123456}],"error":SECRET})))
            }),
        )
        .route(
            "/{case}/models",
            any(move |Path(case): Path<String>, headers: axum::http::HeaderMap| async move {
                let key = headers.get("authorization").and_then(|v| v.to_str().ok()).unwrap_or_default();
                let failed = |status: u16| {
                    (StatusCode::from_u16(status).unwrap(), Json(json!({"error":{"message":SECRET}})))
                };
                match case.as_str() {
                    "inline" => {
                        let valid = !headers.contains_key("um-secret-1")
                            && match key {
                                "" => !headers.contains_key("x-old"),
                                _ if key == format!("Basic {SECRET}-key:{SECRET}-slot") => {
                                    headers.get("x-old").is_some_and(|v| v == "static-value")
                                }
                                _ if key == format!("Basic {SECRET}-new:{SECRET}-slot") => {
                                    headers.get("x-old").is_some_and(|v| v == "static-value" || v == "public")
                                }
                                _ => false,
                            };
                        if valid { (StatusCode::OK, Json(list())) } else { failed(401) }
                    }
                    "ok" => (StatusCode::OK, Json(list())),
                    "keyed" if key == format!("Bearer {SECRET}-key") => (StatusCode::OK, Json(list())),
                    "keyed" => failed(401),
                    "object" => (StatusCode::OK, Json(json!({"hello":SECRET}))),
                    "string" => (StatusCode::OK, Json(json!(SECRET))),
                    "bad-key" => (
                        StatusCode::BAD_REQUEST,
                        Json(json!({"error":{"message":"API key not valid. Please pass a valid API key."}})),
                    ),
                    status => failed(status.parse().unwrap()),
                }
            }),
        );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    Upstream { base, account }
}

#[derive(Clone, Default)]
struct Log(Arc<Mutex<Vec<u8>>>);
impl std::io::Write for Log {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(bytes);
        Ok(bytes.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

struct Server {
    dir: Arc<tempfile::TempDir>,
    up: Arc<Upstream>,
    app: Arc<App>,
    base: String,
    http: reqwest::Client,
    log: Log,
    _logging: tracing::subscriber::DefaultGuard,
}

impl Server {
    async fn new() -> Self {
        Self::open(Arc::new(tempfile::tempdir().unwrap()), Arc::new(upstream().await)).await
    }

    /// The same steps as `serve`.
    async fn open(dir: Arc<tempfile::TempDir>, up: Arc<Upstream>) -> Self {
        let log = Log::default();
        let writer = log.clone();
        let subscriber = tracing_subscriber::fmt()
            .with_max_level(tracing::Level::DEBUG)
            .with_writer(move || writer.clone())
            .finish();
        let _logging = tracing::subscriber::set_default(subscriber);
        let mut args = Args::parse_from(["unum-server", "--setup-code", CODE]);
        args.data_dir = dir.path().into();
        args.llm_base_url = format!("{}/keyed", up.base);
        args.llm_api_key = Some(format!("{SECRET}-key"));
        let db =
            Db::connect(&unum_test_db::for_path(&dir.path().join("core.db")).await.unwrap()).await.unwrap();
        let store = Store::new(db.clone());
        let auth = oidc::Auth::load().unwrap();
        let hub = env_hub::Environments::open(dir.path().join("environments"), None).await.unwrap();
        let (vault, browser) = ::vault::Vault::open(dir.path().join("vault"), None, None).await.unwrap();
        vault.accounts().mock_accounts(up.base.clone());
        store.validate_llm().await.unwrap();
        recover(&store, &vault).await.unwrap();
        let accounts = Accounts::load(&store, &auth).await.unwrap();
        let app =
            App::assemble(args, db, store, auth, (accounts, hub, vault, browser), CODE.into()).await.unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}/api/", listener.local_addr().unwrap());
        let router = router(app.clone());
        tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        Self { dir, up, app, base, http: reqwest::Client::new(), log, _logging }
    }

    async fn restart(self) -> Self {
        let (dir, up) = (self.dir.clone(), self.up.clone());
        drop(self);
        Self::open(dir, up).await
    }

    /// Every response is searched for credentials.
    async fn call(&self, method: &str, path: &str, token: &str, body: Value) -> (u16, Value) {
        let mut request =
            self.http.request(method.parse().unwrap(), format!("{}{path}", self.base)).json(&body);
        if !token.is_empty() {
            request = request.bearer_auth(token);
        }
        let response = request.send().await.unwrap();
        let status = response.status().as_u16();
        let text = response.text().await.unwrap();
        assert!(!text.contains(SECRET), "{method} {path} returned a credential");
        (status, serde_json::from_str(&text).unwrap_or(Value::String(text)))
    }

    async fn ok(&self, method: &str, path: &str, token: &str, body: Value) -> Value {
        let (status, body) = self.call(method, path, token, body).await;
        assert_eq!(status, 200, "{method} {path}: {body}");
        body
    }

    async fn fails(&self, method: &str, path: &str, token: &str, body: Value, status: u16, code: &str) {
        let (actual, reply) = self.call(method, path, token, body).await;
        assert_eq!((actual, reply["code"].as_str()), (status, Some(code)), "{method} {path}: {reply}");
        assert!(reply["error"].as_str().is_some_and(|s| !s.is_empty()));
    }

    async fn setup(&self) -> String {
        let body = self.ok("POST", "setup", "", account(json!({}))).await;
        body["token"].as_str().unwrap().into()
    }

    async fn check(&self, token: &str, connection: Value) -> Value {
        self.ok("POST", CHECK, token, json!({"connection":connection})).await
    }

    async fn callback(&self, token: &str, setup: Value) -> Value {
        let body = if setup.is_null() { json!({}) } else { json!({"setup":setup}) };
        let started = self.ok("POST", "llm/connections/account/codex/start", token, body).await;
        let url = reqwest::Url::parse(started["url"].as_str().unwrap()).unwrap();
        let state = url.query_pairs().find(|(k, _)| k == "state").unwrap().1.into_owned();
        json!({"kind":"account","vendor":"codex","callback":format!("{SECRET}-code#{state}")})
    }

    async fn draft_credentials(&self) -> usize {
        self.app.vault.drafts().await.unwrap().len()
    }

    async fn credentials(&self) -> Vec<Uuid> {
        self.app.vault.list().await.unwrap().into_iter().map(|s| s.id).collect()
    }

    fn local(&self, case: &str) -> Value {
        json!({"kind":"preset","preset":"ollama","base_url":format!("{}/{case}", self.up.base),
            "api_key":format!("{SECRET}-key")})
    }

    fn custom(&self, case: &str) -> Value {
        json!({"kind":"custom","base_url":format!("{}/{case}", self.up.base),"protocol":"chat","auth":"bearer",
            "auth_header":"","header_templates":{},"extra_body":{},"api_key":format!("{SECRET}-key"),"headers":{}})
    }

    async fn finish(self) {
        let raw: Vec<String> = sqlx::query_scalar("SELECT value FROM settings")
            .fetch_all(&self.app.store.db.pool)
            .await
            .unwrap();
        assert!(!raw.concat().contains(SECRET), "credential in settings");
        let log = String::from_utf8(self.log.0.lock().unwrap().clone()).unwrap();
        assert!(!log.is_empty() && !log.contains(SECRET), "credential in logs");
    }
}

const CHECK: &str = "llm/connections/check";
const PROVIDERS: &str = "settings/providers";

fn account(extra: Value) -> Value {
    let mut body = json!({"email":"admin@example.org","setup_code":CODE,"password":"test password",
        "device_name":"test"});
    body.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
    body
}

#[tokio::test]
async fn failures_are_classified_and_leave_nothing_behind() {
    let s = Server::new().await;
    let token = s.setup().await;
    for (case, status, code) in [
        ("401", 400, "key_rejected"),
        ("403", 400, "key_rejected"),
        ("bad-key", 400, "key_rejected"),
        ("408", 502, "unreachable"),
        ("429", 502, "unreachable"),
        ("500", 502, "unreachable"),
        ("503", 502, "unreachable"),
        ("418", 400, "invalid"),
    ] {
        for connection in [s.local(case), s.custom(case)] {
            s.fails("POST", CHECK, &token, json!({"connection":connection}), status, code).await;
        }
    }
    let mut closed = s.local("ok");
    closed["base_url"] = json!("http://127.0.0.1:1/v1");
    s.fails("POST", CHECK, &token, json!({"connection":closed}), 502, "unreachable").await;
    assert_eq!(s.draft_credentials().await, 0);
    for case in ["404", "405", "501", "object", "string"] {
        let checked = s.check(&token, s.local(case)).await;
        assert_eq!((&checked["listing"], &checked["models"]), (&json!("unsupported"), &json!([])), "{case}");
    }
    let checked = s.check(&token, s.local("keyed")).await;
    assert_eq!((&checked["listing"], &checked["models"]), (&json!("ok"), &json!(["model-a", "model-b"])));
    assert_eq!(s.draft_credentials().await, 1, "a new check displaces the previous one");
    assert!(s.credentials().await.is_empty(), "drafts are not listed in Vault");
    s.finish().await;
}

#[tokio::test]
async fn invalid_connections_are_refused_before_any_request() {
    let s = Server::new().await;
    let token = s.setup().await;
    let mut cases = vec![
        json!({"kind":"preset","preset":"openai"}),
        json!({"kind":"preset","preset":"openai","api_key":" "}),
        json!({"kind":"preset","preset":"openai","api_key":"x","base_url":"https://example.org"}),
        json!({"kind":"preset","preset":"ollama"}),
        json!({"kind":"preset","preset":"codex","api_key":"x"}),
        json!({"kind":"preset","preset":"custom","base_url":"https://example.org"}),
        json!({"kind":"preset","preset":"openai-responses","api_key":"x"}),
        json!({"kind":"account","vendor":"openai","callback":"x"}),
        json!({"kind":"server"}),
    ];
    for fields in [
        json!({"protocol":"unknown"}),
        json!({"auth":"account"}),
        json!({"auth":"none"}),
        json!({"auth":"bearer","auth_header":"x-key"}),
        json!({"auth":"header","auth_header":""}),
        json!({"auth":"header","auth_header":"Host"}),
        json!({"auth":"header","auth_header":"x-key","headers":{"X-Key":"v"}}),
        json!({"api_key":"a\nb"}),
        json!({"header_templates":{"Authorization":"v"}}),
        json!({"header_templates":{"Authorization":"Bearer $API_KEY"}}),
        json!({"auth":"none","header_templates":{"Authorization":"public"},"api_key":null}),
        json!({"auth":"none","header_templates":{"Authorization":"$API_KEY"},"api_key":null}),
        json!({"header_templates":{"cookie":"$$API_KEY"}}),
        json!({"header_templates":{"x-data":"$SECRET_1"}}),
        json!({"header_templates":{"x-data":"$SECRET_1A"}}),
        json!({"header_templates":{"Um-Secret-1":"$API_KEY"}}),
        json!({"headers":{"um-secret-1":"orphan"}}),
        json!({"auth":"header","auth_header":"um-secret-1"}),
        json!({"auth":"header","auth_header":"x-key","header_templates":{"X-Key":"$API_KEY"}}),
        json!({"header_templates":{"X-Data":"$UNKNOWN"}}),
        json!({"header_templates":{"X-A":"1","x-a":"2"}}),
        json!({"header_templates":{"X-A":"1"},"headers":{"x-a":"2"}}),
        json!({"base_url":"ftp://example.org"}),
        json!({"base_url":"https://user:pass@example.org"}),
        json!({"base_url":"https://example.org?key=1"}),
    ] {
        let mut connection = s.custom("ok");
        connection.as_object_mut().unwrap().extend(fields.as_object().unwrap().clone());
        cases.push(connection);
    }
    for key in [
        "model",
        "input",
        "messages",
        "contents",
        "system",
        "instructions",
        "systemInstruction",
        "system_instruction",
        "stream",
        "stream_options",
        "tools",
        "tool_choice",
        "toolConfig",
        "max_tokens",
        "max_completion_tokens",
        "max_output_tokens",
        "generationConfig",
        "store",
        "reasoning_effort",
    ] {
        let mut connection = s.custom("ok");
        connection["extra_body"] = json!({(key):false});
        cases.push(connection);
    }
    for connection in cases {
        s.fails("POST", CHECK, &token, json!({"connection":connection}), 400, "invalid").await;
    }
    let keep = json!({"connection":s.local("ok"),"keep_credentials":true});
    s.fails("POST", CHECK, &token, keep, 400, "invalid").await;
    let unknown = json!({"connection":s.local("ok"),"replace":Uuid::new_v4()});
    s.fails("POST", CHECK, &token, unknown, 404, "invalid").await;
    s.finish().await;
}

#[tokio::test]
async fn drafts_are_private_single_use_and_expire() {
    let s = Server::new().await;
    let token = s.setup().await;
    let (_, second) = s.app.store.create_session("second", None).await.unwrap();
    let member =
        json!({"email":"member@example.org","display_name":"M","role":"user","password":"test password"});
    s.ok("POST", "admin/users", &token, member).await;
    let login = json!({"email":"member@example.org","password":"test password","device_name":"m"});
    let other = s.ok("POST", "auth/login", "", login).await["token"].as_str().unwrap().to_owned();

    assert_eq!(s.call("POST", CHECK, "", json!({"connection":s.local("ok")})).await.0, 401);
    let draft = s.check(&token, s.local("ok")).await["draft_id"].clone();
    let save = json!({"draft_id":draft});
    for stranger in [&second, &other] {
        s.fails("POST", PROVIDERS, stranger, save.clone(), 410, "draft_expired").await;
        let retry = json!({"connection":{"kind":"draft","draft_id":draft}});
        s.fails("POST", CHECK, stranger, retry, 410, "draft_expired").await;
    }
    // A rejected name or model leaves the draft usable.
    for extra in [json!({"name":" "}), json!({"default_model":" "}), json!({"default_model":"a\nb"})] {
        let mut body = save.clone();
        body.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        s.fails("POST", PROVIDERS, &token, body, 400, "invalid").await;
    }
    let saved = s.ok("POST", PROVIDERS, &token, save.clone()).await;
    assert_eq!(saved["providers"].as_array().unwrap().len(), 1);
    assert!(saved.get("default_model").is_none());
    s.fails("POST", PROVIDERS, &token, save, 410, "draft_expired").await;
    assert_eq!((s.draft_credentials().await, s.credentials().await.len()), (0, 1));
    assert!(s.ok("GET", PROVIDERS, &other, Value::Null).await["providers"].as_array().unwrap().is_empty());

    let draft = s.check(&token, s.local("ok")).await["draft_id"].clone();
    s.app.drafts.age(TTL);
    s.fails("POST", PROVIDERS, &token, json!({"draft_id":draft}), 410, "draft_expired").await;
    assert_eq!(s.draft_credentials().await, 1);
    s.app.drafts.expire(&s.app.store, &s.app.vault).await;
    assert_eq!((s.draft_credentials().await, s.credentials().await.len()), (0, 1));

    // Separate sessions do not displace each other, but the total is bounded.
    let mut first = Value::Null;
    for i in 0..=MAX_PER_OWNER {
        let (_, token) = s.app.store.create_session("many", None).await.unwrap();
        let draft = s.check(&token, s.local("ok")).await["draft_id"].clone();
        if i == 0 {
            first = json!([token, draft]);
        }
    }
    assert_eq!(s.draft_credentials().await, MAX_PER_OWNER);
    let body = json!({"draft_id":first[1]});
    s.fails("POST", PROVIDERS, first[0].as_str().unwrap(), body, 410, "draft_expired").await;
    s.finish().await;
}

#[tokio::test]
async fn a_restart_removes_orphans_but_never_a_credential_in_use() {
    let s = Server::new().await;
    let token = s.setup().await;
    let draft: Uuid =
        serde_json::from_value(s.check(&token, s.local("ok")).await["draft_id"].clone()).unwrap();
    // Stopped after the settings were written, before Vault heard about it.
    let session = s.app.store.sessions().await[0].id;
    let taken = s.app.drafts.take(draft, crate::PRIMARY, session).ok().unwrap();
    let mut c = Connections::default();
    let kept = add(&mut c, &taken, None, None).ok().unwrap();
    s.app.store.set_llm(&c).await.unwrap();
    let orphan = s.check(&token, s.local("ok")).await["draft_id"].clone();
    assert_eq!(s.draft_credentials().await, 2);
    let s = s.restart().await;
    assert_eq!(s.draft_credentials().await, 0);
    assert_eq!(s.credentials().await, [kept.credential.unwrap()]);
    s.fails("POST", PROVIDERS, &token, json!({"draft_id":orphan}), 410, "draft_expired").await;
    let models = s.ok("GET", &format!("{PROVIDERS}/{}/models", kept.id), &token, Value::Null).await;
    assert_eq!(models, json!(["model-a", "model-b"]));
    s.finish().await;
}

#[tokio::test]
async fn an_account_draft_survives_an_unavailable_model_list() {
    let s = Server::new().await;
    let token = s.setup().await;
    let (_, second) = s.app.store.create_session("second", None).await.unwrap();
    let foreign = s.callback(&second, Value::Null).await;
    s.fails("POST", CHECK, &token, json!({"connection":foreign}), 400, "sign_in_failed").await;

    for status in [429, 500, 503] {
        s.up.account.store(status, SeqCst);
        let connection = s.callback(&token, Value::Null).await;
        let checked = s.check(&token, connection.clone()).await;
        assert_eq!((&checked["listing"], &checked["models"]), (&json!("unreachable"), &json!([])));
        // The code is spent.
        s.fails("POST", CHECK, &token, json!({"connection":connection}), 400, "sign_in_failed").await;
    }
    s.up.account.store(500, SeqCst);
    let connection = s.callback(&token, Value::Null).await;
    let id = s.check(&token, connection).await["draft_id"].clone();
    let retry = json!({"kind":"draft","draft_id":id});
    s.fails("POST", CHECK, &second, json!({"connection":retry}), 410, "draft_expired").await;
    let still = s.check(&token, retry.clone()).await;
    assert_eq!((&still["draft_id"], &still["listing"]), (&id, &json!("unreachable")));
    s.up.account.store(404, SeqCst);
    assert_eq!(s.check(&token, retry.clone()).await["listing"], "unsupported");
    s.up.account.store(200, SeqCst);
    s.app.drafts.age(TTL / 2);
    for _ in 0..2 {
        let listed = s.check(&token, retry.clone()).await;
        assert_eq!(listed, json!({"draft_id":id,"models":["account-model"],"listing":"ok"}));
    }
    let targeted = json!({"connection":retry,"keep_credentials":true});
    s.fails("POST", CHECK, &token, targeted, 400, "invalid").await;
    // Retrying did not extend its life.
    s.app.drafts.age(TTL / 2);
    s.fails("POST", CHECK, &token, json!({"connection":retry}), 410, "draft_expired").await;
    let unknown = json!({"connection":{"kind":"draft","draft_id":Uuid::new_v4()}});
    s.fails("POST", CHECK, &token, unknown, 410, "draft_expired").await;

    s.app.drafts.expire(&s.app.store, &s.app.vault).await;
    // The account signed in but may not be used.
    for status in [401, 403] {
        s.up.account.store(status, SeqCst);
        let connection = s.callback(&token, Value::Null).await;
        s.fails("POST", CHECK, &token, json!({"connection":connection}), 400, "sign_in_failed").await;
        assert_eq!(s.draft_credentials().await, 0);
        s.up.account.store(500, SeqCst);
        let connection = s.callback(&token, Value::Null).await;
        let id = s.check(&token, connection).await["draft_id"].clone();
        s.up.account.store(status, SeqCst);
        let retry = json!({"connection":{"kind":"draft","draft_id":id}});
        s.fails("POST", CHECK, &token, retry.clone(), 400, "sign_in_failed").await;
        assert_eq!(s.draft_credentials().await, 0);
        s.fails("POST", CHECK, &token, retry, 410, "draft_expired").await;
    }
    s.finish().await;
}

#[tokio::test]
async fn first_run_can_sign_in_to_an_account() {
    let s = Server::new().await;
    let start = "llm/connections/account/codex/start";
    let setup = json!({"setup_code":CODE});
    for path in [start, CHECK] {
        let body = json!({"setup":{"setup_code":"WRONG"},"connection":{"kind":"server"}});
        let body = if path == start { json!({"setup":body["setup"]}) } else { body };
        assert_eq!(s.call("POST", path, "", body).await.0, 403);
    }
    assert_eq!(s.call("POST", start, "", json!({})).await.0, 401);
    let server = s.ok("POST", CHECK, "", json!({"setup":setup,"connection":{"kind":"server"}})).await;
    assert_eq!(server["models"], json!(["model-a", "model-b"]));
    assert_eq!(s.draft_credentials().await, 1);

    s.up.account.store(500, SeqCst);
    let connection = s.callback("", setup.clone()).await;
    let checked = s.ok("POST", CHECK, "", json!({"setup":setup,"connection":connection})).await;
    assert_eq!(checked["listing"], "unreachable");
    s.up.account.store(200, SeqCst);
    let draft = checked["draft_id"].clone();
    let retry = json!({"kind":"draft","draft_id":draft});
    assert_eq!(s.call("POST", CHECK, "", json!({"connection":retry})).await.0, 401);
    let listed = s.ok("POST", CHECK, "", json!({"setup":setup,"connection":retry})).await;
    assert_eq!((&listed["draft_id"], &listed["listing"]), (&draft, &json!("ok")));

    let connection = json!({"draft_id":draft,"default_model":"account-model"});
    for bad in [
        json!({"password":"short","connection":connection}),
        json!({"connection":{"draft_id":draft,"default_model":" "}}),
        json!({"email":"invalid","connection":connection}),
    ] {
        assert_eq!(s.call("POST", "setup", "", account(bad)).await.0, 400);
        assert!(!s.app.store.is_configured().await.unwrap());
    }
    // Replaced fields are refused, not ignored.
    assert_eq!(s.call("POST", "setup", "", account(json!({"use_server_key":true}))).await.0, 422);
    let done = s.ok("POST", "setup", "", account(json!({"connection":connection}))).await;
    let token = done["token"].as_str().unwrap();
    let saved = s.ok("GET", PROVIDERS, token, Value::Null).await;
    let p = &saved["providers"][0];
    assert_eq!(
        (&p["name"], &p["kind"], &p["preset"]),
        (&json!("OpenAI Codex"), &json!("account"), &json!("codex"))
    );
    assert_eq!(saved["default_model"], json!({"provider":p["id"],"model":"account-model"}));
    assert_eq!((s.draft_credentials().await, s.credentials().await.len()), (0, 1));

    // Setup access ends with setup, with or without a session.
    for (path, body) in
        [(start, json!({"setup":setup})), (CHECK, json!({"setup":setup,"connection":s.local("ok")}))]
    {
        assert_eq!(s.call("POST", path, "", body.clone()).await.0, 401);
        s.fails("POST", path, token, body, 400, "invalid").await;
    }
    s.finish().await;
}

#[tokio::test]
async fn model_limits_are_independent_of_each_other_and_discovery() {
    let s = Server::new().await;
    let token = s.setup().await;
    let draft = s.check(&token, s.local("ok")).await["draft_id"].clone();
    let saved = s.ok("POST", PROVIDERS, &token, json!({"draft_id":draft,"default_model":"model-b"})).await;
    let path = format!("{PROVIDERS}/{}", saved["providers"][0]["id"].as_str().unwrap());
    let options = format!("{path}/options?model=model-a");
    let hints = s.ok("GET", &options, &token, Value::Null).await;
    assert_eq!(hints["automatic_window"], json!({"window":123456,"window_source":"provider"}));
    assert_eq!(hints["automatic_input"], 120000);
    assert_eq!(hints["automatic_output"], 8192);

    let app = s.app.for_owner(crate::PRIMARY);
    let effective = async || {
        let p = app.store.llm().await.unwrap().providers.remove(0);
        let llm = LlmClient::for_model(&p, &app.vault, Uuid::nil(), &app.models, "model-a".into(), None);
        (llm.input_limit, llm.known_output_limit())
    };
    assert_eq!(effective().await, (Some(120000), Some(8192)));
    let initial = json!({"model_overrides":{"m":{"context_window":4096}},"model_efforts":{"m":"high"}});
    let before = s.ok("PATCH", &path, &token, initial).await;
    let inputs = json!({"model-a":1024,"m":100000000});
    let outputs = json!({"model-a":1,"m":100000000});
    s.ok("PATCH", &path, &token, json!({"model_input_overrides":inputs})).await;
    let edited = s.ok("PATCH", &path, &token, json!({"model_output_overrides":outputs})).await;
    let p = &edited["providers"][0];
    assert_eq!(effective().await, (Some(1024), Some(1)));
    assert_eq!(p["model_input_overrides"], inputs);
    assert_eq!(p["model_output_overrides"], outputs);
    assert_eq!(p["automatic_inputs"], json!({"model-a":120000}));
    assert_eq!(p["automatic_outputs"], json!({"model-a":8192}));
    assert_eq!(s.ok("GET", &options, &token, Value::Null).await, hints);
    for body in [
        json!({"model_input_overrides":{" m":1024}}),
        json!({"model_output_overrides":{"":1}}),
        json!({"model_input_overrides":{"m":1023}}),
        json!({"model_input_overrides":{"m":100000001}}),
        json!({"model_input_overrides":{},"model_output_overrides":{"m":0}}),
        json!({"model_output_overrides":{"m":100000001}}),
    ] {
        assert_eq!(s.call("PATCH", &path, &token, body).await.0, 400);
    }
    assert_eq!(s.ok("GET", PROVIDERS, &token, Value::Null).await, edited);
    let partial = s.ok("PATCH", &path, &token, json!({"model_input_overrides":{}})).await;
    assert_eq!(effective().await, (Some(120000), Some(1)));
    assert_eq!(partial["providers"][0]["model_output_overrides"], outputs);
    s.ok("PATCH", &path, &token, json!({"model_output_overrides":{}})).await;
    assert_eq!(s.ok("GET", PROVIDERS, &token, Value::Null).await, before);
    s.finish().await;
}

#[tokio::test]
async fn a_failed_change_leaves_the_connection_and_credential_intact() {
    let s = Server::new().await;
    let token = s.setup().await;
    let draft = s.check(&token, s.local("keyed")).await["draft_id"].clone();
    let saved = s.ok("POST", PROVIDERS, &token, json!({"draft_id":draft,"default_model":"model-a"})).await;
    let id = saved["providers"][0]["id"].as_str().unwrap().to_owned();
    let path = format!("{PROVIDERS}/{id}");
    assert!(saved["providers"][0]["codex_default_version"].is_null());
    let credential = s.credentials().await;
    let edits = json!({"name":"Mine","model_input_overrides":{"m":2048},"model_output_overrides":{"m":512},
            "model_overrides":{"m":{"context_window":2048}},"model_efforts":{"m":"high"}});
    let before = s.ok("PATCH", &path, &token, edits).await;
    assert_eq!(
        before["providers"][0]["automatic_windows"]["model-a"],
        json!({"window":123456,"window_source":"provider"})
    );
    let replace =
        |connection: Value, keep: bool| json!({"replace":id,"keep_credentials":keep,"connection":connection});
    let bare = |mut connection: Value| {
        connection.as_object_mut().unwrap().remove("api_key");
        connection
    };
    s.fails("POST", CHECK, &token, replace(s.local("401"), false), 400, "key_rejected").await;
    s.fails("POST", CHECK, &token, replace(s.local("500"), false), 502, "unreachable").await;
    // A saved secret only goes where it already went.
    s.fails("POST", CHECK, &token, replace(bare(s.local("ok")), true), 400, "invalid").await;
    s.fails("POST", CHECK, &token, replace(s.local("keyed"), true), 400, "invalid").await;
    let mut header = bare(s.custom("keyed"));
    header["auth"] = json!("header");
    header["auth_header"] = json!("x-key");
    s.fails("POST", CHECK, &token, replace(header, true), 400, "invalid").await;
    let switch = s.callback(&token, Value::Null).await;
    s.fails("POST", CHECK, &token, replace(switch, false), 400, "invalid").await;
    for (body, code) in [
        (json!({"codex_version":"1.2.3"}), 400),
        (json!({"codex_version":""}), 400),
        (json!({"name":""}), 400),
        (json!({"model_overrides":{" m":{"context_window":2048}}}), 400),
        (json!({"model_overrides":{"m":{"context_window":1023}}}), 400),
        (json!({"model_efforts":{"m":"NOT VALID"}}), 400),
        (json!({"draft_id":Uuid::new_v4()}), 410),
        (json!({"preset":"openai"}), 422),
    ] {
        assert_eq!(s.call("PATCH", &path, &token, body).await.0, code);
    }
    // A draft for a new connection cannot be applied to an existing one, or the reverse.
    let fresh = s.check(&token, s.local("ok")).await["draft_id"].clone();
    s.fails("PATCH", &path, &token, json!({"draft_id":fresh}), 400, "invalid").await;
    let kept = s.ok("POST", CHECK, &token, replace(bare(s.custom("keyed")), true)).await["draft_id"].clone();
    s.fails("POST", PROVIDERS, &token, json!({"draft_id":kept}), 400, "invalid").await;
    assert_eq!(s.ok("GET", PROVIDERS, &token, Value::Null).await, before);
    assert_eq!(s.credentials().await, credential);

    // Switching to Custom keeps the secret and everything learned about the endpoint.
    let custom = s.ok("PATCH", &path, &token, json!({"draft_id":kept})).await;
    let p = &custom["providers"][0];
    assert_eq!((&p["kind"], &p["name"], &p["id"]), (&json!("custom"), &json!("Mine"), &json!(id)));
    assert!(p.get("preset").is_none());
    for field in [
        "model_overrides",
        "model_input_overrides",
        "model_output_overrides",
        "model_efforts",
        "automatic_windows",
        "automatic_inputs",
        "automatic_outputs",
    ] {
        assert_eq!(p[field], before["providers"][0][field], "{field}");
    }
    assert_eq!(custom["default_model"], before["default_model"]);
    assert_eq!(s.credentials().await, credential);

    // Two devices change the same connection: the later draft is stale.
    let (_, second) = s.app.store.create_session("second", None).await.unwrap();
    let a = s.ok("POST", CHECK, &token, replace(s.local("ok"), false)).await["draft_id"].clone();
    let b = s.ok("POST", CHECK, &second, replace(s.local("keyed"), false)).await["draft_id"].clone();
    s.ok("PATCH", &path, &token, json!({"draft_id":a,"name":"New"})).await;
    s.fails("PATCH", &path, &second, json!({"draft_id":b}), 410, "draft_expired").await;
    assert_eq!(s.credentials().await.len(), 1, "the replaced credential is gone");
    assert_ne!(s.credentials().await, credential);
    s.finish().await;
}

#[tokio::test]
async fn connections_work_without_a_default_model() {
    let s = Server::new().await;
    let token = s.setup().await;
    let save = async |default: Value| {
        let mut body = json!({"draft_id":s.check(&token, s.local("ok")).await["draft_id"]});
        if !default.is_null() {
            body["default_model"] = default;
        }
        s.ok("POST", PROVIDERS, &token, body).await
    };
    save(Value::Null).await;
    let saved = save(Value::Null).await;
    assert_eq!(
        (&saved["providers"][0]["name"], &saved["providers"][1]["name"]),
        (&json!("Ollama"), &json!("Ollama 2"))
    );
    assert!(saved.get("default_model").is_none());
    let ids: Vec<Uuid> = saved["providers"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| serde_json::from_value(p["id"].clone()).unwrap())
        .collect();
    let app = s.app.for_owner(crate::PRIMARY);
    assert_eq!(resolve_model(&app, None, None).await.err().unwrap(), "Configure a default model");
    let mut profile = app.store.agent_profiles().await.unwrap().agents.remove(0);
    let error = profile_llm(&app, &profile, Uuid::nil()).await.err().unwrap();
    assert_eq!(error.to_string(), "Configure a model for this agent");
    // Choosing a model works regardless.
    profile.model = Some(serde_json::from_value(json!({"provider":ids[1],"model":"chosen"})).unwrap());
    let llm = profile_llm(&app, &profile, Uuid::nil()).await.unwrap();
    assert_eq!((llm.provider_id, llm.model.as_str()), (ids[1], "chosen"));

    let default = |id: Uuid, model: &str| json!({"provider":id,"model":model});
    let path = format!("{PROVIDERS}/default");
    s.fails("PUT", &path, &token, default(ids[0], " "), 400, "invalid").await;
    s.fails("PUT", &path, &token, default(Uuid::new_v4(), "m"), 404, "invalid").await;
    let set = s.ok("PUT", &path, &token, default(ids[0], "model-a")).await;
    assert_eq!(set["default_model"], default(ids[0], "model-a"));
    assert!(resolve_model(&app, None, None).await.is_ok());
    s.fails("DELETE", &format!("{PROVIDERS}/{}", ids[0]), &token, Value::Null, 409, "invalid").await;
    s.ok("DELETE", &format!("{PROVIDERS}/{}", ids[1]), &token, Value::Null).await;
    let left = s.ok("DELETE", &format!("{PROVIDERS}/{}", ids[0]), &token, Value::Null).await;
    assert!(left["providers"].as_array().unwrap().is_empty() && left.get("default_model").is_none());
    assert!(s.credentials().await.is_empty());
    s.finish().await;
}

#[tokio::test]
async fn a_configured_window_wins_without_hiding_the_reported_one() {
    use unum_proto::client::WindowSource::{Configured, Known, Provider as Reported};
    let s = Server::new().await;
    let token = s.setup().await;
    let draft = s.check(&token, s.local("ok")).await["draft_id"].clone();
    s.ok("POST", PROVIDERS, &token, json!({"draft_id":draft})).await;
    let app = s.app.for_owner(crate::PRIMARY);
    let mut p = app.store.llm().await.unwrap().providers.remove(0);
    assert_eq!(app.models.for_provider(&p, "model-a", None), (123_456, Reported));
    p.model_overrides = serde_json::from_value(json!({"model-a":{"context_window":1_000_000}})).unwrap();
    let draft = app.conversations.draft(None);
    for (conversation, expected) in [(None, 1_000_000), (Some(8192), 8192)] {
        let llm =
            LlmClient::for_model(&p, &app.vault, Uuid::nil(), &app.models, "model-a".into(), conversation);
        let manager = crate::context::Manager::for_chat(Some(&draft), &llm, "system", &[]).unwrap();
        let usage = manager.estimate(&draft).await.unwrap();
        assert_eq!((usage.window, usage.window_source), (expected, Configured));
        // A larger configured window does not discard the separate provider input limit.
        let expected_budget =
            crate::context::history_budget(expected, usage.fixed).min(120_000 - 120_000 / 20 - usage.fixed);
        assert_eq!(usage.budget, expected_budget);
    }
    assert_eq!(app.models.for_provider(&p, "claude-x", None), (200_000, Known));
    s.finish().await;
}

#[tokio::test]
async fn codex_version_is_per_connection_and_survives_reauthentication() {
    let s = Server::new().await;
    let token = s.setup().await;
    for _ in 0..2 {
        let draft = s.check(&token, s.callback(&token, Value::Null).await).await;
        s.ok("POST", PROVIDERS, &token, json!({"draft_id":draft["draft_id"]})).await;
    }
    let saved = s.ok("GET", PROVIDERS, &token, Value::Null).await;
    let p = &saved["providers"][0];
    assert_eq!(p.get("codex_version"), Some(&Value::Null));
    assert_eq!(p["codex_default_version"], "0.180.0");
    let id = p["id"].as_str().unwrap();
    let path = format!("{PROVIDERS}/{id}");
    for bad in [
        "1",
        "1.2",
        "1..3",
        "1.2.3.4",
        "1.2.3-beta",
        "01.2.3",
        "0.00.1",
        "0.1.02",
        "1.2.100000",
        " 1.2.3",
        "1.2.3\n",
        "+1.2.3",
    ] {
        s.fails("PATCH", &path, &token, json!({"codex_version":bad}), 400, "invalid").await;
    }
    for bad in [Value::Null, json!(123)] {
        assert_eq!(s.call("PATCH", &path, &token, json!({"codex_version":bad})).await.0, 422);
    }
    let version = "99999.0.12345";
    let edited = s
        .ok("PATCH", &path, &token, json!({"codex_version":version,"model_efforts":{"account-model":"high"}}))
        .await;
    assert_ne!(edited["providers"][0]["automatic_windows"]["account-model"]["window_source"], "provider");
    assert_eq!(edited["providers"][1], saved["providers"][1]);
    let s = s.restart().await;
    assert_eq!(s.ok("GET", &format!("{path}/models"), &token, Value::Null).await, json!([version]));
    let connection = s.callback(&token, Value::Null).await;
    let draft = s.ok("POST", CHECK, &token, json!({"replace":id,"connection":connection})).await;
    assert_eq!(draft["models"], json!([version]));
    let updated = s.ok("PATCH", &path, &token, json!({"draft_id":draft["draft_id"]})).await;
    assert_eq!(updated["providers"][0]["codex_version"], version);
    let reset = s.ok("PATCH", &path, &token, json!({"codex_version":""})).await;
    assert_eq!(reset["providers"][0].get("codex_version"), Some(&Value::Null));
    assert_eq!(s.ok("GET", &format!("{path}/models"), &token, Value::Null).await, json!(["account-model"]));
    s.finish().await;
}

#[tokio::test]
async fn inline_credentials_are_derived_only_for_the_same_connection() {
    let s = Server::new().await;
    let token = s.setup().await;
    let mut custom = s.custom("inline");
    custom["auth"] = json!("none");
    custom["header_templates"] = json!({"Authorization":"Basic ${API_KEY}:$SECRET_1"});
    custom["headers"] = json!({"um-secret-1":format!("{SECRET}-slot"),"x-old":"static-value"});
    let checked = s.check(&token, custom.clone()).await;
    let saved = s.ok("POST", PROVIDERS, &token, json!({"draft_id":checked["draft_id"]})).await;
    let provider = &saved["providers"][0];
    assert_eq!(provider["key_source"], "vault");
    assert_eq!(provider["header_names"], json!(["um-secret-1", "x-old"]));
    let id = provider["id"].as_str().unwrap();
    let edit = |connection: &Value| json!({"connection":connection,"replace":id,"keep_credentials":true});
    let save = async |conn: &Value| {
        let draft = s.ok("POST", CHECK, &token, edit(conn)).await;
        s.ok("PATCH", &format!("{PROVIDERS}/{id}"), &token, json!({"draft_id":draft["draft_id"]})).await
    };
    let original = s.credentials().await;
    custom["api_key"] = Value::Null;
    custom["headers"] = json!({});
    save(&custom).await;
    assert_eq!(original, s.credentials().await);
    custom["api_key"] = json!(format!("{SECRET}-new"));
    let mut changed = custom.clone();
    changed["base_url"] = json!(format!("{}/ok", s.up.base));
    s.fails("POST", CHECK, &token, edit(&changed), 400, "invalid").await;
    save(&custom).await;
    assert_ne!(original, s.credentials().await);
    custom["api_key"] = Value::Null;
    custom["headers"] = json!({"x-old":""});
    custom["header_templates"]["x-old"] = json!("public");
    let result = save(&custom).await;
    assert_eq!(result["providers"][0]["header_names"], json!(["um-secret-1"]));
    custom["header_templates"] = json!({});
    custom["headers"] = json!({});
    let result = save(&custom).await;
    assert_eq!(result["providers"][0]["key_source"], "none");
    assert!(s.credentials().await.is_empty());
    s.finish().await;
}
