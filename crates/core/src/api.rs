//! HTTP API, chat WebSocket and the static web client.

use std::{sync::Arc, time::Duration};

use agent_proto::{
    client::{
        AuthResponse, ChangePasswordRequest, ClientToCore, ConversationSummary, CoreToClient, LlmDefaults,
        LlmModelsRequest, LlmSettingsInput, LlmSettingsView, LoginRequest, ModelSelection, Project,
        PutProject, ServerStatus, SessionView, SetupRequest, TurnModel,
    },
    hub::{CreateEnvRequest, ProviderKind, RepairRequest},
    mcp::{McpAccess, McpConnect, McpServer, PutMcpServer},
    skills::{PutSkill, Skill, SkillAccess, SkillSource, SkillSummary},
    vault::{PutSecret, SecretInfo},
};
use axum::{
    Json, Router,
    extract::{
        FromRequestParts, Path, State,
        ws::{Message, WebSocket, WebSocketUpgrade},
    },
    http::{StatusCode, request::Parts},
    response::{IntoResponse, Response},
    routing::{delete, get, post},
};
use futures::{SinkExt, StreamExt};
use tokio::sync::mpsc;
use tower_http::{
    cors::CorsLayer,
    services::{ServeDir, ServeFile},
};
use tracing::{info, warn};
use uuid::Uuid;

use crate::{
    App,
    chat::{self, Conversation},
    llm::LlmClient,
    store::{LlmSettings, Session},
};

pub(crate) mod oidc;
mod providers;
type AppState = Arc<App>;
mod note_api;
mod schedules;

pub fn router(app: AppState) -> Router {
    let web = ServeDir::new(&app.args.web_dir).fallback(ServeFile::new(app.args.web_dir.join("index.html")));
    let api = Router::new()
        .route("/status", get(status))
        .route("/setup", post(setup))
        .route("/llm/models", post(llm_models))
        .route("/auth/login", post(login))
        .route("/auth/oidc/start", post(oidc::start))
        .route("/auth/oidc/callback", get(oidc::callback))
        .route("/auth/oidc/approve", post(oidc::approve))
        .route("/auth/oidc/decline", post(oidc::decline))
        .route("/auth/oidc/exchange", post(oidc::exchange))
        .route("/auth/oidc/cancel", post(oidc::cancel))
        .route("/auth/logout", post(logout))
        .route("/auth/password", post(change_password))
        .route("/sessions", get(list_sessions))
        .route("/sessions/{id}", delete(delete_session))
        .route("/conversations/{id}/viewer/{request}", post(viewer))
        .route("/conversations", get(list_conversations))
        .route("/conversations/{id}", delete(delete_conversation))
        .route(
            "/settings/features",
            get(note_api::settings).put(note_api::configure).patch(note_api::configure),
        )
        .route("/subagents/{id}/stop", post(stop_subagent))
        .route("/schedules", get(schedules::index).post(schedules::create).put(schedules::configure))
        .route("/schedules/unread", get(schedules::unread))
        .route("/schedules/preview", post(schedules::preview))
        .route("/schedules/{id}", get(schedules::history).post(schedules::change))
        .route("/notes/search", post(note_api::search))
        .route("/notes", post(note_api::write))
        .route("/notes/{id}", get(note_api::read).delete(note_api::delete))
        .route("/projects", get(list_projects).post(create_project))
        .route("/projects/{id}", get(get_project).put(rename_project).delete(delete_project))
        .route("/vault/secrets", get(list_secrets).post(create_secret))
        .route("/vault/secrets/{id}", delete(delete_secret).put(replace_secret))
        .route("/settings/llm", get(get_llm).put(put_llm))
        .route("/settings/providers", get(providers::list).post(providers::create))
        .route("/settings/providers/{id}", delete(providers::remove).put(providers::replace))
        .route("/settings/providers/{id}/default", post(providers::select))
        .route("/settings/providers/{id}/models", get(providers::models))
        .route("/settings/policy", get(get_policy).put(put_policy))
        .route("/settings/skills", get(get_skill_access).put(put_skill_access))
        .route("/settings/mcp", get(get_mcp_access).put(put_mcp_access))
        .route("/mcp", get(list_mcp).post(create_mcp))
        .route("/mcp/{id}", get(get_mcp).delete(delete_mcp))
        .route("/mcp/{id}/enabled", axum::routing::put(set_mcp_enabled))
        .route("/mcp/{id}/token", axum::routing::put(set_mcp_token))
        .route("/mcp/{id}/refresh", post(refresh_mcp))
        .route("/mcp/{id}/connect", post(connect_mcp))
        .route("/apps", get(list_apps))
        .route("/apps/{name}", get(app_info).delete(uninstall_app))
        .route("/apps/{name}/reset", post(reset_app))
        .route("/files", get(shared_files))
        .route("/files/{name}", get(shared_file).put(upload_file).delete(remove_file))
        .route("/skills", get(list_skills).post(create_skill))
        .route("/skills/import", post(import_skill))
        .route("/skills/{id}", get(get_skill).put(update_skill).delete(delete_skill))
        .route("/skills/{id}/enabled", axum::routing::put(set_skill_enabled))
        .route("/skills/{id}/export", get(export_skill))
        .route("/devices", get(list_devices))
        .route("/runtimes", get(list_runtimes))
        .route("/envs", get(list_envs).post(create_env))
        .route("/envs/{name}", delete(delete_env))
        .route("/envs/{name}/repair", post(repair_env))
        .route("/envs/{name}/dir", get(list_env_dir))
        // An unknown API path is an error, not the web client.
        .fallback(|| async { ApiError::new(StatusCode::NOT_FOUND, "no such API endpoint") });
    Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .route("/oauth/callback", get(oauth_callback))
        .route("/ws", get(ws_handler))
        .route(agent_proto::device::DEVICE_PATH, get(device_ws))
        // envd of a "My Computer" environment may dial the server address the
        // app already knows; core relays the socket to env-hub unchanged
        // (env-hub checks the environment token).
        .route(agent_proto::envd::ENVD_PATH, get(envd_relay))
        .nest("/api", api)
        .fallback_service(web)
        // Native and web clients may be served from another origin. Auth is
        // bearer-token based, so permissive CORS does not expose cookies.
        .layer(CorsLayer::very_permissive())
        .with_state(app)
}

// ---------------------------------------------------------------------------
// Errors and auth

pub struct ApiError(StatusCode, String);

impl ApiError {
    fn new(status: StatusCode, msg: impl ToString) -> Self {
        Self(status, msg.to_string())
    }
}

impl From<anyhow::Error> for ApiError {
    fn from(e: anyhow::Error) -> Self {
        Self(StatusCode::BAD_GATEWAY, format!("{e:#}"))
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.0, Json(serde_json::json!({ "error": self.1 }))).into_response()
    }
}

type ApiResult<T> = Result<Json<T>, ApiError>;

/// An authenticated device session.
pub struct Authed(Session);

impl FromRequestParts<AppState> for Authed {
    type Rejection = ApiError;

    async fn from_request_parts(parts: &mut Parts, app: &AppState) -> Result<Self, ApiError> {
        let token =
            bearer(parts).ok_or_else(|| ApiError::new(StatusCode::UNAUTHORIZED, "sign in required"))?;
        app.store
            .authenticate(&token)
            .await
            .map(Authed)
            .ok_or_else(|| ApiError::new(StatusCode::UNAUTHORIZED, "session expired; sign in again"))
    }
}

impl axum::extract::OptionalFromRequestParts<AppState> for Authed {
    type Rejection = ApiError;

    async fn from_request_parts(parts: &mut Parts, app: &AppState) -> Result<Option<Self>, ApiError> {
        match bearer(parts) {
            Some(token) => Ok(app.store.authenticate(&token).await.map(Authed)),
            None => Ok(None),
        }
    }
}

fn bearer(parts: &Parts) -> Option<String> {
    let header = parts
        .headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .map(str::to_string);
    header.or_else(|| parts.uri.query().and_then(|q| url_param(q, "token")))
}

fn url_param(query: &str, key: &str) -> Option<String> {
    query.split('&').find_map(|pair| {
        let (k, v) = pair.split_once('=')?;
        (k == key).then(|| v.to_string())
    })
}

fn session_view(s: &Session, current: Uuid) -> SessionView {
    SessionView {
        auth_method: if s.identity_hash.is_some() { "oidc" } else { "password" }.into(),
        id: s.id,
        name: s.name.clone(),
        created_at: s.created_at,
        last_seen: s.last_seen,
        current: s.id == current,
    }
}

// ---------------------------------------------------------------------------
// Setup and auth

async fn status(State(app): State<AppState>) -> Json<ServerStatus> {
    Json(ServerStatus {
        auth: app.auth.status.clone(),
        name: app.args.server_name.clone(),
        version: env!("CARGO_PKG_VERSION").into(),
        configured: app.store.is_configured().await,
        llm_defaults: LlmDefaults {
            presets: providers::presets(),
            base_url: app.args.llm_base_url.clone(),
            model: app.args.llm_model.clone(),
            has_key: app.args.llm_api_key.as_deref().is_some_and(|k| !k.is_empty()),
        },
    })
}

fn check_setup_code(app: &App, code: &str) -> Result<(), ApiError> {
    let normalize = |s: &str| s.trim().to_uppercase().replace(['-', ' '], "");
    if normalize(code) != normalize(&app.setup_code) {
        return Err(ApiError::new(
            StatusCode::FORBIDDEN,
            "wrong setup code; find it in the agent-core logs (docker compose logs core)",
        ));
    }
    Ok(())
}

// A blank key means reuse only for the same provider endpoint. Shared
// gateways can route different paths to unrelated accounts.
fn same_endpoint(a: &str, b: &str) -> bool {
    a.trim().trim_end_matches('/') == b.trim().trim_end_matches('/')
}

fn server_llm_key<'a>(app: &'a App, base_url: &str) -> Option<&'a str> {
    app.args
        .llm_api_key
        .as_deref()
        .filter(|key| !key.is_empty() && same_endpoint(base_url, &app.args.llm_base_url))
}

fn llm_settings(input: LlmSettingsInput, current: Option<&LlmSettings>) -> LlmSettings {
    let api_key = match input.api_key.filter(|k| !k.trim().is_empty()) {
        Some(k) => Some(k.trim().to_string()),
        None => {
            current.filter(|c| same_endpoint(&input.base_url, &c.base_url)).and_then(|c| c.api_key.clone())
        }
    };
    let mut windows = current.map(|s| s.windows.clone()).unwrap_or_default();
    let key = window_key(&input.base_url, &input.model);
    if let Some(n) = input.context_window {
        if n == 0 {
            windows.remove(&key);
        } else {
            windows.insert(key, n);
        }
    }
    LlmSettings {
        windows,
        base_url: input.base_url.trim().to_string(),
        api_key,
        model: input.model.trim().to_string(),
    }
}

fn window_key(url: &str, model: &str) -> String {
    format!("{}\n{}", url.trim().trim_end_matches('/'), model.trim())
}
fn window(s: &LlmSettings) -> Option<usize> {
    s.windows.get(&window_key(&s.base_url, &s.model)).copied()
}
#[test]
fn saved_key_is_bound_to_the_provider_endpoint() {
    let old = LlmSettings {
        windows: Default::default(),
        base_url: "https://example.test/a".into(),
        model: "one".into(),
        api_key: Some("test".into()),
    };
    let update = |url: &str| {
        llm_settings(
            LlmSettingsInput {
                context_window: None,
                base_url: url.into(),
                model: "two".into(),
                api_key: None,
            },
            Some(&old),
        )
    };
    assert_eq!(update("https://example.test/a/").api_key, old.api_key);
    assert_eq!(update("https://example.test/b").api_key, None);
    assert_eq!(update("https://other.test/a").api_key, None);
}

/// LLM client for the stored settings, falling back to the server
/// environment key when no key was saved.
pub fn llm_client(app: &App, s: &LlmSettings) -> LlmClient {
    let key = s.api_key.clone().or_else(|| server_llm_key(app, &s.base_url).map(str::to_owned));
    LlmClient::new(s.base_url.clone(), key, s.model.clone())
}

async fn stop_subagent(State(app): State<AppState>, _: Authed, Path(id): Path<Uuid>) -> ApiResult<bool> {
    Ok(Json(app.store.subagents.cancel(id)))
}

async fn setup(State(app): State<AppState>, Json(req): Json<SetupRequest>) -> ApiResult<AuthResponse> {
    if app.store.is_configured().await {
        return Err(ApiError::new(StatusCode::CONFLICT, "this server is already set up"));
    }
    check_setup_code(&app, &req.setup_code)?;
    app.auth.check_setup(req.setup_ticket.as_deref())?;
    let connections = match (req.llm, req.provider) {
        (Some(input), None) if !input.model.trim().is_empty() => crate::store::Connections {
            setup: Some(llm_settings(input, None)),
            providers: vec![],
            default_id: Uuid::nil(),
        },
        (None, Some(input)) if !input.keep_credentials => {
            let (mut p, secret) = providers::prepare(Uuid::new_v4(), input)?;
            if let Some(secret) = secret {
                p.credential = Some(app.vault.create(&secret).await?.id);
            }
            crate::store::Connections { setup: None, default_id: p.id, providers: vec![p] }
        }
        _ => return Err(ApiError::new(StatusCode::BAD_REQUEST, "choose one connection and a model")),
    };
    if let Err(e) = app.store.setup(app.auth.password().then_some(req.password.as_str()), &connections).await
    {
        providers::discard(&app, connections.selected().and_then(|p| p.credential)).await;
        return Err(ApiError::new(StatusCode::BAD_REQUEST, e));
    }
    let (session, token) = app
        .store
        .create_session(
            &req.device_name,
            if app.auth.password() { None } else { app.auth.identity().map(str::to_owned) },
        )
        .await?;
    info!(device = %session.name, "first-run setup completed");
    if req.create_sandbox {
        let hub = app.hub.clone();
        tokio::spawn(async move {
            let req = CreateEnvRequest {
                name: "sandbox-1".into(),
                provider: ProviderKind::Docker,
                runtime: None,
                image: None,
            };
            if let Err(e) = hub.create(&req).await {
                warn!("could not create the default sandbox: {e:#}");
            }
        });
    }
    let view = session_view(&session, session.id);
    Ok(Json(AuthResponse { token, session: view }))
}

async fn llm_models(
    State(app): State<AppState>,
    authed: Option<Authed>,
    Json(req): Json<LlmModelsRequest>,
) -> ApiResult<Vec<String>> {
    if authed.is_none() {
        if app.store.is_configured().await {
            return Err(ApiError::new(StatusCode::UNAUTHORIZED, "sign in required"));
        }
        check_setup_code(&app, req.setup_code.as_deref().unwrap_or_default())?;
        app.auth.check_setup(req.setup_ticket.as_deref())?;
    }
    if let Some(mut input) = req.provider {
        input.model = "discovery".into();
        let (p, secret) = providers::prepare(Uuid::new_v4(), input)?;
        let client = LlmClient::provider(&p, &app.vault, Uuid::new_v4()).preview(secret)?;
        return list_models(&app, client).await.map_err(|e| {
            ApiError::new(e.0, "Could not list models. Check the URL and credentials or enter a model ID.")
        });
    }
    let stored = if authed.is_some() { app.store.llm().await?.setup } else { None };
    let key = req
        .api_key
        .filter(|k| !k.trim().is_empty())
        .or_else(|| stored.filter(|s| same_endpoint(&req.base_url, &s.base_url)).and_then(|s| s.api_key))
        .or_else(|| server_llm_key(&app, &req.base_url).map(str::to_owned));
    let client = LlmClient::new(req.base_url, key, String::new());
    list_models(&app, client).await
}

async fn list_models(app: &App, client: LlmClient) -> ApiResult<Vec<String>> {
    let models = tokio::time::timeout(Duration::from_secs(20), client.models())
        .await
        .map_err(|_| ApiError::new(StatusCode::GATEWAY_TIMEOUT, "the LLM server did not answer"))?
        .map_err(|e| ApiError::new(StatusCode::BAD_GATEWAY, format!("could not list models: {e:#}")))?;
    let mut detected = app.detected_windows.lock().unwrap();
    for (id, n) in &models {
        if let Some(n) = n {
            detected.insert(client.window_key(id), *n);
        }
    }
    Ok(Json(models.into_iter().map(|(id, _)| id).collect()))
}

async fn login(State(app): State<AppState>, Json(req): Json<LoginRequest>) -> ApiResult<AuthResponse> {
    app.auth.require_password()?;
    if !app.store.is_configured().await {
        return Err(ApiError::new(StatusCode::CONFLICT, "this server is not set up yet"));
    }
    if !app.store.verify_password(&req.password).await {
        tokio::time::sleep(Duration::from_millis(500)).await;
        return Err(ApiError::new(StatusCode::UNAUTHORIZED, "wrong password"));
    }
    let (session, token) = app.store.create_session(&req.device_name, None).await?;
    info!(device = %session.name, "signed in");
    let view = session_view(&session, session.id);
    Ok(Json(AuthResponse { token, session: view }))
}

async fn logout(State(app): State<AppState>, Authed(s): Authed) -> Result<StatusCode, ApiError> {
    app.store.delete_session(s.id).await?;
    app.devices.drop_session(s.id);
    Ok(StatusCode::NO_CONTENT)
}

async fn change_password(
    State(app): State<AppState>,
    _: Authed,
    Json(req): Json<ChangePasswordRequest>,
) -> Result<StatusCode, ApiError> {
    app.auth.require_password()?;
    if !app.store.verify_password(&req.current_password).await {
        return Err(ApiError::new(StatusCode::FORBIDDEN, "current password is wrong"));
    }
    app.store
        .change_password(&req.new_password)
        .await
        .map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e))?;
    Ok(StatusCode::NO_CONTENT)
}

async fn list_sessions(State(app): State<AppState>, Authed(s): Authed) -> ApiResult<Vec<SessionView>> {
    Ok(Json(app.store.sessions().await.iter().map(|x| session_view(x, s.id)).collect()))
}

async fn delete_session(
    State(app): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if app.store.delete_session(id).await? {
        app.devices.drop_session(id);
        Ok(StatusCode::NO_CONTENT)
    } else {
        Err(ApiError::new(StatusCode::NOT_FOUND, "session not found"))
    }
}

// ---------------------------------------------------------------------------
// Settings

fn llm_view(app: &App, s: &LlmSettings) -> LlmSettingsView {
    let key_source = if s.api_key.is_some() {
        "custom"
    } else if server_llm_key(app, &s.base_url).is_some() {
        "server"
    } else {
        "none"
    };
    LlmSettingsView {
        context_window: window(s),
        base_url: s.base_url.clone(),
        model: s.model.clone(),
        key_source: key_source.into(),
    }
}

async fn get_llm(State(app): State<AppState>, _: Authed) -> ApiResult<LlmSettingsView> {
    // The old settings API always edits the original setup connection.
    let c = app.store.llm().await?;
    let s = c.setup.as_ref().ok_or_else(|| ApiError::new(StatusCode::CONFLICT, "use provider settings"))?;
    Ok(Json(llm_view(&app, s)))
}

async fn put_llm(
    State(app): State<AppState>,
    _: Authed,
    Json(input): Json<LlmSettingsInput>,
) -> ApiResult<LlmSettingsView> {
    let _guard = app.store.llm_lock.lock().await;
    let mut c = app.store.llm().await?;
    let initial =
        c.setup.as_mut().ok_or_else(|| ApiError::new(StatusCode::CONFLICT, "use provider settings"))?;
    *initial = llm_settings(input, Some(initial));
    let view = llm_view(&app, initial);
    app.store.set_llm(&c).await?;
    Ok(Json(view))
}

// ---------------------------------------------------------------------------
// Environments (proxied to env-hub)

async fn list_runtimes(State(app): State<AppState>, _: Authed) -> Result<Response, ApiError> {
    Ok(Json(app.hub.runtimes().await?).into_response())
}

async fn list_envs(State(app): State<AppState>, _: Authed) -> Result<Response, ApiError> {
    Ok(Json(app.hub.list().await?).into_response())
}

async fn create_env(
    State(app): State<AppState>,
    _: Authed,
    Json(req): Json<CreateEnvRequest>,
) -> Result<Response, ApiError> {
    Ok(Json(app.hub.create(&req).await?).into_response())
}

async fn delete_env(
    State(app): State<AppState>,
    _: Authed,
    Path(name): Path<String>,
) -> Result<StatusCode, ApiError> {
    app.hub.delete(&name).await?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(serde::Deserialize)]
struct DirQuery {
    path: String,
}

/// Folders of a directory in an environment, for choosing a project folder.
/// The environment's own roots and mode still apply (envd checks them).
async fn list_env_dir(
    State(app): State<AppState>,
    _: Authed,
    Path(name): Path<String>,
    axum::extract::Query(q): axum::extract::Query<DirQuery>,
) -> Result<Json<Vec<agent_proto::envd::DirEntry>>, ApiError> {
    use agent_proto::envd::{Op, OpResult, OpValue};
    match app.hub.op(&name, &Op::ListDir { path: q.path }).await? {
        OpResult::Ok { value: OpValue::Dir { mut entries } } => {
            entries.retain(|e| e.is_dir);
            entries.sort_by_key(|e| e.name.to_lowercase());
            Ok(Json(entries))
        }
        OpResult::Ok { .. } => Err(ApiError::new(StatusCode::BAD_GATEWAY, "unexpected answer")),
        OpResult::Err { message } => Err(ApiError::new(StatusCode::BAD_REQUEST, message)),
    }
}

async fn repair_env(
    State(app): State<AppState>,
    _: Authed,
    Path(name): Path<String>,
    Json(req): Json<RepairRequest>,
) -> Result<Response, ApiError> {
    Ok(Json(app.hub.repair(&name, &req).await?).into_response())
}

// ---------------------------------------------------------------------------
// Chat WebSocket

/// Browsers cannot set headers on WebSocket requests, so the token may also
/// come from the `token` query parameter (see [`bearer`]).
async fn ws_handler(State(app): State<AppState>, _: Authed, ws: WebSocketUpgrade) -> Response {
    ws.on_upgrade(move |socket| chat_session(app, socket))
}

/// One WebSocket follows one conversation at a time. Turns run in their own
/// task (see [`chat`]), so closing the socket does not cancel a reply.
async fn chat_session(app: AppState, socket: WebSocket) {
    let (mut sink, mut stream) = socket.split();
    let (out_tx, mut out_rx) = mpsc::channel::<CoreToClient>(256);
    let writer = tokio::spawn(async move {
        while let Some(msg) = out_rx.recv().await {
            let Ok(text) = serde_json::to_string(&msg) else { continue };
            if sink.send(Message::Text(text.into())).await.is_err() {
                break;
            }
        }
    });

    let mut current: Option<Arc<Conversation>> = None;
    // The project a new conversation (opened with id None) will belong to.
    let mut new_project: Option<Uuid> = None;
    let mut forward: Option<tokio::task::JoinHandle<()>> = None;
    while let Some(Ok(msg)) = stream.next().await {
        let Message::Text(text) = msg else { continue };
        let send_error = |message: String| {
            let out = out_tx.clone();
            async move {
                let _ = out.send(CoreToClient::Error { message }).await;
            }
        };
        match serde_json::from_str::<ClientToCore>(&text) {
            Ok(ClientToCore::Open { id, project }) => {
                if let Some(f) = forward.take() {
                    f.abort();
                }
                current = None;
                new_project = None;
                let Some(id) = id else {
                    if let Some(pid) = project {
                        match app.projects.get(pid).await {
                            Ok(Some(_)) => new_project = Some(pid),
                            _ => {
                                send_error("This project no longer exists.".into()).await;
                            }
                        }
                    }
                    let _ = out_tx
                        .send(CoreToClient::Opened {
                            id: None,
                            items: vec![],
                            running: false,
                            activity: None,
                        })
                        .await;
                    continue;
                };
                let Some(conv) = app.conversations.get(id).await else {
                    send_error("This conversation no longer exists.".into()).await;
                    let _ = out_tx
                        .send(CoreToClient::Opened {
                            id: None,
                            items: vec![],
                            running: false,
                            activity: None,
                        })
                        .await;
                    continue;
                };
                let opened = conv.open();
                let _ = out_tx
                    .send(CoreToClient::Opened {
                        id: Some(id),
                        items: opened.items,
                        running: opened.running,
                        activity: opened.activity,
                    })
                    .await;
                forward = Some(follow(opened.events, out_tx.clone()));
                current = Some(conv);
            }
            Ok(input @ (ClientToCore::UserMessage { .. } | ClientToCore::ExecuteCommand { .. })) => {
                use agent_proto::client::ChatCommand;
                let (text, command, selection) = match input {
                    ClientToCore::UserMessage { text, selection } => (text, None, selection),
                    ClientToCore::ExecuteCommand { command, selection } => {
                        let notice = match command {
                            ChatCommand::Help => Some(
                                "/compact [focus] — summarize older messages\n/context — show token budget\n/help — list commands\n// — send a literal slash",
                            ),
                            _ if current.is_none() => Some("No conversation to inspect or compact yet."),
                            _ => None,
                        };
                        if let Some(text) = notice {
                            let _ = out_tx.send(CoreToClient::CommandResult { text: text.into() }).await;
                            continue;
                        }
                        (String::new(), Some(command), selection)
                    }
                    _ => unreachable!(),
                };
                let Ok(settings) = app.store.llm().await else {
                    send_error("the server is not set up".into()).await;
                    continue;
                };
                let selection = selection
                    .unwrap_or_else(|| current.as_ref().map_or(ModelSelection::Default, |c| c.selection()));
                let (provider, requested, override_window) = match selection {
                    ModelSelection::Default => (settings.default_id, None, None),
                    ModelSelection::Pinned { provider, model, context_window } => {
                        let model = model.trim();
                        if model.is_empty() || model.len() > 512 || model.chars().any(char::is_control) {
                            send_error("Choose a valid model ID.".into()).await;
                            continue;
                        }
                        (provider, Some(model.to_owned()), context_window)
                    }
                };
                let connection = settings.providers.iter().find(|p| p.id == provider);
                let initial = settings.setup.as_ref().filter(|_| provider.is_nil());
                if initial.is_none() && connection.is_none() {
                    send_error("This provider was removed. Choose another model and resend.".into()).await;
                    continue;
                }
                let conv = match current.clone() {
                    Some(c) => c,
                    None => match app.conversations.create(&text, new_project).await {
                        Ok(c) => {
                            let _ = out_tx.send(CoreToClient::Created { conversation: c.summary() }).await;
                            forward = Some(follow(c.open().events, out_tx.clone()));
                            current = Some(c.clone());
                            c
                        }
                        Err(e) => {
                            send_error(format!("{e:#}")).await;
                            continue;
                        }
                    },
                };
                let mut llm = match connection {
                    Some(p) => LlmClient::provider(p, &app.vault, conv.id),
                    None => llm_client(&app, initial.expect("validated connection")),
                };
                let pinned = requested.is_some();
                if let Some(model) = requested {
                    llm.model = model;
                }
                let explicit = override_window.or_else(|| {
                    initial.and_then(|s| s.windows.get(&window_key(&s.base_url, &llm.model)).copied())
                });
                if explicit.is_some_and(|n| !(1024..=100_000_000).contains(&n)) {
                    send_error("Invalid context window".into()).await;
                    continue;
                }
                let selected_window = explicit.or_else(|| {
                    app.detected_windows.lock().unwrap().get(&llm.window_key(&llm.model)).copied()
                });
                llm = llm.with_window(selected_window);
                let route =
                    TurnModel { provider, model: llm.model.clone(), pinned, context_window: override_window };
                let deps = chat::TurnDeps {
                    server: app.clone(),
                    hub: app.hub.clone(),
                    llm,
                    runtime: app.runtime.clone(),
                    store: app.store.clone(),
                    policy: match app.store.policy().await {
                        Ok(p) => p,
                        Err(_) => {
                            send_error("Could not load permissions.".into()).await;
                            continue;
                        }
                    },
                    skills: app.skills.clone(),
                    skill_access: app.store.skill_access().await,
                    mcp: app.mcp.clone(),
                    mcp_access: app.store.mcp_access().await,
                    browsers: app.browsers.clone(),
                    vault: app.vault.clone(),
                    devices: app.devices.clone(),
                    project: match conv.summary().project {
                        Some(pid) => match app.projects.get(pid).await {
                            Ok(Some(p)) => Some(p),
                            _ => {
                                send_error("This conversation's project was deleted.".into()).await;
                                continue;
                            }
                        },
                        None => None,
                    },
                };
                if let Err(e) = chat::start_turn(conv, deps, text, command, route).await {
                    send_error(format!("{e:#}")).await;
                }
            }
            Ok(ClientToCore::Stop) => {
                if let Some(c) = &current {
                    c.stop();
                }
            }
            Ok(ClientToCore::Respond { request, response }) => {
                let Some(c) = &current else {
                    send_error("No conversation is open.".into()).await;
                    continue;
                };
                // The answer (including credential values) is handled by the
                // conversation and never echoed back.
                if let Err(e) = c.respond(&app.vault, request, response).await {
                    send_error(format!("{e:#}")).await;
                }
            }
            Err(e) => send_error(format!("bad message: {e}")).await,
        }
    }
    if let Some(f) = forward.take() {
        f.abort();
    }
    drop(out_tx);
    let _ = writer.await;
}

// ---------------------------------------------------------------------------
// Projects

async fn list_projects(State(app): State<AppState>, _: Authed) -> Result<Json<Vec<Project>>, ApiError> {
    Ok(Json(app.projects.list().await?))
}

async fn get_project(
    State(app): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<Json<Project>, ApiError> {
    app.projects
        .get(id)
        .await?
        .map(Json)
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "no such project"))
}

async fn create_project(
    State(app): State<AppState>,
    _: Authed,
    Json(req): Json<PutProject>,
) -> Result<Json<Project>, ApiError> {
    app.projects
        .create(&app.hub, &req)
        .await
        .map(Json)
        .map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, format!("{e:#}")))
}

async fn rename_project(
    State(app): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(req): Json<PutProject>,
) -> Result<Json<Project>, ApiError> {
    match app.projects.rename(id, &req.name).await {
        Ok(Some(p)) => Ok(Json(p)),
        Ok(None) => Err(ApiError::new(StatusCode::NOT_FOUND, "no such project")),
        Err(e) => Err(ApiError::new(StatusCode::BAD_REQUEST, format!("{e:#}"))),
    }
}

/// Deletes the project and its conversations. Files in the folder are not
/// touched.
async fn delete_project(
    State(app): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if !app.projects.delete(id).await? {
        return Err(ApiError::new(StatusCode::NOT_FOUND, "no such project"));
    }
    for c in app.conversations.list().await.into_iter().filter(|c| c.project == Some(id)) {
        app.conversations.delete(c.id).await?;
        app.browsers.close(c.id).await;
    }
    Ok(StatusCode::NO_CONTENT)
}

// ---------------------------------------------------------------------------
// Device capabilities

async fn list_devices(
    State(app): State<AppState>,
    _: Authed,
) -> Json<Vec<agent_proto::device::OnlineDevice>> {
    Json(app.devices.online())
}

async fn device_ws(State(app): State<AppState>, Authed(session): Authed, ws: WebSocketUpgrade) -> Response {
    ws.on_upgrade(move |socket| device_session(app, session, socket))
}

/// One app connection offering device capabilities. The first message must
/// be `hello`; the connection is dropped when the session is revoked.
async fn device_session(app: AppState, session: Session, socket: WebSocket) {
    use agent_proto::device::{CoreToDevice, DeviceToCore};
    let (mut sink, mut stream) = socket.split();
    let hello = tokio::time::timeout(std::time::Duration::from_secs(10), stream.next()).await;
    let Ok(Some(Ok(Message::Text(text)))) = hello else { return };
    let Ok(DeviceToCore::Hello { platform, tools, .. }) = serde_json::from_str::<DeviceToCore>(&text) else {
        return;
    };
    let (tx, mut rx) = mpsc::channel::<CoreToDevice>(32);
    let id = app.devices.connect(session.id, &session.name, &platform, tools, tx);
    info!(device = %session.name, %platform, "device online");
    // The writer ends when the registry drops this connection (session
    // revoked, signed out); that ends the socket too.
    let mut writer = tokio::spawn(async move {
        while let Some(msg) = rx.recv().await {
            let Ok(text) = serde_json::to_string(&msg) else { continue };
            if sink.send(Message::Text(text.into())).await.is_err() {
                break;
            }
        }
        let _ = sink.close().await;
    });
    loop {
        let msg = tokio::select! {
            m = stream.next() => m,
            _ = &mut writer => break,
        };
        let Some(Ok(msg)) = msg else { break };
        let Message::Text(text) = msg else { continue };
        match serde_json::from_str::<DeviceToCore>(&text) {
            Ok(DeviceToCore::Tools { tools }) => app.devices.set_tools(id, tools),
            Ok(DeviceToCore::Result { id: call, ok, output }) => app.devices.result(id, call, ok, output),
            Ok(DeviceToCore::Hello { .. }) => {}
            Err(e) => warn!("bad device message: {e}"),
        }
    }
    app.devices.disconnect(id);
    writer.abort();
    info!(device = %session.name, "device offline");
}

// ---------------------------------------------------------------------------
// envd relay

async fn envd_relay(
    State(app): State<AppState>,
    headers: axum::http::HeaderMap,
    axum::extract::RawQuery(query): axum::extract::RawQuery,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    use tokio_tungstenite::tungstenite::{self as tg, client::IntoClientRequest};
    let auth = headers
        .get("authorization")
        .cloned()
        .ok_or_else(|| ApiError::new(StatusCode::UNAUTHORIZED, "environment token required"))?;
    let base = app.args.hub_url.replacen("http", "ws", 1);
    let url = format!(
        "{}{}?{}",
        base.trim_end_matches('/'),
        agent_proto::envd::ENVD_PATH,
        query.unwrap_or_default()
    );
    let mut req = url.into_client_request().map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e))?;
    req.headers_mut().insert("authorization", auth);
    // Connect first, so a wrong token is a 401 here too.
    let (hub, _) = tokio_tungstenite::connect_async(req).await.map_err(|e| match e {
        tg::Error::Http(r) if r.status().is_client_error() => ApiError::new(
            StatusCode::from_u16(r.status().as_u16()).unwrap_or(StatusCode::UNAUTHORIZED),
            "invalid environment or token",
        ),
        e => ApiError::new(StatusCode::BAD_GATEWAY, format!("env-hub: {e}")),
    })?;
    Ok(ws.on_upgrade(move |socket| async move {
        let (mut c_sink, mut c_stream) = socket.split();
        let (mut h_sink, mut h_stream) = hub.split();
        let up = async {
            while let Some(Ok(m)) = c_stream.next().await {
                let m = match m {
                    Message::Text(t) => tg::Message::text(t.as_str()),
                    Message::Binary(b) => tg::Message::binary(b),
                    Message::Ping(p) => tg::Message::Ping(p),
                    Message::Pong(p) => tg::Message::Pong(p),
                    Message::Close(_) => break,
                };
                if h_sink.send(m).await.is_err() {
                    break;
                }
            }
        };
        let down = async {
            while let Some(Ok(m)) = h_stream.next().await {
                let m = match m {
                    tg::Message::Text(t) => Message::Text(t.as_str().into()),
                    tg::Message::Binary(b) => Message::Binary(b),
                    tg::Message::Ping(p) => Message::Ping(p),
                    tg::Message::Pong(p) => Message::Pong(p),
                    tg::Message::Close(_) => break,
                    tg::Message::Frame(_) => continue,
                };
                if c_sink.send(m).await.is_err() {
                    break;
                }
            }
        };
        tokio::select! { _ = up => {}, _ = down => {} }
    }))
}

/// Forwards a conversation's live events to one socket.
fn follow(
    mut events: tokio::sync::broadcast::Receiver<CoreToClient>,
    out: mpsc::Sender<CoreToClient>,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        loop {
            match events.recv().await {
                Ok(ev) => {
                    if out.send(ev).await.is_err() {
                        break;
                    }
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(n)) => {
                    warn!("chat listener lagged by {n} events");
                    let _ = out
                        .send(CoreToClient::Error {
                            message:
                                "Some live updates were skipped. Reopen the conversation to see everything."
                                    .into(),
                        })
                        .await;
                }
                Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
            }
        }
    })
}

// ---------------------------------------------------------------------------
// Skills

#[derive(serde::Serialize, serde::Deserialize)]
struct SkillAccessBody {
    access: SkillAccess,
}

async fn get_skill_access(State(app): State<AppState>, _: Authed) -> ApiResult<SkillAccessBody> {
    Ok(Json(SkillAccessBody { access: app.store.skill_access().await }))
}

async fn put_skill_access(
    State(app): State<AppState>,
    _: Authed,
    Json(b): Json<SkillAccessBody>,
) -> ApiResult<SkillAccessBody> {
    app.store.set_skill_access(b.access).await?;
    Ok(Json(b))
}

fn bad_request(e: anyhow::Error) -> ApiError {
    ApiError::new(StatusCode::BAD_REQUEST, format!("{e:#}"))
}

async fn list_apps(State(app): State<AppState>, _: Authed) -> ApiResult<Vec<String>> {
    Ok(Json(app.runtime.list("apps").await?))
}
async fn app_info(
    State(app): State<AppState>,
    _: Authed,
    Path(name): Path<String>,
) -> ApiResult<serde_json::Value> {
    Ok(Json(app.runtime.app_info(&name).await.map_err(bad_request)?))
}
async fn reset_app(
    State(app): State<AppState>,
    _: Authed,
    Path(name): Path<String>,
) -> Result<StatusCode, ApiError> {
    app.runtime.remove_app(&name, true).await.map_err(bad_request)?;
    Ok(StatusCode::NO_CONTENT)
}
async fn uninstall_app(
    State(app): State<AppState>,
    _: Authed,
    Path(name): Path<String>,
) -> Result<StatusCode, ApiError> {
    app.runtime.remove_app(&name, false).await.map_err(bad_request)?;
    Ok(StatusCode::NO_CONTENT)
}
async fn shared_files(State(app): State<AppState>, _: Authed) -> ApiResult<Vec<String>> {
    Ok(Json(app.runtime.list("files").await?))
}
async fn shared_file(
    State(app): State<AppState>,
    _: Authed,
    Path(name): Path<String>,
) -> Result<Response, ApiError> {
    let bytes = app.runtime.stream(&name).await.map_err(bad_request)?;
    Ok((
        [
            ("content-type", "application/octet-stream"),
            ("content-disposition", "attachment"),
            ("cache-control", "no-store"),
        ],
        bytes,
    )
        .into_response())
}
async fn upload_file(
    State(app): State<AppState>,
    _: Authed,
    Path(name): Path<String>,
    body: axum::body::Body,
) -> Result<StatusCode, ApiError> {
    app.runtime.upload(&name, body).await.map_err(bad_request)?;
    Ok(StatusCode::NO_CONTENT)
}
async fn remove_file(
    State(app): State<AppState>,
    _: Authed,
    Path(name): Path<String>,
) -> Result<StatusCode, ApiError> {
    app.runtime.remove(&name).await.map_err(bad_request)?;
    Ok(StatusCode::NO_CONTENT)
}

async fn list_skills(State(app): State<AppState>, _: Authed) -> ApiResult<Vec<SkillSummary>> {
    Ok(Json(app.skills.list().await?))
}

async fn get_skill(State(app): State<AppState>, _: Authed, Path(id): Path<Uuid>) -> ApiResult<Skill> {
    app.skills.get(id).await?.map(Json).ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "no such skill"))
}

async fn create_skill(State(app): State<AppState>, _: Authed, Json(req): Json<PutSkill>) -> ApiResult<Skill> {
    Ok(Json(app.skills.put(None, req, SkillSource::User).await.map_err(bad_request)?))
}

async fn update_skill(
    State(app): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(req): Json<PutSkill>,
) -> ApiResult<Skill> {
    Ok(Json(app.skills.put(Some(id), req, SkillSource::User).await.map_err(bad_request)?))
}

#[derive(serde::Deserialize)]
struct EnabledBody {
    enabled: bool,
}

async fn set_skill_enabled(
    State(app): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(b): Json<EnabledBody>,
) -> Result<StatusCode, ApiError> {
    if app.skills.set_enabled(id, b.enabled).await? {
        Ok(StatusCode::NO_CONTENT)
    } else {
        Err(ApiError::new(StatusCode::NOT_FOUND, "no such skill"))
    }
}

async fn delete_skill(
    State(app): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if app.skills.delete(id).await? {
        Ok(StatusCode::NO_CONTENT)
    } else {
        Err(ApiError::new(StatusCode::NOT_FOUND, "no such skill"))
    }
}

/// Body: the zip file itself. An existing skill with the same name is
/// replaced.
async fn import_skill(State(app): State<AppState>, _: Authed, body: axum::body::Bytes) -> ApiResult<Skill> {
    let req = crate::skills::import_zip(&body).map_err(bad_request)?;
    let existing = app.skills.by_name(&req.name).await?.map(|s| s.summary.id);
    Ok(Json(app.skills.put(existing, req, SkillSource::User).await.map_err(bad_request)?))
}

async fn export_skill(
    State(app): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<Response, ApiError> {
    let skill =
        app.skills.get(id).await?.ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "no such skill"))?;
    let bytes = crate::skills::export_zip(&skill)?;
    Ok((
        [
            (axum::http::header::CONTENT_TYPE, "application/zip".to_string()),
            (
                axum::http::header::CONTENT_DISPOSITION,
                format!("attachment; filename=\"{}.zip\"", skill.summary.name),
            ),
        ],
        bytes,
    )
        .into_response())
}

// ---------------------------------------------------------------------------
// MCP

#[derive(serde::Serialize, serde::Deserialize)]
struct McpAccessBody {
    access: McpAccess,
}

async fn get_mcp_access(State(app): State<AppState>, _: Authed) -> ApiResult<McpAccessBody> {
    Ok(Json(McpAccessBody { access: app.store.mcp_access().await }))
}

async fn put_mcp_access(
    State(app): State<AppState>,
    _: Authed,
    Json(b): Json<McpAccessBody>,
) -> ApiResult<McpAccessBody> {
    app.store.set_mcp_access(b.access).await?;
    Ok(Json(b))
}

fn not_found_mcp() -> ApiError {
    ApiError::new(StatusCode::NOT_FOUND, "no such server")
}

async fn list_mcp(State(app): State<AppState>, _: Authed) -> ApiResult<Vec<McpServer>> {
    Ok(Json(app.mcp.list().await?))
}

async fn get_mcp(State(app): State<AppState>, _: Authed, Path(id): Path<Uuid>) -> ApiResult<McpServer> {
    app.mcp.get(id).await?.map(Json).ok_or_else(not_found_mcp)
}

async fn create_mcp(
    State(app): State<AppState>,
    _: Authed,
    Json(req): Json<PutMcpServer>,
) -> ApiResult<McpServer> {
    Ok(Json(app.mcp.create(req, "user").await.map_err(bad_request)?))
}

async fn delete_mcp(
    State(app): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if app.mcp.delete(id).await? { Ok(StatusCode::NO_CONTENT) } else { Err(not_found_mcp()) }
}

async fn set_mcp_enabled(
    State(app): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(b): Json<EnabledBody>,
) -> ApiResult<McpServer> {
    if !app.mcp.set_enabled(id, b.enabled).await? {
        return Err(not_found_mcp());
    }
    app.mcp.get(id).await?.map(Json).ok_or_else(not_found_mcp)
}

#[derive(serde::Deserialize)]
struct TokenBody {
    token: String,
}

/// The token goes to the vault; nothing comes back but the server.
async fn set_mcp_token(
    State(app): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(b): Json<TokenBody>,
) -> ApiResult<McpServer> {
    app.mcp.set_token(id, b.token.trim()).await.map_err(bad_request)?;
    app.mcp.get(id).await?.map(Json).ok_or_else(not_found_mcp)
}

async fn refresh_mcp(State(app): State<AppState>, _: Authed, Path(id): Path<Uuid>) -> ApiResult<McpServer> {
    app.mcp.refresh_tools(id).await;
    app.mcp.get(id).await?.map(Json).ok_or_else(not_found_mcp)
}

/// Starts an OAuth sign-in. The redirect URI is derived from the address the
/// client used to reach this server.
async fn connect_mcp(
    State(app): State<AppState>,
    _: Authed,
    headers: axum::http::HeaderMap,
    Path(id): Path<Uuid>,
) -> ApiResult<McpConnect> {
    if let Some(base) = public_base(&headers) {
        app.mcp.set_public_url(&base);
    }
    let url = app.mcp.start_oauth(id).await.map_err(bad_request)?;
    Ok(Json(McpConnect { authorize_url: url }))
}

/// `scheme://host[:port]` the client used, from forwarding or Host headers.
fn public_base(headers: &axum::http::HeaderMap) -> Option<String> {
    let get = |k: &str| headers.get(k).and_then(|v| v.to_str().ok()).map(str::to_string);
    if let Some(origin) = get("origin").filter(|o| o.starts_with("http")) {
        return Some(origin);
    }
    let host = get("x-forwarded-host").or_else(|| get("host"))?;
    let proto = get("x-forwarded-proto").unwrap_or_else(|| "http".into());
    Some(format!("{proto}://{host}"))
}

/// Where the authorization server sends the browser back. Finishes the
/// sign-in in the vault and shows a page that tells the app it is done.
async fn oauth_callback(
    State(app): State<AppState>,
    axum::extract::Query(q): axum::extract::Query<agent_proto::vault::OAuthFinish>,
) -> Response {
    let (ok, message) = match app.mcp.finish_oauth(q).await {
        Ok(s) => (true, format!("{} is connected.", s.title)),
        Err(e) => (false, format!("{e:#}")),
    };
    let message = html_escape(&message);
    let status = if ok { "connected" } else { "failed" };
    // The page tells the opener (the app in another tab) and closes itself
    // when it can; otherwise the user closes it.
    axum::response::Html(format!(
        "<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'>\
         <title>AGENT</title><body style='font-family:system-ui;padding:2rem;background:#0b0b0b;color:#eee'>\
         <p>{message}</p><p>You can close this window.</p>\
         <script>try{{window.opener&&window.opener.postMessage({{type:'agent-oauth',status:'{status}'}},'*')}}catch(e){{}}\
         setTimeout(function(){{window.close()}},800)</script>"
    ))
    .into_response()
}

fn html_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}

// ---------------------------------------------------------------------------
// Policy

async fn get_policy(State(app): State<AppState>, _: Authed) -> ApiResult<crate::policy::Policy> {
    Ok(Json(app.store.policy().await?))
}

async fn put_policy(
    State(app): State<AppState>,
    _: Authed,
    Json(policy): Json<crate::policy::Policy>,
) -> ApiResult<crate::policy::Policy> {
    Ok(Json(app.store.set_policy(policy).await.map_err(bad_request)?))
}

// ---------------------------------------------------------------------------
// Vault (metadata only; values go in and never come back)

async fn list_secrets(State(app): State<AppState>, _: Authed) -> ApiResult<Vec<SecretInfo>> {
    Ok(Json(app.vault.list().await.map_err(|e| ApiError::new(StatusCode::BAD_GATEWAY, format!("{e:#}")))?))
}

async fn create_secret(
    State(app): State<AppState>,
    _: Authed,
    Json(req): Json<PutSecret>,
) -> ApiResult<SecretInfo> {
    Ok(Json(
        app.vault.create(&req).await.map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, format!("{e:#}")))?,
    ))
}

async fn replace_secret(
    State(app): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(req): Json<PutSecret>,
) -> ApiResult<SecretInfo> {
    Ok(Json(
        app.vault
            .replace(id, &req)
            .await
            .map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, format!("{e:#}")))?,
    ))
}

async fn delete_secret(
    State(app): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    app.vault.delete(id).await.map_err(|e| ApiError::new(StatusCode::NOT_FOUND, format!("{e:#}")))?;
    Ok(StatusCode::NO_CONTENT)
}

// ---------------------------------------------------------------------------
// Conversations

async fn viewer(
    State(app): State<AppState>,
    Authed(device): Authed,
    Path((id, request)): Path<(Uuid, Uuid)>,
    Json(packet): Json<agent_proto::browser::ViewerPacket>,
) -> ApiResult<agent_proto::browser::ViewerReply> {
    let conv = app
        .conversations
        .get(id)
        .await
        .filter(|c| c.browser_pending(request))
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "browser request ended"))?;
    let reply = app
        .browsers
        .viewer(id, device.id, packet)
        .await
        .map_err(|e| ApiError::new(StatusCode::CONFLICT, e))?;
    if reply.returned {
        conv.browser_returned(request)?;
    }
    Ok(Json(reply))
}

async fn list_conversations(State(app): State<AppState>, _: Authed) -> ApiResult<Vec<ConversationSummary>> {
    Ok(Json(app.conversations.list().await))
}

async fn delete_conversation(
    State(app): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if app.conversations.delete(id).await? {
        app.browsers.close(id).await;
        Ok(StatusCode::NO_CONTENT)
    } else {
        Err(ApiError::new(StatusCode::NOT_FOUND, "no such conversation"))
    }
}
