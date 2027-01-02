//! HTTP API, chat WebSocket and the static web client.

use std::{sync::Arc, time::Duration};

use axum::{
    Extension, Json, Router,
    extract::{
        FromRequestParts, Path,
        ws::{Message, WebSocket, WebSocketUpgrade},
    },
    http::{StatusCode, request::Parts},
    response::{IntoResponse, Response},
    routing::{delete, get, post, put},
};
use futures::{SinkExt, StreamExt};
use tokio::sync::{broadcast, mpsc};
use tower_http::{
    cors::CorsLayer,
    services::{ServeDir, ServeFile},
};
use tracing::{info, warn};
use unum_proto::{
    client::{
        ArchiveList, AuthResponse, ChangePasswordRequest, ChatOptions, ChatSettings, ChatSettingsPatch,
        ClientToCore, ConnectionErrorCode, ConversationPage, ConversationPageQuery, ConversationSummary,
        CoreToClient, LlmDefaults, LoginRequest, ModelSelection, Project, PutArchiveRetention, PutProject,
        SendMode, ServerStatus, SessionView, SetupCheck, SetupRequest, TranscriptItem, TurnModel,
    },
    hub::CreateEnvRequest,
    mcp::{McpAccess, McpConnect, McpServer, PutMcpServer},
    skills::{PutSkill, Skill, SkillAccess, SkillSource, SkillSummary},
    vault::{PutSecret, RenameSecret, SecretEdit, SecretInfo, SecretUsage},
};
use uuid::Uuid;

use crate::{
    UserScope,
    chat::{self, Conversation},
    llm::LlmClient,
    store::{Session, Store},
};

pub(crate) mod accounts;
mod browser_watch;
pub(crate) mod connect;
mod connect_stream;
pub(crate) use connect_stream::serve_connect_stream;
pub(crate) mod connections;
mod direct_browser;
mod instructions;
pub(crate) mod oidc;
mod prompts;
mod providers;
type AppState = Arc<UserScope>;

mod note_api;
mod schedules;
mod search;

/// In-process only. The activated session supplies both authenticated extensions.
pub(crate) fn connect_read_routes() -> Router {
    let reads = Router::new()
        .route("/me", axum::routing::get_service(accounts::routes()))
        .route("/status", get(status))
        .route("/envs", get(list_envs))
        .route("/projects", get(list_projects))
        .route("/projects/{id}", get(get_project))
        .route("/projects/{id}/conversation-count", get(project_conversation_count))
        .route("/conversations/{id}/summary", get(conversation_summary))
        .route("/conversations", get(list_conversations))
        .route("/conversations/page", get(conversation_page))
        .route("/files/{id}", get(file_detail))
        .route("/attachments/{id}", get(download_attachment))
        .route("/attachments/{id}/thumbnail", get(attachment_thumbnail));
    Router::new().nest("/api", reads)
}

pub fn router(app: Arc<crate::App>) -> Router {
    let web = ServeDir::new(&app.args.web_dir).fallback(ServeFile::new(app.args.web_dir.join("index.html")));

    let api = Router::new()
        .merge(accounts::routes())
        .merge(connect::routes())
        .route("/status", get(status))
        .route("/setup", post(setup))
        .route("/setup/check", post(check_setup))
        .route("/llm/connections/account/{vendor}/start", post(connections::start))
        .route("/llm/connections/check", post(connections::check))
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
        .route("/sessions/{id}", delete(delete_session).patch(rename_session))
        .route("/conversations/{id}/viewer/{request}", post(viewer))
        .route("/events", get(activity_events))
        .route("/search", get(search::search))
        .route("/conversations/{id}/read", post(mark_read))
        .route("/conversations", get(list_conversations))
        .route("/conversations/page", get(conversation_page))
        .route("/conversations/{id}/items", get(transcript_page))
        .route("/conversations/{id}/files", get(conversation_files))
        .route("/conversations/{id}/summary", get(conversation_summary))
        .route("/conversations/archived", get(list_archived))
        .route("/conversations/archived/count", get(archive_count))
        .route("/conversations/retention", put(set_retention))
        .route("/conversations/{id}/archive", get(archived_items).post(archive_conversation))
        .route("/conversations/{id}/restore", post(restore_conversation))
        .route("/conversations/{id}", delete(delete_conversation))
        .route("/conversations/{id}/branch", post(branch_conversation))
        .route("/conversations/{id}/regenerate", post(regenerate_conversation))
        .route("/settings/chat", get(chat_settings).patch(patch_chat_settings))
        .route("/settings/features", get(note_api::settings).patch(note_api::configure))
        .route("/subagents/{id}/stop", post(stop_subagent))
        .route("/schedules", get(schedules::index).post(schedules::create).put(schedules::configure))
        .route("/schedules/unread", get(schedules::unread))
        .route("/schedules/preview", post(schedules::preview))
        .route("/schedules/{id}", get(schedules::history).post(schedules::change))
        .route("/notes/search", post(note_api::search))
        .route("/notes", post(note_api::write))
        .route("/notes/{id}", get(note_api::read).delete(note_api::delete))
        .route("/projects", get(list_projects).post(create_project))
        .route("/projects/{id}/conversation-count", get(project_conversation_count))
        .route("/projects/{id}", get(get_project).put(rename_project).delete(delete_project))
        .route("/browser/profiles/{profile}", delete(remove_browser_profile).put(update_browser_profile))
        .route("/browser/profiles/{profile}/reset", post(reset_browser_profile))
        .route("/browser/profiles/{profile}/logins/{id}", delete(unlink_browser_login))
        .route("/browser/profiles", get(browser_profiles).post(add_browser_profile))
        .route("/conversations/{id}/browser", get(browser_tabs))
        .route("/conversations/{id}/browser/{tab}", get(browser_preview).post(take_browser))
        .route("/browser/reset", post(reset_browser))
        .route("/vault/secrets", get(list_secrets).post(create_secret))
        .route("/vault/secrets/{id}", delete(delete_secret).put(replace_secret).patch(rename_secret))
        .route("/vault/secrets/{id}/usage", get(secret_usage))
        .merge(instructions::routes())
        .route("/settings/providers", get(providers::list).post(providers::create))
        .route("/settings/providers/default", put(providers::select))
        .route("/settings/providers/{id}", delete(providers::remove).patch(providers::update))
        .route("/settings/providers/{id}/models", get(providers::models))
        .route("/settings/providers/{id}/options", get(providers::options))
        .route("/settings/policy", get(get_policy).put(put_policy))
        .route("/settings/policy/tools", get(policy_tools))
        .route("/settings/skills", get(get_skill_access).put(put_skill_access))
        .route("/settings/mcp", get(get_mcp_access).put(put_mcp_access))
        .route("/mcp", get(list_mcp).post(create_mcp))
        .route("/mcp/{id}", get(get_mcp).delete(delete_mcp))
        .route("/mcp/{id}/enabled", axum::routing::put(set_mcp_enabled))
        .route("/mcp/{id}/token", axum::routing::put(set_mcp_token))
        .route("/mcp/{id}/refresh", post(refresh_mcp))
        .route("/mcp/{id}/connect", post(connect_mcp))
        .route("/capsules/-/library", get(capsule_library))
        .route("/capsules/-/import", post(import_capsule))
        .route("/capsules/{name}/manage", post(manage_capsule))
        .route("/capsules/{name}/history", get(capsule_history))
        .route("/capsules/{name}/source", get(capsule_revision))
        .route("/capsules/{name}/access", get(capsule_access).put(set_capsule_access))
        .route("/capsules/{name}/permissions", put(capsule_permission))
        .route("/capsules/{name}/browser", get(capsule_browser).post(capsule_browser_http))
        .route("/capsules/{name}/browser/stream", post(capsule_browser_stream))
        .route("/capsules/{name}/http", post(capsule_http))
        .route("/capsules/{name}/refresh", post(start_refresh).get(refresh_status).delete(cancel_refresh))
        .route("/capsules/{name}/run", post(run_capsule))
        .route("/capsules", get(list_capsules))
        .route("/capsules/{name}", get(capsule_info).delete(uninstall_capsule))
        .route(
            "/capsules/{name}/sources",
            axum::routing::put(put_capsule_sources)
                .layer(axum::extract::DefaultBodyLimit::max(7 * 1024 * 1024)),
        )
        .route(
            "/attachments",
            post(upload_attachment)
                .layer(axum::extract::DefaultBodyLimit::max(unum_proto::client::MAX_FILE_BYTES)),
        )
        .route("/attachments/{id}", get(download_attachment).delete(discard_attachment))
        .route("/attachments/{id}/thumbnail", get(attachment_thumbnail))
        .route("/files", get(file_timeline))
        .route("/files/retention", axum::routing::put(file_retention))
        .route("/files/{id}", get(file_detail).put(keep_file).delete(remove_file))
        .route("/skills", get(list_skills).post(create_skill))
        .route("/skills/import", post(import_skill))
        .route("/skills/{id}", get(get_skill).put(update_skill).delete(delete_skill))
        .route("/skills/{id}/enabled", axum::routing::put(set_skill_enabled))
        .route("/skills/{id}/export", get(export_skill))
        .route("/devices", get(list_devices))
        .route("/devices/{id}/update", post(request_device_update))
        .route("/envs", get(list_envs).post(create_env))
        .route("/envs/{name}", delete(delete_env).put(set_env_details))
        .route("/envs/{name}/enabled", axum::routing::put(set_env_enabled))
        .route("/envs/{name}/home", get(env_home))
        .route("/envs/{name}/mcp", get(env_mcp).patch(update_env_mcp))
        .route("/envs/{name}/dir", get(list_env_dir))
        .route("/envs/{name}/search-dirs", get(search_env_dirs))
        // An unknown API path is an error, not the web client.
        .fallback(|| async { ApiError::new(StatusCode::NOT_FOUND, "no such API endpoint") })
        // Notify all open devices only after a successful context-affecting write.
        .layer(axum::middleware::from_fn(
            move |req: axum::extract::Request, next: axum::middleware::Next| {
                let scope = req.extensions().get::<AppState>().cloned();
                async move {
                    let changed = !req.method().is_safe()
                        && matches!(
                            req.uri().path().split('/').nth(1),
                            Some(
                                "agents"
                                    | "settings"
                                    | "skills"
                                    | "mcp"
                                    | "envs"
                                    | "capsules"
                                    | "files"
                                    | "projects"
                                    | "prompts"
                            )
                        );
                    let response = next.run(req).await;
                    if changed
                        && response.status().is_success()
                        && let Some(app) = scope
                    {
                        app.context_updates().send_replace(());
                    }
                    response
                }
            },
        ));
    Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .route("/oauth/callback", get(oauth_callback))
        .route("/ws", get(ws_handler))
        .route("/ws/subagents/{conversation}/{id}", get(subagent_ws))
        .route("/ws/browser/{conversation}/{request}", get(browser_ws))
        .route("/ws/direct-browser/{profile}", get(direct_browser::open))
        .route("/ws/browser-watch/{conversation}/{tab}", get(browser_watch::open))
        .route(unum_proto::device::DEVICE_PATH, get(device_ws))
        .merge(crate::connect::transport::routes(app.clone()))
        .merge(app.hub.routes())
        .nest("/api", api)
        .fallback_service(web)
        // Native and web clients may be served from another origin. Auth is
        // bearer-token based, so permissive CORS does not expose cookies.
        .layer(axum::middleware::from_fn_with_state(app, authorize))
        .layer(axum::middleware::from_fn(
            |req: axum::extract::Request, next: axum::middleware::Next| async move {
                let private = req.uri().path() == "/api/connect/notifications";
                let mut response = next.run(req).await;
                if private {
                    response.headers_mut().insert(
                        axum::http::header::CACHE_CONTROL,
                        axum::http::HeaderValue::from_static("no-store"),
                    );
                }
                response
            },
        ))
        .layer(CorsLayer::very_permissive())
}

// ---------------------------------------------------------------------------
// Errors and auth

pub struct ApiError(StatusCode, String, Option<ConnectionErrorCode>);

impl ApiError {
    fn new(status: StatusCode, msg: impl ToString) -> Self {
        Self(status, msg.to_string(), None)
    }

    fn code(mut self, code: ConnectionErrorCode) -> Self {
        self.2 = Some(code);
        self
    }
}

impl From<::vault::ApiError> for ApiError {
    fn from(e: ::vault::ApiError) -> Self {
        Self(e.0, e.to_string(), None)
    }
}

impl From<anyhow::Error> for ApiError {
    fn from(e: anyhow::Error) -> Self {
        Self(StatusCode::BAD_GATEWAY, format!("{e:#}"), None)
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let mut body = serde_json::json!({ "error": self.1 });
        if let Some(code) = self.2 {
            body["code"] = serde_json::json!(code);
        }
        (self.0, Json(body)).into_response()
    }
}

type ApiResult<T> = Result<Json<T>, ApiError>;

/// An authenticated device session.
pub struct Authed(Session);

impl Authed {
    async fn optional(store: &Store, token: Option<&str>) -> Result<Option<Self>, ApiError> {
        let Some(token) = token else { return Ok(None) };
        store
            .resolve(token)
            .await
            .map(|session| session.map(Self))
            .map_err(|_| ApiError::new(StatusCode::SERVICE_UNAVAILABLE, "session service unavailable"))
    }

    async fn required(store: &Store, token: Option<&str>) -> Result<Self, ApiError> {
        let token = token.ok_or_else(|| ApiError::new(StatusCode::UNAUTHORIZED, "sign in required"))?;
        Self::optional(store, Some(token))
            .await?
            .ok_or_else(|| ApiError::new(StatusCode::UNAUTHORIZED, "session expired; sign in again"))
    }
}

pub(crate) fn authenticated_scope(root: &Arc<crate::App>, session: &Session) -> Result<AppState, ApiError> {
    let scope = root.for_owner(session.owner);
    if !scope.is_active() {
        return Err(ApiError::new(StatusCode::UNAUTHORIZED, "account disabled"));
    }
    Ok(scope)
}

// The only HTTP boundary that creates a user scope. No identity from a
// path, request body or token prefix is trusted. Public endpoints handle
// setup/SSO against the directory and never inherit a caller-selected owner.
async fn authorize(
    axum::extract::State(root): axum::extract::State<Arc<crate::App>>,
    req: axum::extract::Request,
    next: axum::middleware::Next,
) -> Result<Response, ApiError> {
    let path = req.uri().path();
    if !path.starts_with("/api/")
        && path != "/ws"
        && !path.starts_with("/ws/")
        && path != unum_proto::device::DEVICE_PATH
        && path != "/oauth/callback"
    {
        return Ok(next.run(req).await);
    }
    let public = matches!(
        path,
        "/api/status"
            | "/api/setup"
            | "/api/setup/check"
            | "/api/auth/login"
            | "/api/auth/reset"
            | "/oauth/callback"
    ) || path.starts_with("/api/auth/oidc/");
    // First-run setup connects a model before any session exists.
    let connecting = path.starts_with("/api/llm/connections/");
    let (mut parts, body) = req.into_parts();
    let scope = if public || (connecting && bearer(&parts).is_none()) {
        root.for_owner(crate::PRIMARY)
    } else {
        let Authed(session) = Authed::required(&root.store, bearer(&parts).as_deref()).await?;
        let scope = authenticated_scope(&root, &session)?;
        parts.extensions.insert(session);
        scope
    };
    parts.extensions.insert(scope);
    Ok(next.run(axum::extract::Request::from_parts(parts, body)).await)
}
impl<S: Send + Sync> FromRequestParts<S> for Authed {
    type Rejection = ApiError;
    async fn from_request_parts(parts: &mut Parts, _: &S) -> Result<Self, ApiError> {
        parts
            .extensions
            .get::<Session>()
            .cloned()
            .map(Self)
            .ok_or_else(|| ApiError::new(StatusCode::UNAUTHORIZED, "sign in required"))
    }
}
impl<S: Send + Sync> axum::extract::OptionalFromRequestParts<S> for Authed {
    type Rejection = ApiError;
    async fn from_request_parts(parts: &mut Parts, _: &S) -> Result<Option<Self>, ApiError> {
        Ok(parts.extensions.get::<Session>().cloned().map(Self))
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

pub(crate) fn url_param(query: &str, key: &str) -> Option<String> {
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

async fn configured(store: &Store) -> Result<bool, ApiError> {
    store
        .is_configured()
        .await
        .map_err(|_| ApiError::new(StatusCode::SERVICE_UNAVAILABLE, "session service unavailable"))
}

async fn status(Extension(app): Extension<AppState>) -> ApiResult<ServerStatus> {
    let configured = configured(&app.store).await?;
    let offer = if configured { None } else { app.args.connect.setup_offer() };
    Ok(Json(ServerStatus {
        protocol_version: unum_proto::client::APP_PROTOCOL_VERSION,
        setup_connect_origin: offer.map(|(origin, _)| origin.to_owned()),
        setup_mobile_supported: offer.map(|(_, push)| push),
        auth: app.auth.status.clone(),
        name: app.args.server_name.clone(),
        version: env!("CARGO_PKG_VERSION").into(),
        configured,
        llm_defaults: LlmDefaults {
            presets: crate::store::presets(),
            base_url: app.args.llm_base_url.clone(),
            model: app.args.llm_model.clone(),
            has_key: app.args.llm_api_key.as_deref().is_some_and(|k| !k.is_empty()),
        },
    }))
}

fn check_setup_code(app: &UserScope, code: &str) -> Result<(), ApiError> {
    let normalize = |s: &str| s.trim().to_uppercase().replace(['-', ' '], "");
    if normalize(code) != normalize(&app.setup_code) {
        return Err(ApiError::new(
            StatusCode::FORBIDDEN,
            "wrong setup code; find it in the unum-core logs (docker compose logs core)",
        ));
    }
    Ok(())
}

async fn chat_settings(Extension(app): Extension<AppState>, _: Authed) -> ApiResult<ChatSettings> {
    Ok(Json(app.store.db.chat_settings().await?))
}

async fn patch_chat_settings(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(patch): Json<ChatSettingsPatch>,
) -> ApiResult<ChatSettings> {
    if patch.default_send_mode.is_none() && patch.steering_mode.is_none() && patch.follow_up_mode.is_none() {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "Missing queue mode"));
    }
    Ok(Json(app.store.db.patch_chat_settings(patch).await?))
}

async fn stop_subagent(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<bool> {
    Ok(Json(app.store.subagents.cancel(id)))
}

async fn check_setup(Extension(app): Extension<AppState>, Json(req): Json<SetupCheck>) -> ApiResult<bool> {
    if configured(&app.store).await? {
        return Err(ApiError::new(StatusCode::CONFLICT, "this server is already set up"));
    }
    check_setup_code(&app, &req.setup_code)?;
    app.auth.check_setup(req.setup_ticket.as_deref())?;
    Ok(Json(true))
}

async fn setup(
    Extension(app): Extension<AppState>,
    Json(req): Json<SetupRequest>,
) -> ApiResult<AuthResponse> {
    connections::detached(async move { complete_setup(&app, req).await }).await
}

async fn complete_setup(app: &UserScope, req: SetupRequest) -> ApiResult<AuthResponse> {
    let _guard = app.accounts.write.lock().await;
    if configured(&app.store).await? {
        return Err(ApiError::new(StatusCode::CONFLICT, "this server is already set up"));
    }
    check_setup_code(app, &req.setup_code)?;
    let identity = app.auth.check_setup(req.setup_ticket.as_deref())?;
    if let Some(c) = &req.external_services
        && !app.args.connect.accepts_setup(c)
    {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "invalid external service selection"));
    }
    let email = identity.as_ref().map_or(req.email.trim(), |profile| profile.email.as_str());
    if !accounts::valid_email(email) {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "invalid email"));
    }
    let access = connections::setup_access(req.setup_ticket.as_deref());
    let draft =
        req.connection.as_ref().map(|c| app.drafts.take(c.draft_id, app.owner, access)).transpose()?;
    let mut llm = crate::store::Connections::default();
    let saved = async {
        let provider = match (&draft, &req.connection) {
            (Some(draft), Some(c)) => {
                Some(connections::add(&mut llm, draft, c.name.as_deref(), Some(&c.default_model))?)
            }
            _ => None,
        };
        app.store
            .setup(
                email,
                identity.as_ref(),
                identity.is_none().then_some(req.password.as_str()),
                &llm,
                req.permission_mode,
                req.external_services.as_ref(),
            )
            .await
            .map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e))?;
        Ok::<_, ApiError>(provider)
    }
    .await;
    match (saved, draft) {
        (Ok(Some(provider)), Some(draft)) => connections::commit(app, draft, &provider).await,
        (Ok(_), _) => {}
        (Err(e), draft) => {
            // Keep the checked connection for a corrected attempt.
            app.drafts.restore(draft);
            return Err(e);
        }
    }
    app.drafts.clear(app).await;
    app.auth.finish_setup();
    if req.external_services.is_some() {
        let controller = app.args.connect.clone();
        tokio::spawn(async move {
            controller.activate_setup().await;
        });
    }
    let (session, token) = app.store.create_session(&req.device_name, identity.map(|p| p.key)).await?;
    info!(device = %session.name, "first-run setup completed");
    let view = session_view(&session, session.id);
    Ok(Json(AuthResponse { token, session: view }))
}

async fn login(
    Extension(app): Extension<AppState>,
    Json(req): Json<LoginRequest>,
) -> ApiResult<AuthResponse> {
    app.auth.require_password()?;
    if !configured(&app.store).await? {
        return Err(ApiError::new(StatusCode::CONFLICT, "this server is not set up yet"));
    }
    let directory = app.accounts.clone();
    let _guard = directory.write.lock().await;
    let user = accounts::by_email(&directory.db, &req.email).await?;
    let target = match user {
        Some(a) if a.status == "active" => Some(app.for_owner(a.id)),
        _ => None,
    };
    if let Some(target) = target
        && target.is_active()
        && target.store.verify_password(&req.password).await
    {
        let (session, token) = target.store.create_session(&req.device_name, None).await?;

        info!(device = %session.name, "signed in");
        let view = session_view(&session, session.id);
        return Ok(Json(AuthResponse { token, session: view }));
    }
    drop(_guard);
    tokio::time::sleep(Duration::from_millis(500)).await;
    Err(ApiError::new(StatusCode::UNAUTHORIZED, "invalid email or password"))
}

async fn logout(Extension(app): Extension<AppState>, Authed(s): Authed) -> Result<StatusCode, ApiError> {
    app.store.delete_session(s.id).await?;
    app.diagnostics.set(s.id, false);
    app.runtime.deliveries.revoke(app.owner, s.id);
    app.devices.drop_session(s.id);
    Ok(StatusCode::NO_CONTENT)
}

async fn change_password(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(req): Json<ChangePasswordRequest>,
) -> Result<StatusCode, ApiError> {
    app.auth.require_password()?;
    let _guard = app.accounts.write.lock().await;
    if !app.is_active() || !app.store.verify_password(&req.current_password).await {
        return Err(ApiError::new(StatusCode::FORBIDDEN, "current password is wrong"));
    }
    app.store
        .change_password(&req.new_password)
        .await
        .map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e))?;
    Ok(StatusCode::NO_CONTENT)
}

async fn list_sessions(
    Extension(app): Extension<AppState>,
    Authed(s): Authed,
) -> ApiResult<Vec<SessionView>> {
    Ok(Json(app.store.sessions().await.iter().map(|x| session_view(x, s.id)).collect()))
}

async fn rename_session(
    Extension(app): Extension<AppState>,
    Authed(actor): Authed,
    Path(id): Path<Uuid>,
    Json(body): Json<unum_proto::client::RenameSession>,
) -> Result<StatusCode, ApiError> {
    let name = unum_proto::connect::connect_device_name(&body.name)
        .ok_or_else(|| ApiError::new(StatusCode::BAD_REQUEST, "invalid session name"))?;
    let result = sqlx::query(
        "UPDATE sessions SET name=$1 WHERE owner_id=$2 AND id=$3
        AND EXISTS (SELECT 1 FROM sessions s JOIN accounts a ON a.id=s.owner_id
          WHERE s.owner_id=$2 AND s.id=$4 AND a.status='active')",
    )
    .bind(name)
    .bind(app.owner.to_string())
    .bind(id.to_string())
    .bind(actor.id.to_string())
    .execute(&app.store.db.pool)
    .await
    .map_err(|_| ApiError::new(StatusCode::SERVICE_UNAVAILABLE, "session service unavailable"))?;
    if result.rows_affected() != 1 {
        return Err(ApiError::new(StatusCode::NOT_FOUND, "session not found"));
    }
    app.store.db.changed("sessions");
    Ok(StatusCode::NO_CONTENT)
}

async fn delete_session(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if app.store.delete_session(id).await? {
        app.diagnostics.set(id, false);
        app.runtime.deliveries.revoke(app.owner, id);
        app.devices.drop_session(id);
        Ok(StatusCode::NO_CONTENT)
    } else {
        Err(ApiError::new(StatusCode::NOT_FOUND, "session not found"))
    }
}

mod browser_routes;
mod capsules;
mod chat_stream;
mod conversations;
mod devices;
mod environments;
mod files;
mod mcp_routes;
mod models;
mod policy_routes;
mod projects;
mod secrets;
mod skill_routes;

use browser_routes::{
    add_browser_profile, browser_preview, browser_profiles, browser_tabs, browser_ws, remove_browser_profile,
    reset_browser, reset_browser_profile, take_browser, unlink_browser_login, update_browser_profile, viewer,
};
use capsules::{
    cancel_refresh, capsule_access, capsule_browser, capsule_browser_http, capsule_browser_stream,
    capsule_error, capsule_history, capsule_http, capsule_info, capsule_library, capsule_permission,
    capsule_revision, import_capsule, list_capsules, manage_capsule, put_capsule_sources, refresh_status,
    run_capsule, set_capsule_access, start_refresh, uninstall_capsule,
};
use chat_stream::{
    AppStream, CompactChat, activity_events, activity_session, chat_session, subagent_ws, ws_handler,
};
use conversations::{
    archive_conversation, archive_count, archived_items, branch_conversation, conversation_page,
    conversation_summary, delete_conversation, list_archived, list_conversations, mark_read,
    regenerate_conversation, restore_conversation, set_retention, transcript_page,
};
use devices::{device_ws, list_devices, request_device_update};
use environments::{
    create_env, delete_env, env_home, env_mcp, list_env_dir, list_envs, search_env_dirs, set_env_details,
    set_env_enabled, update_env_mcp,
};
use files::{
    attachment_thumbnail, conversation_files, discard_attachment, download_attachment, file_detail,
    file_retention, file_timeline, keep_file, remove_file, upload_attachment,
};
pub(crate) use files::{connect_discard, connect_upload};
use mcp_routes::{
    connect_mcp, create_mcp, delete_mcp, get_mcp, get_mcp_access, list_mcp, oauth_callback, put_mcp_access,
    refresh_mcp, set_mcp_enabled, set_mcp_token,
};
use models::{deps_for_profiles, estimate_usage, resolve_model};
pub(crate) use models::{profile_llm, queue_deps, turn_deps};
use policy_routes::{get_policy, policy_tools, put_policy};
use projects::{
    create_project, delete_project, get_project, list_projects, project_conversation_count, rename_project,
};
use secrets::{create_secret, delete_secret, list_secrets, rename_secret, replace_secret, secret_usage};
use skill_routes::{
    create_skill, delete_skill, export_skill, get_skill, get_skill_access, import_skill, list_skills,
    put_skill_access, set_skill_enabled, update_skill,
};

fn bad_request(e: anyhow::Error) -> ApiError {
    ApiError::new(StatusCode::BAD_REQUEST, format!("{e:#}"))
}

#[derive(serde::Deserialize)]
struct EnabledBody {
    enabled: bool,
}

// Dropping a JoinHandle detaches the task. A revoked transport must instead
// abort its writer, preview and live forwarder, even during a pending send.
struct SocketTask(tokio::task::JoinHandle<()>);
impl SocketTask {
    fn spawn(f: impl Future<Output = ()> + Send + 'static) -> Self {
        Self(tokio::spawn(f))
    }
}
impl Drop for SocketTask {
    fn drop(&mut self) {
        self.0.abort();
    }
}

// Long-lived transports must not outlive a revoked login or disabled account.
async fn guarded(app: AppState, id: Uuid, work: impl Future<Output = ()>) {
    let mut active = app.active.subscribe();
    let mut revoked = app.store.revocations.subscribe();
    let valid = || async {
        matches!(
            sqlx::query("SELECT 1 FROM sessions WHERE id=$1 AND owner_id=$2")
                .bind(id.to_string())
                .bind(app.owner.to_string())
                .fetch_optional(&app.store.db.pool)
                .await,
            Ok(Some(_))
        )
    };
    if !app.is_active() || !valid().await {
        return;
    }
    tokio::pin!(work);
    loop {
        tokio::select! {biased;
            _=active.changed()=>return,
            _=revoked.changed()=>if !valid().await{return;},
            _=&mut work=>return,
        }
    }
}

#[cfg(test)]
mod session_tests {
    use super::*;

    #[test]
    fn compact_chat_omits_only_successful_delegation_reports() {
        use unum_proto::client::TranscriptItem;
        let mut projection = CompactChat::default();
        let id = Uuid::new_v4();
        let mut opened = CoreToClient::Opened {
            item_start: 0,
            turn_start: 0,
            latest_route: None,
            active_runs: vec![],
            pending_requests: vec![],
            pending_delegations: vec![],
            usage: None,
            revision: 0,
            request_id: None,
            result_seq: 0,
            id: None,
            running: true,
            activity: None,
            goal: None,
            items: vec![TranscriptItem::Tool {
                id,
                name: "subagent_run".into(),
                arguments: serde_json::json!(["task"]),
                ok: None,
                output: None,
                started_at: None,
            }],
        };
        projection.project(&mut opened);
        assert!(!serde_json::to_string(&opened).unwrap().contains("task"));
        for (tool, ok, expected) in [(Uuid::new_v4(), true, "report"), (id, true, "")] {
            let mut result = CoreToClient::ToolResult { id: tool, ok, output: "report".into() };
            projection.project(&mut result);
            assert!(matches!(result, CoreToClient::ToolResult {output,..} if output==expected));
        }
        let mut call = CoreToClient::ToolCall {
            id,
            name: "subagent_run".into(),
            arguments: serde_json::json!(["task"]),
            started_at: None,
        };
        projection.project(&mut call);
        let mut error = CoreToClient::ToolResult { id, ok: false, output: "denied".into() };
        projection.project(&mut error);
        assert!(matches!(error, CoreToClient::ToolResult {output,..} if output=="denied"));
        assert!(projection.pending.is_empty());
    }

    async fn assert_error<T>(result: Result<T, ApiError>, status: StatusCode, message: &str) {
        let response = result.err().expect("authentication should fail").into_response();
        assert_eq!(response.status(), status);
        let body = axum::body::to_bytes(response.into_body(), 1024).await.unwrap();
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&body).unwrap(),
            serde_json::json!({"error": message})
        );
    }

    async fn assert_unavailable(store: &Store, token: &str) {
        let status = StatusCode::SERVICE_UNAVAILABLE;
        let message = "session service unavailable";
        assert_error(Authed::required(store, Some(token)).await, status, message).await;
        assert_error(Authed::optional(store, Some(token)).await, status, message).await;
    }

    #[tokio::test]
    async fn rename_login_preserves_access_and_checks_live_owner() -> anyhow::Result<()> {
        let test = crate::test_app::TestApp::new().await?;
        let app = &test.app;
        let store = &app.store;
        let (actor, _) = store.create_session("desktop", None).await?;
        let (other, token) = store.create_session("phone", None).await?;
        let change = |id, name: &str| {
            rename_session(
                Extension(app.clone()),
                Authed(actor.clone()),
                Path(id),
                Json(unum_proto::client::RenameSession { name: name.into() }),
            )
        };
        assert_eq!(change(other.id, "  ").await.unwrap_err().0, StatusCode::BAD_REQUEST);
        assert_eq!(change(Uuid::new_v4(), "new").await.unwrap_err().0, StatusCode::NOT_FOUND);
        assert_eq!(change(other.id, "  새 휴대폰 ").await.ok().unwrap(), StatusCode::NO_CONTENT);
        assert_eq!(store.resolve(&token).await?.unwrap().name, "새 휴대폰");
        store.delete_session(actor.id).await?;
        assert_eq!(change(other.id, "new").await.unwrap_err().0, StatusCode::NOT_FOUND);
        Ok(())
    }

    #[tokio::test]
    async fn missing_session_is_not_a_store_outage() -> anyhow::Result<()> {
        let store = Store::new(crate::db::Db::connect(&unum_test_db::fresh().await?).await?);
        let (session, token) = store.create_session("test", None).await?;
        assert!(matches!(Authed::required(&store, Some(&token)).await, Ok(Authed(s)) if s.id == session.id));
        store.delete_session(session.id).await?;
        assert_error(
            Authed::required(&store, Some(&token)).await,
            StatusCode::UNAUTHORIZED,
            "session expired; sign in again",
        )
        .await;
        assert!(matches!(Authed::optional(&store, Some(&token)).await, Ok(None)));
        store.db.pool.close().await;
        assert_error(
            configured(&store).await,
            StatusCode::SERVICE_UNAVAILABLE,
            "session service unavailable",
        )
        .await;
        assert_unavailable(&store, &token).await;
        assert!(matches!(Authed::optional(&store, None).await, Ok(None)));
        assert_error(Authed::required(&store, None).await, StatusCode::UNAUTHORIZED, "sign in required")
            .await;
        Ok(())
    }

    #[tokio::test]
    async fn unreadable_session_is_not_expired() -> anyhow::Result<()> {
        let store = Store::new(crate::db::Db::connect(&unum_test_db::fresh().await?).await?);
        let (_, token) = store.create_session("test", None).await?;
        sqlx::query("ALTER TABLE sessions ALTER COLUMN last_seen TYPE text USING 'invalid'::text")
            .execute(&store.db.pool)
            .await?;
        assert_unavailable(&store, &token).await;
        Ok(())
    }
}

#[cfg(test)]
mod vault_tests;
