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
        .route("/capsules/-/library", get(list_pods))
        .route("/capsules/-/import", post(import_pod))
        .route("/capsules/{name}/manage", post(manage_pod))
        .route("/capsules/{name}/history", get(pod_history))
        .route("/capsules/{name}/source", get(pod_revision))
        .route("/capsules/{name}/access", get(capsule_access).put(set_capsule_access))
        .route("/capsules/{name}/permissions", put(pod_permission))
        .route("/capsules/{name}/browser", get(pod_browser).post(pod_browser_http))
        .route("/capsules/{name}/browser/stream", post(pod_browser_stream))
        .route("/capsules/{name}/http", post(pod_http))
        .route("/capsules/{name}/refresh", post(start_refresh).get(refresh_status).delete(cancel_refresh))
        .route("/capsules/{name}/run", post(run_pod))
        .route("/capsules", get(list_capsules))
        .route("/capsules/{name}", get(capsule_info).delete(uninstall_capsule))
        .route("/capsules/{name}/reset", post(reset_capsule))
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

// ---------------------------------------------------------------------------
// Paired environments

async fn list_envs(Extension(app): Extension<AppState>, _: Authed) -> Result<Response, ApiError> {
    Ok(Json(app.hub.all().await?).into_response())
}

async fn set_env_details(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
    Json(mut body): Json<unum_proto::hub::EnvDetails>,
) -> Result<Response, ApiError> {
    body.display_name = body.display_name.trim().to_owned();
    body.description = body.description.trim().to_owned();
    if !(1..=80).contains(&body.display_name.chars().count())
        || body.display_name.chars().any(char::is_control)
        || body.description.chars().count() > 1000
    {
        return Err(ApiError::new(
            StatusCode::BAD_REQUEST,
            "Expected a single-line name (1–80 characters) and description (up to 1000 characters)",
        ));
    }
    Ok(Json(app.hub.set_details(&name, body).await?).into_response())
}

async fn set_env_enabled(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
    Json(body): Json<unum_proto::hub::EnvEnabled>,
) -> Result<Response, ApiError> {
    Ok(Json(app.hub.set_enabled(&name, &body).await?).into_response())
}

async fn create_env(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(req): Json<CreateEnvRequest>,
) -> Result<Response, ApiError> {
    let created = app.hub.create(&req).await?;
    Ok(Json(created).into_response())
}

async fn delete_env(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
) -> Result<StatusCode, ApiError> {
    app.hub.delete(&name).await?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(serde::Deserialize)]
struct DirQuery {
    path: String,
    limit: Option<usize>,
    #[serde(default)]
    offset: usize,
    #[serde(default)]
    hidden: bool,
}

#[derive(serde::Deserialize)]
struct FolderSearch {
    query: String,
    hidden: bool,
    cursor: Option<Uuid>,
}

async fn resolve_home(app: &AppState, env: &unum_proto::hub::EnvInfo) -> Result<String, ApiError> {
    use unum_proto::envd::{Op, OpResult, OpValue};
    if env.wsl.is_some() {
        match app.hub.op(&env.name, &Op::Home).await? {
            OpResult::Ok { value: OpValue::Home { path } } if path.starts_with('/') => return Ok(path),
            OpResult::Err { message } => return Err(ApiError::new(StatusCode::BAD_GATEWAY, message)),
            _ => return Err(ApiError::new(StatusCode::BAD_GATEWAY, "Invalid WSL home")),
        }
    }
    env.home
        .clone()
        .filter(|h| !h.is_empty())
        .ok_or_else(|| ApiError::new(StatusCode::BAD_REQUEST, "Home folder unavailable; check envd"))
}

/// Local MCP launch settings. Pairing an environment already grants shell access.
async fn env_mcp(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
) -> ApiResult<unum_proto::envd::LocalMcpConfig> {
    app.hub.mcp_settings(&name).await.map(Json).map_err(hub_error)
}

/// Keep the hub's status (disabled, offline, outdated envd, rejected settings).
fn hub_error(e: anyhow::Error) -> ApiError {
    match env_hub::error_status(&e) {
        Some(status) => ApiError::new(status, format!("{e:#}")),
        None => e.into(),
    }
}

async fn update_env_mcp(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
    Json(change): Json<unum_proto::envd::LocalMcpUpdate>,
) -> ApiResult<unum_proto::envd::LocalMcpConfig> {
    app.hub.update_mcp(&name, change).await.map(Json).map_err(hub_error)
}

async fn env_home(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
) -> ApiResult<String> {
    let env = app.hub.get(&name).await?;
    Ok(Json(resolve_home(&app, &env).await?))
}

async fn search_env_dirs(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
    axum::extract::Query(q): axum::extract::Query<FolderSearch>,
) -> ApiResult<unum_proto::envd::DirectoryPage> {
    use unum_proto::envd::{Op, OpResult, OpValue};
    let env = app.hub.get(&name).await?;
    let root = resolve_home(&app, &env).await?;
    let op = Op::SearchDirs { root, query: q.query, hidden: q.hidden, cursor: q.cursor };
    match app.hub.op(&name, &op).await? {
        OpResult::Ok { value: OpValue::Search(page) } => Ok(Json(page)),
        OpResult::Ok { .. } => Err(ApiError::new(StatusCode::BAD_GATEWAY, "unexpected answer")),
        OpResult::Err { message } => Err(ApiError::new(StatusCode::BAD_REQUEST, message)),
    }
}

/// Folders of a directory in an environment, for choosing a project folder.
async fn list_env_dir(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
    axum::extract::Query(q): axum::extract::Query<DirQuery>,
) -> Result<Response, ApiError> {
    use unum_proto::envd::{FolderWindow, Op, OpResult, OpValue};
    let page = q.limit.map(|limit| FolderWindow {
        offset: q.offset,
        limit: limit.clamp(1, FolderWindow::MAX_LIMIT),
        hidden: q.hidden,
    });
    match app.hub.op(&name, &Op::ListDir { path: q.path, page }).await? {
        OpResult::Ok { value: OpValue::Folders(result) } if page.is_some() => {
            Ok(Json(result).into_response())
        }
        OpResult::Ok { value: OpValue::Dir { mut entries } } => {
            entries.retain(|e| e.is_dir);
            if let Some(window) = page {
                // Pre-paging envd ignores the optional window on ListDir.
                let names =
                    entries.into_iter().filter(|e| window.hidden || !e.hidden).map(|e| e.name).collect();
                return Ok(Json(window.select(names)).into_response());
            }
            entries.sort_by_key(|e| e.name.to_lowercase());
            Ok(Json(entries).into_response())
        }
        OpResult::Ok { .. } => Err(ApiError::new(StatusCode::BAD_GATEWAY, "unexpected answer")),
        OpResult::Err { message } => Err(ApiError::new(StatusCode::BAD_REQUEST, message)),
    }
}

// ---------------------------------------------------------------------------
// Chat WebSocket

pub(crate) async fn turn_deps(
    app: &AppState,
    conv: &Conversation,
    llm: LlmClient,
    agent_id: Option<Uuid>,
) -> anyhow::Result<chat::TurnDeps> {
    let profiles = app.store.agent_profiles().await?;
    deps_for_profiles(app, conv, llm, agent_id, &profiles).await
}

async fn deps_for_profiles(
    app: &AppState,
    conv: &Conversation,
    llm: LlmClient,
    agent_id: Option<Uuid>,
    profiles: &unum_proto::agents::AgentProfiles,
) -> anyhow::Result<chat::TurnDeps> {
    let profile = profiles.resolve(agent_id);
    anyhow::ensure!(agent_id.is_none_or(|id| id == profile.id), "Agent removed. Select another agent.");
    let instructions = profiles.instructions(profile);
    let mut policy = app.store.policy().await?;
    policy.agent_revision = profiles.revision;
    crate::policy::apply_agent(&mut policy, &profile.permissions);
    Ok(chat::TurnDeps {
        agent_id: profile.id,
        session: None,
        identity: crate::prompts::Identity::of(profile),
        instructions,
        prompts: app.store.prompts().await?,
        server: app.clone(),
        hub: app.hub.clone(),
        llm,
        runtime: app.runtime.clone(),
        store: app.store.clone(),
        policy,
        skills: app.skills.clone(),
        skill_access: app.store.skill_access().await,
        mcp: app.mcp.clone(),
        mcp_access: app.store.mcp_access().await,
        browsers: app.browsers.clone(),
        vault: app.vault.clone(),
        devices: app.devices.clone(),
        project: match conv.summary().project {
            Some(pid) => Some(
                app.projects
                    .get(pid)
                    .await?
                    .ok_or_else(|| anyhow::anyhow!("This conversation's project was deleted."))?,
            ),
            None => None,
        },
    })
}

pub(crate) async fn profile_llm(
    app: &AppState,
    profile: &unum_proto::agents::AgentProfile,
    conversation: Uuid,
) -> anyhow::Result<LlmClient> {
    let settings = app.store.llm().await?;
    let (provider, model) = match &profile.model {
        Some(m) => settings.find(m.provider).map(|p| (p, m.model.as_str())),
        None => settings.selected(),
    }
    .ok_or_else(|| anyhow::anyhow!("Configure a model for this agent"))?;
    Ok(LlmClient::for_model(provider, &app.vault, conversation, &app.models, model.to_owned(), None)
        .with_effort(profile.model.as_ref().and_then(|m| m.effort.clone())))
}

/// The client for a conversation's next turn, by id, and the route to save.
///
/// A conversation keeps the model it used last. Only a removed provider
/// moves it to the default model.
async fn resolve_model(
    app: &AppState,
    conv: Option<&Conversation>,
    selection: Option<ModelSelection>,
) -> Result<(impl Fn(Uuid) -> LlmClient + use<>, TurnModel), String> {
    let settings = app.store.llm().await.map_err(|_| "the server is not set up".to_owned())?;
    let profiles = app.store.agent_profiles().await.map_err(|_| "Could not load agents")?;
    let previous = conv.and_then(|c| c.route());
    let requested = match &selection {
        Some(ModelSelection::Agent { agent_id }) => Some(*agent_id),
        Some(ModelSelection::Pinned { agent_id, .. }) => *agent_id,
        _ => None,
    };
    let prior = previous.as_ref().and_then(|m| m.agent_id);
    let profile = profiles.resolve(requested.or(prior));
    if requested.is_some_and(|id| id != profile.id) {
        return Err("Agent removed. Select another agent.".into());
    }
    let agent_id = Some(profile.id);
    let saved = match selection {
        Some(ModelSelection::Pinned { provider, model, context_window, effort, .. }) => {
            let model = model.trim();
            if model.is_empty() || model.len() > 512 || model.chars().any(char::is_control) {
                return Err("Choose a valid model ID.".into());
            }
            if !settings.providers.iter().any(|p| p.id == provider) {
                return Err("This provider was removed. Choose another model and resend.".into());
            }
            if context_window.is_some_and(|n| !(1024..=100_000_000).contains(&n)) {
                return Err("Invalid context window".into());
            }
            if effort.as_deref().is_some_and(|e| !crate::llm::effort::valid(e)) {
                return Err("Invalid thinking level".into());
            }
            Some(TurnModel { agent_id, provider, model: model.to_owned(), context_window, effort })
        }
        _ if requested.is_none() && previous.is_some() && prior.is_none_or(|id| id == profile.id) => previous,
        _ => match &profile.model {
            Some(m) if !settings.providers.iter().any(|p| p.id == m.provider) => {
                return Err("This agent’s provider was removed. Choose another model.".into());
            }
            Some(m) => Some(TurnModel {
                agent_id,
                provider: m.provider,
                model: m.model.clone(),
                context_window: None,
                effort: None,
            }),
            None => None,
        },
    };
    let (connection, model, override_window) =
        settings.route(saved.as_ref()).ok_or_else(|| "Configure a default model".to_owned())?;
    let effort = saved.as_ref().filter(|m| m.provider == connection.id).and_then(|m| m.effort.clone());
    // The agent's level belongs to the agent's model, not to one picked over it.
    let level = effort.clone().or_else(|| {
        let own = profile.model.as_ref()?;
        (own.provider == connection.id && own.model == model).then(|| own.effort.clone()).flatten()
    });
    let route = TurnModel {
        agent_id,
        provider: connection.id,
        model: model.clone(),
        context_window: override_window,
        effort,
    };
    let connection = connection.clone();
    let app = app.clone();
    Ok((
        move |id| {
            LlmClient::for_model(&connection, &app.vault, id, &app.models, model.clone(), override_window)
                .with_effort(level.clone())
        },
        route,
    ))
}

pub(crate) async fn queue_deps(
    app: &AppState,
    conv: &Conversation,
) -> anyhow::Result<(chat::TurnDeps, TurnModel)> {
    let (llm_for, route) = resolve_model(app, Some(conv), None).await.map_err(anyhow::Error::msg)?;
    Ok((turn_deps(app, conv, llm_for(conv.id), route.agent_id).await?, route))
}

/// Context usage of the next request of `conv` (or of a new conversation in
/// `project`) with the model `llm_for` builds.
async fn estimate_usage(
    app: &AppState,
    conv: Option<&Conversation>,
    project: Option<Uuid>,
    agent_id: Option<Uuid>,
    llm_for: impl Fn(Uuid) -> LlmClient,
) -> Result<unum_proto::client::ContextUsage, String> {
    let draft;
    let conv = match conv {
        Some(c) => c,
        None => {
            draft = app.conversations.draft(project);
            &draft
        }
    };
    let deps = turn_deps(app, conv, llm_for(conv.id), agent_id).await.map_err(|e| format!("{e:#}"))?;
    crate::agent::usage(&deps.turn(conv)).await.map_err(|e| format!("{e:#}"))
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
struct EditLease(Uuid, Option<std::sync::Weak<Conversation>>);
impl Drop for EditLease {
    fn drop(&mut self) {
        if let Some(c) = self.1.as_ref().and_then(std::sync::Weak::upgrade) {
            c.release_queue_edit(self.0);
        }
    }
}

/// A projection is private to the socket (a model choice may still be unsent).
/// Rebuild the fixed prompt from current tools and instructions, reusing the
/// conversation's tokenized history. Never hold up Stop or publish a projection
/// that raced with a turn.
fn preview_context(
    app: AppState,
    out: mpsc::Sender<CoreToClient>,
    conv: Option<Arc<Conversation>>,
    project: Option<Uuid>,
    selection: Option<ModelSelection>,
    request_id: Option<u64>,
    revision: u64,
) -> SocketTask {
    SocketTask::spawn(async move {
        let result = match resolve_model(&app, conv.as_deref(), selection).await {
            Ok((llm_for, route)) => {
                estimate_usage(&app, conv.as_deref(), project, route.agent_id, llm_for).await
            }
            Err(e) => Err(e),
        };
        if conv.as_ref().is_some_and(|c| c.context_revision() != revision) {
            return;
        }
        let msg = match result {
            Ok(usage) => CoreToClient::ContextUsage { usage, id: conv.map(|c| c.id), revision, request_id },
            Err(message) if request_id.is_none() => CoreToClient::Error { message },
            // A background projection is not a chat turn (e.g. first setup).
            Err(_) => return,
        };
        let _ = out.send(msg).await;
    })
}

async fn mark_read(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(body): Json<unum_proto::client::ReadConversation>,
) -> Result<StatusCode, ApiError> {
    if let Some(c) = app.conversations.get(id).await?
        && c.mark_read(body.result_seq).await?
    {
        return Ok(StatusCode::NO_CONTENT);
    }
    Err(ApiError::new(StatusCode::NOT_FOUND, "conversation not found"))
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

/// Read-only inspector. A dropped socket never cancels work or answers a request.
async fn subagent_ws(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
    Path((conversation, id)): Path<(Uuid, Uuid)>,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    let missing = || ApiError::new(StatusCode::NOT_FOUND, "no such run");
    let conv = app.conversations.get(conversation).await?.ok_or_else(missing)?;
    let mut snapshot = match conv.inspect_run(id) {
        Some(live) => live,
        None => (conv.saved_run(id).await?.ok_or_else(missing)?, tokio::sync::watch::channel(()).1),
    };
    let guard = app.clone();
    Ok(ws.on_upgrade(move |mut socket| {
        guarded(guard, session.id, async move {
            loop {
                let (run, mut changes) = snapshot;
                let Ok(text) = serde_json::to_string(&run) else { break };
                if socket.send(Message::Text(text.into())).await.is_err() || !run.status.active() {
                    break;
                }
                loop {
                    tokio::select! {
                        message = socket.recv() => match message {
                            Some(Ok(Message::Ping(_) | Message::Pong(_))) => continue,
                            _ => return,
                        },
                        changed = changes.changed() => {
                            if changed.is_err() { return; }
                            break;
                        }
                    }
                }
                // Bound serialization frequency even for providers streaming one character at a time.
                tokio::time::sleep(Duration::from_millis(75)).await;
                let Some(next) = conv.inspect_run(id) else { break };
                snapshot = next;
            }
            let _ = socket.close().await;
        })
    }))
}

/// Browsers cannot set headers on WebSocket requests, so the token may also
/// come from the `token` query parameter (see [`bearer`]).
async fn activity_events(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
    axum::extract::Query(options): axum::extract::Query<unum_proto::client::ActivityOptions>,
    ws: WebSocketUpgrade,
) -> Response {
    ws.on_upgrade(move |socket| {
        guarded(app.clone(), session.id, activity_session(app, AppStream::Direct(socket.split()), options))
    })
}

enum AppStream {
    Direct((futures::stream::SplitSink<WebSocket, Message>, futures::stream::SplitStream<WebSocket>)),
    Connect(mpsc::Receiver<String>, mpsc::Sender<String>),
}

enum TextSink {
    Direct(futures::stream::SplitSink<WebSocket, Message>),
    Connect(mpsc::Sender<String>),
}

impl TextSink {
    async fn send(&mut self, text: String) -> Result<(), ()> {
        match self {
            Self::Direct(sink) => sink.send(Message::Text(text.into())).await.map_err(|_| ()),
            Self::Connect(tx) => tx.send(text).await.map_err(|_| ()),
        }
    }
}

impl AppStream {
    fn split(self) -> (TextSink, impl futures::Stream<Item = Result<Message, axum::Error>> + Unpin) {
        match self {
            Self::Direct((sink, stream)) => (TextSink::Direct(sink), stream.left_stream()),
            Self::Connect(mut rx, tx) => {
                let stream = futures::stream::poll_fn(move |cx| rx.poll_recv(cx))
                    .map(|text| Ok(Message::Text(text.into())));
                (TextSink::Connect(tx), stream.right_stream())
            }
        }
    }
}

async fn activity_session(app: AppState, socket: AppStream, options: unum_proto::client::ActivityOptions) {
    let (mut sink, mut stream) = socket.split();
    let sidebar = &app.conversations.sidebar;
    let period = Duration::from_secs(20);
    let mut heartbeat = tokio::time::interval_at(tokio::time::Instant::now() + period, period);
    heartbeat.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    'resync: loop {
        let Ok((mut event, mut events)) = sidebar.subscribe(options.sparse).await else {
            warn!("activity snapshot unavailable");
            return;
        };
        loop {
            let Ok(text) = serde_json::to_string(&event) else { return };
            if sink.send(text).await.is_err() {
                return;
            }
            event = loop {
                tokio::select! {
                    _ = heartbeat.tick() => break sidebar.heartbeat(),
                    frame = stream.next() => match frame {
                        None | Some(Err(_) | Ok(Message::Close(_))) => return,
                        _ => continue,
                    },
                    result = events.recv() => match result {
                        Ok(change) => break change,
                        Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue 'resync,
                        Err(_) => return,
                    }
                }
            };
        }
    }
}

async fn ws_handler(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
    axum::extract::Query(options): axum::extract::Query<ChatOptions>,
    ws: WebSocketUpgrade,
) -> Response {
    let changes = app.archives().subscribe();
    let context_updates = app.context_updates().clone();
    ws.on_upgrade(move |socket| {
        guarded(
            app.clone(),
            session.id,
            chat_session(
                app,
                session.id,
                AppStream::Direct(socket.split()),
                changes,
                context_updates.subscribe(),
                options,
            ),
        )
    })
}

// Replacements end in a user message and require an idle conversation:
// there are no pending controls to carry across this boundary.
fn bound_replacement(event: &mut CoreToClient, lazy: bool) {
    if let CoreToClient::Opened { items, item_start, turn_start, latest_route, .. } = event
        && let Some(TranscriptItem::User { route, .. }) = items.last()
    {
        latest_route.clone_from(route);
        if lazy {
            let (cut, projected) = chat::lazy_tail(items, *item_start, chat::PAGE);
            *item_start += cut;
            *turn_start += items[..cut].iter().filter(|i| matches!(i, TranscriptItem::User { .. })).count();
            *items = projected;
            return;
        }
        let cut = items.len().saturating_sub(chat::PAGE);
        *item_start += cut;
        *turn_start += items.drain(..cut).filter(|i| matches!(i, TranscriptItem::User { .. })).count();
    }
}

/// Strip duplicated delegation payloads only on the display transport. Never
/// modify an approval request, a failed tool's diagnostic or provider history.
#[derive(Default)]
struct CompactChat {
    pending: std::collections::HashSet<Uuid>,
}

impl CompactChat {
    fn compact_items(&mut self, items: &mut [TranscriptItem]) {
        for item in items {
            match item {
                TranscriptItem::Subagent { run } => *run = run.compact(),
                TranscriptItem::Tool { id, name, arguments, ok, output, .. }
                    if chat::delegation_tool(name) =>
                {
                    *arguments = serde_json::json!({});
                    match ok {
                        None => {
                            self.pending.insert(*id);
                        }
                        Some(true) => *output = Some(String::new()),
                        Some(false) => {}
                    }
                }
                _ => {}
            }
        }
    }

    fn project(&mut self, event: &mut CoreToClient) {
        match event {
            CoreToClient::Opened { items, active_runs, pending_delegations, .. } => {
                self.pending.clear();
                self.pending.extend(pending_delegations.drain(..));
                for run in active_runs {
                    *run = run.compact();
                }
                self.compact_items(items);
            }
            CoreToClient::ToolCall { id, name, arguments, .. } if chat::delegation_tool(name) => {
                self.pending.insert(*id);
                *arguments = serde_json::json!({});
            }
            CoreToClient::ToolResult { id, ok, output } if self.pending.remove(id) && *ok => output.clear(),
            CoreToClient::SubagentBatch { runs } => {
                for run in runs {
                    *run = run.compact();
                }
            }
            CoreToClient::Subagent { run } => *run = run.compact(),
            _ => {}
        }
    }
}

/// One stream follows one conversation at a time. Turns run in their own
/// task (see [`chat`]), so closing the socket does not cancel a reply.
async fn chat_session(
    app: AppState,
    session: Uuid,
    socket: AppStream,
    mut archive_changes: broadcast::Receiver<()>,
    mut changes: tokio::sync::watch::Receiver<()>,
    options: ChatOptions,
) {
    let window = if options.bounded_items {
        chat::Window::page(true, options.lazy_tools)
    } else if options.paged_items {
        chat::Window::Turns
    } else {
        chat::Window::Full
    };
    let mut subscribed = false;
    let (mut sink, mut stream) = socket.split();
    let (out_tx, mut out_rx) = mpsc::channel::<CoreToClient>(256);
    let mut writer = SocketTask::spawn(async move {
        let mut projection = CompactChat::default();
        loop {
            let mut msg = tokio::select! {
                msg = out_rx.recv() => match msg { Some(msg) => msg, None => break },
                change = archive_changes.recv() => match change {
                    Ok(()) => CoreToClient::ConversationsChanged {},
                    // Only the latest invalidation matters; it is still queued.
                    Err(broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(broadcast::error::RecvError::Closed) => break,
                },
            };
            // Regeneration broadcasts one legacy, whole-turn snapshot to all
            // subscribers. Apply the negotiated cap here too, before serialization.
            if options.bounded_items {
                bound_replacement(&mut msg, options.lazy_tools);
            }
            if options.compact_runs {
                projection.project(&mut msg);
            } else if !options.bounded_items
                && let CoreToClient::SubagentBatch { runs } = msg
            {
                // Existing clients expect individual run events.
                for run in runs {
                    let Ok(text) = serde_json::to_string(&CoreToClient::Subagent { run }) else { continue };
                    if sink.send(text).await.is_err() {
                        return;
                    }
                }
                continue;
            }
            let Ok(text) = serde_json::to_string(&msg) else { continue };
            if sink.send(text).await.is_err() {
                break;
            }
        }
    });

    let edit_owner = Uuid::new_v4();
    let mut edit_lease = EditLease(edit_owner, None);
    let release_edit = |c: &Arc<Conversation>| {
        if c.release_queue_edit(edit_owner) {
            c.wake_queue(&app);
        }
    };
    let mut current: Option<Arc<Conversation>> = None;
    // A failed Open must not turn a queued follow-up into a new global chat.
    let mut open_failed = false;
    // The project a new conversation (opened with id None) will belong to.
    let mut new_project: Option<Uuid> = None;
    let mut forward: Option<SocketTask> = None;
    let mut preview: Option<SocketTask> = None;
    let (lagged, mut resync) = mpsc::channel(1);
    loop {
        let Some(Ok(msg)) = (tokio::select! {
            _ = resync.recv() => break,
            result = changes.changed(), if subscribed => {
                if result.is_err() { break; }
                if out_tx.send(CoreToClient::ContextChanged).await.is_err() { break; }
                continue;
            },
            msg = stream.next() => msg,
        }) else {
            break;
        };
        let Message::Text(text) = msg else { continue };
        let send_error = |message: String| {
            let out = out_tx.clone();
            async move {
                let _ = out.send(CoreToClient::Error { message }).await;
            }
        };
        let input = serde_json::from_str::<ClientToCore>(&text);
        if matches!(input, Ok(ClientToCore::Open { .. } | ClientToCore::Usage { .. }))
            && let Some(task) = preview.take()
        {
            drop(task);
        }
        match input {
            Ok(ClientToCore::Ping) => {
                let _ = out_tx.send(CoreToClient::Pong).await;
            }
            Ok(ClientToCore::Open { id, project, request_id, selection, queue }) => {
                changes.borrow_and_update();
                subscribed = request_id.is_some();
                if let Some(f) = forward.take() {
                    drop(f);
                }
                if let Some(c) = current.take() {
                    release_edit(&c);
                }
                open_failed = true;
                new_project = None;
                let Some(id) = id else {
                    if let Some(pid) = project {
                        match app.projects.get(pid).await {
                            Ok(Some(_)) => new_project = Some(pid),
                            _ => {
                                send_error("This project no longer exists.".into()).await;
                                continue;
                            }
                        }
                    }
                    open_failed = false;
                    let _ = out_tx
                        .send(CoreToClient::Opened {
                            id: None,
                            request_id,
                            revision: 0,
                            usage: None,
                            item_start: 0,
                            turn_start: 0,
                            latest_route: None,
                            active_runs: vec![],
                            pending_requests: vec![],
                            pending_delegations: vec![],
                            items: vec![],
                            running: false,
                            result_seq: 0,
                            activity: None,
                            goal: None,
                        })
                        .await;
                    if queue {
                        let _ = out_tx
                            .send(CoreToClient::QueueChanged { revision: 0, paused: false, pending: vec![] })
                            .await;
                    }
                    if request_id.is_some() {
                        preview = Some(preview_context(
                            app.clone(),
                            out_tx.clone(),
                            None,
                            new_project,
                            selection,
                            request_id,
                            0,
                        ));
                    }
                    continue;
                };
                let Ok(result) = app.conversations.get(id).await else {
                    send_error("Could not load this conversation.".into()).await;
                    continue;
                };
                let Some(conv) = result else {
                    send_error("This conversation no longer exists.".into()).await;
                    continue;
                };
                let Ok(mut opened) = conv.open_socket(window).await else {
                    send_error("Could not load the transcript.".into()).await;
                    continue;
                };
                if let Err(e) = app.attachments.mark_removed(id, &mut opened.items).await {
                    send_error(e.to_string()).await;
                    continue;
                }
                // Commands can run under a temporary model. Don't restore a
                // different model's snapshot as the next input after a reopen.
                if !opened.running
                    && let Some(saved) = &opened.usage
                {
                    let route = conv.route();
                    // A settings edit or fresh discovery can change the window or just its source.
                    let settings = app.store.llm().await.ok();
                    let current = settings.as_ref().and_then(|s| s.route(route.as_ref()));
                    if current.is_none_or(|(p, model, configured)| {
                        route.as_ref().is_none_or(|r| r.provider != p.id)
                            || model != saved.model
                            || app.models.for_provider(p, &model, configured)
                                != (saved.window, saved.window_source)
                    }) {
                        opened.usage = None;
                    }
                }
                let needs_projection = !opened.running || opened.usage.is_none();
                let _ = out_tx
                    .send(CoreToClient::Opened {
                        id: Some(id),
                        request_id,
                        revision: opened.revision,
                        usage: if opened.running || selection.is_none() { opened.usage } else { None },
                        item_start: opened.item_start,
                        turn_start: opened.turn_start,
                        latest_route: opened.latest_route,
                        active_runs: opened.active_runs,
                        pending_requests: opened.pending_requests,
                        pending_delegations: opened.pending_delegations,
                        items: opened.items,
                        running: opened.running,
                        result_seq: opened.result_seq,
                        activity: opened.activity,
                        goal: opened.goal,
                    })
                    .await;
                if queue {
                    let _ = out_tx.send(opened.queue).await;
                }
                forward = Some(follow(opened.events, out_tx.clone(), lagged.clone()));
                if request_id.is_some() && needs_projection {
                    preview = Some(preview_context(
                        app.clone(),
                        out_tx.clone(),
                        Some(conv.clone()),
                        None,
                        if opened.running { None } else { selection },
                        request_id,
                        opened.revision,
                    ));
                }
                edit_lease.1 = Some(Arc::downgrade(&conv));
                current = Some(conv);
                open_failed = false;
            }
            Ok(ClientToCore::QueueAdd { id, text, attachments, attachment_refs, steer, interrupt }) => {
                let mode = if interrupt {
                    SendMode::Interrupt
                } else if steer {
                    SendMode::Steer
                } else {
                    SendMode::FollowUp
                };
                let message = match &current {
                    Some(c) => c
                        .queue_add(id, text, attachments, attachment_refs, mode, session)
                        .await
                        .err()
                        .map(|e| e.to_string()),
                    None => Some("No conversation is open.".into()),
                };
                if message.is_none()
                    && let Some(c) = &current
                {
                    c.wake_queue(&app);
                }
                let _ = out_tx.send(CoreToClient::QueueAck { id, message }).await;
            }
            Ok(ClientToCore::QueueChange { revision, action, id, text, index }) => {
                let result = match &current {
                    Some(c) => c.queue_change(edit_owner, revision, action, id, text, index).await,
                    None => Err(anyhow::anyhow!("No conversation is open.")),
                };
                match result {
                    Err(e) => {
                        let _ = out_tx.send(CoreToClient::QueueError { message: e.to_string() }).await;
                    }
                    Ok(()) => {
                        if matches!(action, unum_proto::client::QueueAction::BeginEdit)
                            && let Some(id) = id
                        {
                            let _ = out_tx.send(CoreToClient::QueueEditing { id }).await;
                        }
                        if let Some(c) = &current {
                            c.wake_queue(&app);
                        }
                    }
                }
            }
            Ok(input @ (ClientToCore::UserMessage { .. } | ClientToCore::ExecuteCommand { .. })) => {
                use unum_proto::client::ChatCommand;
                if open_failed {
                    send_error("Open a conversation before sending a message.".into()).await;
                    continue;
                }
                // Archive/restore can replace the live object while this socket
                // still holds the old one. Require a fresh Open in that case.
                if let Some(conv) = &current
                    && !app.conversations.current(conv.id).is_some_and(|live| Arc::ptr_eq(&live, conv))
                {
                    send_error("This conversation is no longer open.".into()).await;
                    continue;
                }
                let (text, command, selection, attachments, attachment_refs) = match input {
                    ClientToCore::UserMessage { text, selection, attachments, attachment_refs } => {
                        (text, None, selection, attachments, attachment_refs)
                    }
                    ClientToCore::ExecuteCommand { command, selection } => {
                        if matches!(command, ChatCommand::GoalPause | ChatCommand::GoalClear) {
                            let Some(conv) = &current else {
                                send_error("No goal to change.".into()).await;
                                continue;
                            };
                            if let Err(e) = conv.control_goal(matches!(command, ChatCommand::GoalClear)).await
                            {
                                send_error(e.to_string()).await;
                            }
                            continue;
                        }
                        if current.is_none()
                            && matches!(command, ChatCommand::Goal { replace_goal: Some(_), .. })
                        {
                            send_error("Goal changed during confirmation".into()).await;
                            continue;
                        }
                        let notice = match &command {
                            ChatCommand::Goal { objective, .. } => chat::validate_objective(objective).err(),
                            ChatCommand::GoalResume if current.is_none() => Some("No goal to resume."),
                            ChatCommand::Help => Some(
                                "/goal <objective> — start a goal\n/goal pause | resume | clear — manage the goal\n/compact [focus] — summarize older messages\n/resume — Continue an interrupted chat from saved results\n/help — list commands\n// — send a literal slash",
                            ),
                            ChatCommand::Resume if current.is_none() => Some(chat::NO_RESUME),
                            _ if current.is_none() => Some("No conversation to compact yet."),
                            _ => None,
                        };
                        if let Some(text) = notice {
                            let _ = out_tx.send(CoreToClient::CommandResult { text: text.into() }).await;
                            continue;
                        }
                        let title = match &command {
                            ChatCommand::Goal { objective, .. } => objective.trim().to_owned(),
                            _ => String::new(),
                        };
                        (title, Some(command), selection, vec![], vec![])
                    }
                    _ => unreachable!(),
                };
                if let Some(task) = preview.take() {
                    drop(task);
                }
                let (llm_for, route) = match resolve_model(&app, current.as_deref(), selection).await {
                    Ok(r) => r,
                    Err(message) => {
                        send_error(message).await;
                        continue;
                    }
                };
                if current.is_none() && !attachment_refs.is_empty() {
                    send_error("No such attachment in this conversation".into()).await;
                    continue;
                }
                let conv = match current.clone() {
                    Some(c) => c,
                    None => match app.conversations.create(&text, new_project).await {
                        Ok(c) => {
                            let _ = out_tx.send(CoreToClient::Created { conversation: c.summary() }).await;
                            forward = Some(follow(c.open().events, out_tx.clone(), lagged.clone()));
                            edit_lease.1 = Some(Arc::downgrade(&c));
                            current = Some(c.clone());
                            c
                        }
                        Err(e) => {
                            send_error(format!("{e:#}")).await;
                            continue;
                        }
                    },
                };
                let llm = llm_for(conv.id);
                let mut deps = match turn_deps(&app, &conv, llm, route.agent_id).await {
                    Ok(d) => d,
                    Err(e) => {
                        send_error(e.to_string()).await;
                        continue;
                    }
                };
                deps.session = Some(session);
                if let Err(e) =
                    chat::start_turn(conv, deps, text, command, route, attachments, attachment_refs).await
                {
                    send_error(format!("{e:#}")).await;
                }
            }
            Ok(ClientToCore::Usage { selection, request_id }) => {
                let revision = current.as_ref().map_or(0, |c| c.context_revision());
                preview = Some(preview_context(
                    app.clone(),
                    out_tx.clone(),
                    current.clone(),
                    new_project,
                    selection,
                    request_id,
                    revision,
                ));
            }
            Ok(ClientToCore::Stop) => {
                if let Some(c) = &current
                    && let Err(e) = c.stop_queue().await
                {
                    let _ = out_tx.send(CoreToClient::QueueError { message: e.to_string() }).await;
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
            Err(e) => {
                // Invalid action/index or attachment IDs are queue failures,
                // not turn errors. Preserve the add correlation ID if valid.
                let frame = serde_json::from_str::<serde_json::Value>(&text).unwrap_or_default();
                let error = match frame["type"].as_str() {
                    Some("queue_change") => {
                        CoreToClient::QueueError { message: "Invalid queue change".into() }
                    }
                    Some("queue_add") => match frame["id"].as_str().and_then(|id| id.parse().ok()) {
                        Some(id) => {
                            CoreToClient::QueueAck { id, message: Some("Invalid queued message".into()) }
                        }
                        None => CoreToClient::QueueError { message: "Invalid message ID".into() },
                    },
                    _ => CoreToClient::Error { message: format!("bad message: {e}") },
                };
                let _ = out_tx.send(error).await;
            }
        }
    }
    if let Some(c) = current {
        release_edit(&c);
    }
    if let Some(f) = forward.take() {
        drop(f);
    }
    if let Some(task) = preview {
        drop(task);
    }
    drop(out_tx);
    let _ = (&mut writer.0).await;
}

// ---------------------------------------------------------------------------
// Projects

async fn list_projects(
    Extension(app): Extension<AppState>,
    _: Authed,
    axum::extract::Query(query): axum::extract::Query<unum_proto::client::ProjectPageQuery>,
) -> Result<Response, ApiError> {
    if query.limit.is_none() && query.cursor.is_none() {
        return Ok(Json(app.projects.list().await?).into_response());
    }
    let page = crate::projects::ProjectRequest::try_from(query)
        .map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e))?;
    Ok(Json(app.projects.page(page).await?).into_response())
}

async fn project_conversation_count(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<i64> {
    Ok(Json(app.conversations.project_count(id).await?))
}

async fn get_project(
    Extension(app): Extension<AppState>,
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
    Extension(app): Extension<AppState>,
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
    Extension(app): Extension<AppState>,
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
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if !app.projects.delete(id).await? {
        return Err(ApiError::new(StatusCode::NOT_FOUND, "no such project"));
    }
    for cid in app.conversations.project_ids(id).await? {
        app.conversations.delete(cid).await?;
        app.browsers.close(cid).await;
    }
    app.conversations.delete_project_archives(id).await?;
    let _ = app.archives().send(());
    Ok(StatusCode::NO_CONTENT)
}

// ---------------------------------------------------------------------------
// Device capabilities

async fn list_devices(
    Extension(app): Extension<AppState>,
    _: Authed,
) -> Json<Vec<unum_proto::device::OnlineDevice>> {
    Json(app.devices.online())
}

async fn request_device_update(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<unum_proto::device::DeviceUpdateResponse> {
    app.devices.request_update(id).map_err(|e| ApiError::new(StatusCode::CONFLICT, e))?;
    Ok(Json(unum_proto::device::DeviceUpdateResponse { ok: true }))
}

async fn device_ws(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
    ws: WebSocketUpgrade,
) -> Response {
    ws.on_upgrade(move |socket| guarded(app.clone(), session.id, device_session(app, session, socket)))
}

/// One app connection offering device capabilities. The first message must
/// be `hello`; the connection is dropped when the session is revoked.
async fn device_session(app: AppState, session: Session, socket: WebSocket) {
    use unum_proto::device::{CoreToDevice, DeviceToCore};
    let (mut sink, mut stream) = socket.split();
    let hello = tokio::time::timeout(std::time::Duration::from_secs(10), stream.next()).await;
    let Ok(Some(Ok(Message::Text(text)))) = hello else { return };
    let Ok(DeviceToCore::Hello { platform, app_version, update_state, tools }) =
        serde_json::from_str::<DeviceToCore>(&text)
    else {
        return;
    };
    let (tx, mut rx) = mpsc::channel::<CoreToDevice>(32);
    // Only the device registry owns a strong sender. A heartbeat must not
    // keep the writer (and the revoked socket) alive after sign-out.
    let heartbeat = tx.downgrade();
    info!(device = %session.name, %platform, "device online");
    let id = app.devices.connect((session.id, &session.name), platform, app_version, update_state, tools, tx);
    app.store.db.changed("sessions");
    // A sign-out can race the initial hello after the HTTP upgrade.
    if !matches!(
        sqlx::query("SELECT 1 FROM sessions WHERE id=$1 AND owner_id=$2")
            .bind(session.id.to_string())
            .bind(app.owner.to_string())
            .fetch_optional(&app.store.db.pool)
            .await,
        Ok(Some(_))
    ) {
        app.devices.disconnect(id);
        return;
    }
    let devices = app.devices.clone();
    // The writer ends when the registry drops this connection (session
    // revoked, signed out); that ends the socket too.
    let mut writer = SocketTask::spawn(async move {
        while let Some(msg) = rx.recv().await {
            if !devices.may_send_capture(id, &msg) {
                continue;
            }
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
            _ = &mut writer.0 => break,
        };
        let Some(Ok(msg)) = msg else { break };
        let Message::Text(text) = msg else { continue };
        match serde_json::from_str::<DeviceToCore>(&text) {
            Ok(DeviceToCore::Ping) => {
                let Some(tx) = heartbeat.upgrade() else { break };
                let _ = tx.send(CoreToDevice::Pong).await;
            }
            Ok(DeviceToCore::UpdateHost { environment }) => {
                app.devices.set_update_host(id, environment);
                app.store.db.changed("sessions");
            }
            Ok(DeviceToCore::UpdateState { update_state }) => {
                app.devices.set_update_state(id, update_state);
                app.store.db.changed("sessions");
            }
            Ok(DeviceToCore::CaptureAvailable { enabled }) => app.devices.capture_available(id, enabled),
            Ok(DeviceToCore::CaptureRequest { id: call, packet }) => {
                app.devices.capture_request(id, call, packet)
            }
            Ok(DeviceToCore::CaptureResult { id: call, ok, jpeg, info }) => {
                app.devices.capture_result(id, call, ok, jpeg, info)
            }
            Ok(DeviceToCore::Tools { tools }) => app.devices.set_tools(id, tools),
            Ok(DeviceToCore::Result { id: call, ok, output }) => app.devices.result(id, call, ok, output),
            Ok(DeviceToCore::Hello { .. }) => {}
            Err(_) => warn!("bad device message"),
        }
    }
    app.devices.disconnect(id);
    app.store.db.changed("sessions");
    drop(writer);
    info!(device = %session.name, "device offline");
}

// ---------------------------------------------------------------------------
/// Forwards a conversation's live events to one socket.
fn follow(
    mut events: tokio::sync::broadcast::Receiver<CoreToClient>,
    out: mpsc::Sender<CoreToClient>,
    lagged: mpsc::Sender<()>,
) -> SocketTask {
    SocketTask::spawn(async move {
        loop {
            match events.recv().await {
                Ok(ev) => {
                    if out.send(ev).await.is_err() {
                        break;
                    }
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(n)) => {
                    warn!("chat listener lagged by {n} events");
                    // Force a new atomic open rather than appending deltas to a corrupt snapshot.
                    let _ = lagged.try_send(());
                    break;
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

async fn get_skill_access(Extension(app): Extension<AppState>, _: Authed) -> ApiResult<SkillAccessBody> {
    Ok(Json(SkillAccessBody { access: app.store.skill_access().await }))
}

async fn put_skill_access(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(b): Json<SkillAccessBody>,
) -> ApiResult<SkillAccessBody> {
    app.store.set_skill_access(b.access).await?;
    Ok(Json(b))
}

fn bad_request(e: anyhow::Error) -> ApiError {
    ApiError::new(StatusCode::BAD_REQUEST, format!("{e:#}"))
}

async fn list_pods(
    Extension(app): Extension<AppState>,
    _: Authed,
    axum::extract::Query(query): axum::extract::Query<unum_proto::pods::CapsuleLibraryQuery>,
) -> ApiResult<unum_proto::pods::CapsuleLibrary> {
    use crate::runtime::pods::LibraryRequest;
    use unum_proto::pods::CapsuleLibrary;
    let request = LibraryRequest::try_from(query).map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e))?;
    Ok(Json(match request {
        LibraryRequest::Legacy => CapsuleLibrary::List(app.runtime.pods().await?),
        LibraryRequest::Tools => CapsuleLibrary::List(app.runtime.tool_pods().await?),
        LibraryRequest::Page(page) => CapsuleLibrary::Page(app.runtime.capsule_page(page).await?),
    }))
}

fn pod_error(e: anyhow::Error) -> ApiError {
    if e.is::<crate::runtime::pods::Changed>() {
        ApiError::new(StatusCode::CONFLICT, "Capsule changed; reload")
    } else if e.is::<crate::runtime::refresh::NotGranted>() {
        ApiError::new(StatusCode::FORBIDDEN, "Refresh not permitted")
    } else {
        ApiError::new(StatusCode::BAD_REQUEST, "Capsule unavailable or operation not permitted")
    }
}

// Consent is an explicit owner action, never part of portable source. An
// older client that did not show the warning leaves first-open consent pending.
fn execution_consent(headers: &axum::http::HeaderMap) -> bool {
    headers.get("x-unum-capsule-execution").is_some_and(|v| v == "allow")
}
async fn import_pod(
    headers: axum::http::HeaderMap,
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(source): Json<unum_proto::pods::PodExport>,
) -> ApiResult<unum_proto::pods::PodSummary> {
    Ok(Json(app.runtime.import_pod(source, execution_consent(&headers)).await.map_err(pod_error)?))
}

async fn manage_pod(
    headers: axum::http::HeaderMap,
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    Json(change): Json<unum_proto::pods::PodManage>,
) -> Result<Response, ApiError> {
    Ok(match app.runtime.manage_pod(&id, change, execution_consent(&headers)).await.map_err(pod_error)? {
        Some(summary) => Json(summary).into_response(),
        None => StatusCode::NO_CONTENT.into_response(),
    })
}

async fn pod_history(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
) -> Result<Response, ApiError> {
    let history = app.runtime.pod_history(&id).await.map_err(pod_error)?;
    Ok(([("cache-control", "no-store")], Json(history)).into_response())
}

async fn pod_revision(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    axum::extract::Query(query): axum::extract::Query<unum_proto::pods::PodRevisionQuery>,
) -> Result<Response, ApiError> {
    let source = app.runtime.pod_revision(&id, query.revision).await.map_err(pod_error)?;
    Ok(([("cache-control", "no-store")], Json(source)).into_response())
}

async fn capsule_access(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
) -> ApiResult<unum_proto::pods::CapsuleAccess> {
    crate::runtime::access::load(&app, &id).await.map(Json).map_err(pod_error)
}

async fn set_capsule_access(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    Json(change): Json<unum_proto::pods::CapsuleAccess>,
) -> ApiResult<unum_proto::pods::CapsuleAccess> {
    crate::runtime::access::save(&app, &id, change).await.map(Json).map_err(pod_error)
}

async fn pod_permission(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    Json(change): Json<unum_proto::pods::PodPermission>,
) -> Result<StatusCode, ApiError> {
    app.runtime.set_pod_permission(&id, change, &app.store.policy().await?).await.map_err(pod_error)?;
    Ok(StatusCode::NO_CONTENT)
}

// Always JSON, never reflect guest status, content type, cookies or HTML onto Unum's origin.
async fn pod_browser(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    axum::extract::Query(query): axum::extract::Query<unum_proto::pods::PodBrowserQuery>,
) -> Result<Response, ApiError> {
    let bundle = app.runtime.pod_browser(&id, query.revision).await.map_err(pod_error)?;
    Ok(([("cache-control", "no-store")], Json(bundle)).into_response())
}

async fn pod_browser_http(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
    Path(id): Path<String>,
    Json(input): Json<unum_proto::pods::PodBridgeInput>,
) -> Result<Response, ApiError> {
    let output = Box::pin(app.runtime.browser_http(&app, session.id, &id, input)).await.map_err(pod_error)?;
    Ok(([("cache-control", "no-store")], Json(output)).into_response())
}
async fn pod_browser_stream(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
    Path(id): Path<String>,
    Json(input): Json<unum_proto::pods::PodStreamRequest>,
) -> Result<Response, ApiError> {
    let reply = app.runtime.deliveries.pull(&app, session.id, &id, input).await.map_err(|e| {
        if e.is::<crate::runtime::pods::Changed>() {
            pod_error(e)
        } else {
            ApiError::new(StatusCode::BAD_GATEWAY, "Response stream unavailable")
        }
    })?;
    Ok(([("cache-control", "no-store")], Json(reply)).into_response())
}

async fn pod_http(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    Json(input): Json<unum_proto::pods::PodHttpInput>,
) -> ApiResult<unum_proto::pods::PodHttpOutput> {
    Ok(Json(
        app.runtime
            .pod_http(&app, &id, input, crate::runtime::pods::Access::Owner(&app.store.policy().await?))
            .await
            .map_err(pod_error)?,
    ))
}

async fn start_refresh(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    Json(input): Json<unum_proto::pods::RefreshStart>,
) -> ApiResult<unum_proto::pods::RefreshStatus> {
    let status = crate::runtime::refresh::start(&app, &id, input.revision, input.force).await;
    Ok(Json(status.map_err(pod_error)?))
}

async fn refresh_status(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    axum::extract::Query(query): axum::extract::Query<unum_proto::pods::PodRevisionQuery>,
) -> Result<Response, ApiError> {
    let status = crate::runtime::refresh::status(&app, &id, query.revision).await.map_err(pod_error)?;
    Ok(([("cache-control", "no-store")], Json(status)).into_response())
}

async fn cancel_refresh(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    axum::extract::Query(query): axum::extract::Query<unum_proto::pods::PodRevisionQuery>,
) -> Result<StatusCode, ApiError> {
    crate::runtime::refresh::cancel(&app, &id, query.revision).await.map_err(pod_error)?;
    Ok(StatusCode::NO_CONTENT)
}

async fn run_pod(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    Json(input): Json<unum_proto::pods::PodInput>,
) -> ApiResult<unum_proto::pods::PodView> {
    Ok(Json(app.runtime.run_pod(&app, &id, input, &app.store.policy().await?).await.map_err(pod_error)?))
}

async fn list_capsules(Extension(app): Extension<AppState>, _: Authed) -> ApiResult<Vec<String>> {
    Ok(Json(app.runtime.schedulable_capsules().await?))
}
async fn capsule_info(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
) -> ApiResult<serde_json::Value> {
    Ok(Json(app.runtime.capsule_info(&name).await.map_err(bad_request)?))
}
async fn put_capsule_sources(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
    Json(req): Json<unum_proto::runtime::PutCapsuleSources>,
) -> Result<StatusCode, ApiError> {
    app.runtime.save_sources(&name, req).await.map_err(bad_request)?;
    Ok(StatusCode::NO_CONTENT)
}
async fn reset_capsule(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
) -> Result<StatusCode, ApiError> {
    app.runtime.remove_capsule(&name, true).await.map_err(bad_request)?;
    Ok(StatusCode::NO_CONTENT)
}
async fn uninstall_capsule(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
) -> Result<StatusCode, ApiError> {
    app.runtime.remove_capsule(&name, false).await.map_err(bad_request)?;
    Ok(StatusCode::NO_CONTENT)
}
#[derive(serde::Deserialize)]
struct UploadQuery {
    name: String,
}
// Typed, in-process calls only. No URI, query string, headers or bearer extraction.
pub(crate) async fn connect_upload(
    scope: AppState,
    session: Session,
    name: String,
    data: Vec<u8>,
) -> Response {
    upload_attachment(
        Extension(scope),
        Authed(session),
        axum::extract::Query(UploadQuery { name }),
        data.into(),
    )
    .await
    .into_response()
}

pub(crate) async fn connect_discard(scope: AppState, session: Session, id: Uuid) -> Response {
    discard_attachment(Extension(scope), Authed(session), Path(id)).await.into_response()
}

async fn upload_attachment(
    Extension(app): Extension<AppState>,
    _: Authed,
    axum::extract::Query(q): axum::extract::Query<UploadQuery>,
    data: axum::body::Bytes,
) -> ApiResult<unum_proto::client::Attachment> {
    app.attachments.upload(&q.name, data.to_vec()).await.map(Json).map_err(upload_error)
}

fn upload_error(error: anyhow::Error) -> ApiError {
    match error.downcast_ref::<crate::attachments::InvalidUpload>() {
        Some(input) => ApiError::new(StatusCode::BAD_REQUEST, input),
        None => ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "File upload failed."),
    }
}

#[test]
fn upload_errors_only_expose_input_validation() {
    let invalid = crate::attachments::InvalidUpload("The file is empty.".into());
    let error = upload_error(invalid.into());
    assert_eq!(error.0, StatusCode::BAD_REQUEST);
    assert_eq!(error.1, "The file is empty.");
    let error = upload_error(anyhow::anyhow!("private database diagnostic"));
    assert_eq!(error.0, StatusCode::INTERNAL_SERVER_ERROR);
    assert_eq!(error.1, "File upload failed.");
}

async fn download_attachment(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    headers: axum::http::HeaderMap,
) -> Result<Response, ApiError> {
    let a = app
        .attachments
        .find(id)
        .await?
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "no such attachment"))?;
    Ok(app.attachments.stream(&a, &headers).await?)
}
async fn attachment_thumbnail(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<Response, ApiError> {
    use axum::http::header;
    let png = app
        .attachments
        .thumbnail(id)
        .await
        .map_err(|_| ApiError::new(StatusCode::NOT_FOUND, "thumbnail unavailable"))?;
    Ok((
        [
            (header::CONTENT_TYPE, "image/png"),
            (header::CONTENT_DISPOSITION, "attachment"),
            (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
            (header::CACHE_CONTROL, "private, no-store"),
        ],
        png,
    )
        .into_response())
}

async fn discard_attachment(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    app.attachments.discard(id).await?;
    Ok(StatusCode::NO_CONTENT)
}
async fn conversation_files(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    axum::extract::Query(q): axum::extract::Query<unum_proto::client::GalleryQuery>,
) -> ApiResult<unum_proto::client::GalleryPage> {
    let page = crate::attachments::GalleryRequest::new(id, q).map_err(bad_request)?;
    Ok(Json(app.attachments.gallery_page(page).await?))
}

async fn file_detail(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<unum_proto::client::FileTransfer> {
    app.attachments
        .file_detail(id)
        .await?
        .map(Json)
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "no such file"))
}

async fn file_timeline(
    Extension(app): Extension<AppState>,
    _: Authed,
    axum::extract::Query(q): axum::extract::Query<unum_proto::client::FileTimelineQuery>,
) -> ApiResult<unum_proto::client::FileTimeline> {
    let page = crate::attachments::TimelineRequest::new(q).map_err(bad_request)?;
    Ok(Json(app.attachments.timeline_page(page).await?))
}
async fn file_retention(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(policy): Json<unum_proto::client::FileRetention>,
) -> Result<StatusCode, ApiError> {
    app.attachments.set_days(policy.days).await.map_err(bad_request)?;
    Ok(StatusCode::NO_CONTENT)
}
async fn keep_file(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(request): Json<unum_proto::client::FileKeep>,
) -> Result<StatusCode, ApiError> {
    app.attachments.keep(id, request.kept).await.map_err(bad_request)?;
    Ok(StatusCode::NO_CONTENT)
}
async fn remove_file(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    app.attachments.remove(id).await.map_err(bad_request)?;
    Ok(StatusCode::NO_CONTENT)
}

async fn list_skills(Extension(app): Extension<AppState>, _: Authed) -> ApiResult<Vec<SkillSummary>> {
    Ok(Json(app.skills.list().await?))
}

async fn get_skill(Extension(app): Extension<AppState>, _: Authed, Path(id): Path<Uuid>) -> ApiResult<Skill> {
    app.skills.get(id).await?.map(Json).ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "no such skill"))
}

async fn create_skill(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(req): Json<PutSkill>,
) -> ApiResult<Skill> {
    Ok(Json(app.skills.put(None, req, SkillSource::User).await.map_err(bad_request)?))
}

async fn update_skill(
    Extension(app): Extension<AppState>,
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
    Extension(app): Extension<AppState>,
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
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if app.skills.delete(id, None).await? {
        Ok(StatusCode::NO_CONTENT)
    } else {
        Err(ApiError::new(StatusCode::NOT_FOUND, "no such skill"))
    }
}

/// Body: the zip file itself. An existing skill with the same name is
/// replaced.
async fn import_skill(
    Extension(app): Extension<AppState>,
    _: Authed,
    body: axum::body::Bytes,
) -> ApiResult<Skill> {
    let mut req = crate::skills::import_zip(&body).map_err(bad_request)?;
    let existing = app.skills.by_name(&req.name).await?.map(|s| {
        req.revision = Some(s.summary.revision);
        s.summary.id
    });
    Ok(Json(app.skills.put(existing, req, SkillSource::User).await.map_err(bad_request)?))
}

async fn export_skill(
    Extension(app): Extension<AppState>,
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

async fn get_mcp_access(Extension(app): Extension<AppState>, _: Authed) -> ApiResult<McpAccessBody> {
    Ok(Json(McpAccessBody { access: app.store.mcp_access().await }))
}

async fn put_mcp_access(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(b): Json<McpAccessBody>,
) -> ApiResult<McpAccessBody> {
    app.store.set_mcp_access(b.access).await?;
    Ok(Json(b))
}

fn not_found_mcp() -> ApiError {
    ApiError::new(StatusCode::NOT_FOUND, "no such server")
}

async fn list_mcp(Extension(app): Extension<AppState>, _: Authed) -> ApiResult<Vec<McpServer>> {
    Ok(Json(app.mcp.list().await?))
}

async fn get_mcp(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<McpServer> {
    app.mcp.get(id).await?.map(Json).ok_or_else(not_found_mcp)
}

async fn create_mcp(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(req): Json<PutMcpServer>,
) -> ApiResult<McpServer> {
    Ok(Json(app.mcp.create(req, "user").await.map_err(bad_request)?))
}

async fn delete_mcp(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if app.mcp.delete(id).await? { Ok(StatusCode::NO_CONTENT) } else { Err(not_found_mcp()) }
}

async fn set_mcp_enabled(
    Extension(app): Extension<AppState>,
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
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(b): Json<TokenBody>,
) -> ApiResult<McpServer> {
    app.mcp.set_token(id, b.token.trim()).await.map_err(bad_request)?;
    app.mcp.get(id).await?.map(Json).ok_or_else(not_found_mcp)
}

async fn refresh_mcp(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<McpServer> {
    app.mcp.refresh_tools(id).await;
    app.mcp.get(id).await?.map(Json).ok_or_else(not_found_mcp)
}

/// Starts an OAuth sign-in. The redirect URI is derived from the address the
/// client used to reach this server.
async fn connect_mcp(
    Extension(app): Extension<AppState>,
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
    Extension(app): Extension<AppState>,
    axum::extract::Query(q): axum::extract::Query<unum_proto::vault::OAuthFinish>,
) -> Response {
    let Some(owner) = app.mcp.pending_owner(&q.state).await else {
        return StatusCode::BAD_REQUEST.into_response();
    };
    let app = app.for_owner(owner);
    if !app.is_active() {
        return StatusCode::FORBIDDEN.into_response();
    }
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
         <title>Unum</title><body style='font-family:system-ui;padding:2rem;background:#0b0b0b;color:#eee'>\
         <p>{message}</p><p>You can close this window.</p>\
         <script>try{{window.opener&&window.opener.postMessage({{type:'unum-oauth',status:'{status}'}},'*')}}catch(e){{}}\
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

async fn get_policy(Extension(app): Extension<AppState>, _: Authed) -> ApiResult<crate::policy::Policy> {
    Ok(Json(app.store.policy().await?))
}

/// Every permission the owner can set, including tools that are unavailable now.
async fn policy_tools(
    Extension(app): Extension<AppState>,
    _: Authed,
) -> ApiResult<Vec<unum_proto::policy::PolicyTool>> {
    Ok(Json(crate::policy::catalog::list(&app).await?))
}

async fn put_policy(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(policy): Json<crate::policy::Policy>,
) -> ApiResult<crate::policy::Policy> {
    let saved = app.store.set_policy(policy).await.map_err(bad_request)?;
    app.runtime.changed();
    Ok(Json(saved))
}

// ---------------------------------------------------------------------------
// Vault (metadata only; values go in and never come back)

async fn list_secrets(Extension(app): Extension<AppState>, _: Authed) -> ApiResult<Vec<SecretInfo>> {
    Ok(Json(app.vault.list().await?))
}

async fn create_secret(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(req): Json<PutSecret>,
) -> ApiResult<SecretInfo> {
    Ok(Json(app.vault.create(&req).await?))
}

// Check ownership and obvious conflicts before changing any capsule state.
// The Vault repeats the check while holding its own write lock.
async fn check_secret_edit(app: &AppState, id: Uuid, expected: Option<u64>) -> Result<(), ApiError> {
    let current = app.vault.listed(id).await?;
    if expected.is_some_and(|at| at != current.updated_at) {
        return Err(ApiError::new(StatusCode::CONFLICT, "credential changed; reload before editing"));
    }
    Ok(())
}

async fn replace_secret(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    axum::extract::Query(edit): axum::extract::Query<SecretEdit>,
    Json(req): Json<PutSecret>,
) -> ApiResult<SecretInfo> {
    check_secret_edit(&app, id, edit.expected_updated_at).await?;
    if req.fields.is_empty() {
        return Ok(Json(app.vault.update_hints(id, &req, edit.expected_updated_at).await?));
    }
    let guard = crate::runtime::access::begin_credential_edit(&app, id).await?;
    let result = app.vault.replace_checked(id, &req, edit.expected_updated_at).await;
    guard.finish(&app, result.is_ok(), false).await?;
    Ok(Json(result?))
}

async fn rename_secret(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    axum::extract::Query(edit): axum::extract::Query<SecretEdit>,
    Json(req): Json<RenameSecret>,
) -> ApiResult<SecretInfo> {
    let expected = edit
        .expected_updated_at
        .ok_or_else(|| ApiError::new(StatusCode::BAD_REQUEST, "expected_updated_at is required"))?;
    Ok(Json(app.vault.rename(id, &req.name, expected).await?))
}

async fn delete_secret(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    axum::extract::Query(edit): axum::extract::Query<SecretEdit>,
) -> Result<StatusCode, ApiError> {
    check_secret_edit(&app, id, edit.expected_updated_at).await?;
    let guard = crate::runtime::access::begin_credential_edit(&app, id).await?;
    let result = app.vault.delete_checked(id, edit.expected_updated_at).await;
    guard.finish(&app, result.is_ok(), true).await?;
    result?;
    Ok(StatusCode::NO_CONTENT)
}

/// Current bindings, not request history (which may contain sensitive URLs).
async fn secret_usage(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<Vec<SecretUsage>> {
    app.vault.listed(id).await?;
    let mut usage = Vec::new();
    for name in app.runtime.capsule_names().await? {
        let access = crate::runtime::access::load(&app, &name).await?;
        if access.credentials.values().any(|c| c.id == Some(id)) {
            usage.push(SecretUsage::Capsule(name));
        }
    }
    for server in app.mcp.list().await? {
        if server.secret_id == Some(id) {
            usage.push(SecretUsage::Mcp(if server.title.is_empty() { server.name } else { server.title }));
        }
    }
    for provider in app.store.llm().await?.providers {
        if provider.credential == Some(id) {
            usage.push(SecretUsage::Provider(provider.name));
        }
    }
    Ok(Json(usage))
}

// ---------------------------------------------------------------------------
// Conversations

use unum_proto::browser::{BrowserTab, NewProfile, ProfileInfo, ResetProfile, Screenshot, UpdateProfile};
async fn update_browser_profile(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(body): Json<UpdateProfile>,
) -> Result<StatusCode, ApiError> {
    app.browsers.update_profile(id, &body).await?;
    // Capsules that refresh with this profile show its name.
    app.runtime.changed();
    Ok(StatusCode::NO_CONTENT)
}
async fn unlink_browser_login(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path((profile, id)): Path<(Uuid, Uuid)>,
) -> Result<StatusCode, ApiError> {
    app.browsers.unlink_login(profile, id).await?;
    Ok(StatusCode::NO_CONTENT)
}
async fn reset_browser_profile(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(body): Json<ResetProfile>,
) -> Result<StatusCode, ApiError> {
    tokio::spawn(async move { app.browsers.reset_profile(id, body.unlink).await })
        .await
        .map_err(|_| ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "profile reset failed"))??;
    Ok(StatusCode::NO_CONTENT)
}
async fn remove_browser_profile(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    tokio::spawn(async move {
        app.browsers.remove_profile(id).await?;
        // Stops refreshes and sign-in viewers approved for it.
        app.runtime.changed();
        Ok::<_, ApiError>(())
    })
    .await
    .map_err(|_| ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "profile removal failed"))??;
    Ok(StatusCode::NO_CONTENT)
}
async fn browser_profiles(Extension(app): Extension<AppState>, _: Authed) -> ApiResult<Vec<ProfileInfo>> {
    Ok(Json(app.browsers.profile_settings(&app.vault).await?))
}
async fn add_browser_profile(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(body): Json<NewProfile>,
) -> ApiResult<ProfileInfo> {
    Ok(Json(app.browsers.add_profile(body).await?))
}
async fn browser_tabs(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<Vec<BrowserTab>> {
    Ok(Json(app.browsers.tabs(id).await))
}
async fn browser_preview(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path((id, tab)): Path<(Uuid, Uuid)>,
) -> Result<Response, ApiError> {
    let shot: Screenshot = app
        .browsers
        .by_id(id, tab)?
        .preview()
        .await
        .map_err(|_| ApiError::new(StatusCode::CONFLICT, "protected page"))?;
    Ok(([("cache-control", "private, no-store")], Json(shot)).into_response())
}
async fn take_browser(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path((id, tab)): Path<(Uuid, Uuid)>,
) -> Result<StatusCode, ApiError> {
    let conv =
        app.conversations.current(id).ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "not open"))?;
    app.browsers.take(conv, tab).await?;
    Ok(StatusCode::NO_CONTENT)
}
async fn reset_browser(Extension(app): Extension<AppState>, _: Authed) -> Result<StatusCode, ApiError> {
    // A disconnected client must not interrupt disposal or the final deletion.
    tokio::spawn(async move { app.browsers.reset().await })
        .await
        .map_err(|_| ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "browser reset failed"))??;
    Ok(StatusCode::NO_CONTENT)
}

async fn viewer(
    Extension(app): Extension<AppState>,
    Authed(device): Authed,
    Path((id, request)): Path<(Uuid, Uuid)>,
    Json(packet): Json<unum_proto::browser::ViewerPacket>,
) -> ApiResult<unum_proto::browser::ViewerReply> {
    let conv = app
        .conversations
        .current(id)
        .filter(|c| c.browser_pending(request))
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "browser request ended"))?;
    let reply = app
        .browsers
        .controller(&conv, request)
        .await?
        .viewer(device.id, packet)
        .await
        .map_err(|e| ApiError::new(StatusCode::CONFLICT, e))?;
    if reply.returned {
        conv.browser_returned(request)?;
        conv.persist_logged().await;
    }
    Ok(Json(reply))
}

/// Relays sealed frames and input. The server process outside browser-hub
/// never holds the key. Closing the socket keeps the page paused for the user.
async fn browser_ws(
    Extension(app): Extension<AppState>,
    Authed(device): Authed,
    Path((id, request)): Path<(Uuid, Uuid)>,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    let conv = app
        .conversations
        .current(id)
        .filter(|c| c.browser_pending(request))
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "browser request ended"))?;
    let browser = app.browsers.controller(&conv, request).await?;
    let guard = app.clone();
    Ok(ws.max_message_size(32 * 1024).on_upgrade(move |socket| {
        guarded(guard, device.id, async move {
            let (mut sink, mut source) = socket.split();
            let (input, commands) = mpsc::channel(64);
            let (out, mut events) = mpsc::channel::<Vec<u8>>(4);
            let receive = async move {
                while let Some(Ok(message)) = source.next().await {
                    match message {
                        Message::Binary(data) => {
                            if input.send(data.to_vec()).await.is_err() {
                                break;
                            }
                        }
                        Message::Close(_) => break,
                        _ => {}
                    }
                }
            };
            let send = async {
                while let Some(data) = events.recv().await {
                    if sink.send(Message::Binary(data.into())).await.is_err() {
                        break;
                    }
                }
            };
            // Dropping `input` ends the stream, which then releases the screencast.
            let run = async {
                let result = browser.stream(device.id, commands, out).await;
                if matches!(result, Ok(true)) && conv.browser_returned(request).is_ok() {
                    conv.persist_logged().await;
                }
                result
            };
            // A replacement can revoke a quiet viewer without another input packet.
            let (finished, done) = tokio::sync::oneshot::channel();
            let read = async {
                tokio::select! {
                    _ = receive_until(receive, &conv, request) => (),
                    _ = done => (),
                }
            };
            let run = async {
                let result = run.await;
                let _ = finished.send(());
                result
            };
            let ((), (), result) = tokio::join!(read, send, run);
            // Codes tell the app whether to reconnect. Reasons stay generic.
            let code = match result {
                Ok(true) => 4000,
                _ if !conv.browser_pending(request) => 4001,
                Err(e) if e.to_string().contains("another device") || e.to_string().contains("elsewhere") => {
                    4002
                }
                _ => 4003,
            };
            let frame = axum::extract::ws::CloseFrame { code, reason: "".into() };
            let _ = sink.send(Message::Close(Some(frame))).await;
        })
    }))
}

/// Stops taking input once the request is answered elsewhere.
async fn receive_until(receive: impl Future<Output = ()>, conv: &Conversation, request: Uuid) {
    tokio::pin!(receive);
    loop {
        tokio::select! {
            _ = &mut receive => return,
            _ = tokio::time::sleep(Duration::from_secs(1)) => {
                if !conv.browser_pending(request) { return; }
            }
        }
    }
}

async fn list_conversations(
    Extension(app): Extension<AppState>,
    _: Authed,
) -> ApiResult<Vec<ConversationSummary>> {
    Ok(Json(app.conversations.list().await?))
}

async fn conversation_page(
    Extension(app): Extension<AppState>,
    _: Authed,
    axum::extract::Query(query): axum::extract::Query<ConversationPageQuery>,
) -> ApiResult<ConversationPage> {
    let page = chat::PageRequest::try_from(query).map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e))?;
    Ok(Json(app.conversations.page(page).await?))
}

async fn transcript_page(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    axum::extract::Query(query): axum::extract::Query<unum_proto::client::TranscriptQuery>,
) -> ApiResult<unum_proto::client::TranscriptPage> {
    let limit = query.limit.unwrap_or(50);
    if !(1..=200).contains(&limit) || query.before == 0 {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "invalid transcript window"));
    }
    let mut page = app
        .conversations
        .transcript_window(
            id,
            false,
            Some(query.before),
            limit,
            chat::Window::page(query.bounded_items, query.lazy_tools),
        )
        .await?
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "no such page"))?;
    app.attachments.mark_removed(id, &mut page.items).await?;
    CompactChat::default().compact_items(&mut page.items);
    Ok(Json(page))
}

async fn conversation_summary(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<ConversationSummary> {
    app.conversations
        .summary(id)
        .await?
        .map(Json)
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "no such conversation"))
}

async fn list_archived(
    Extension(app): Extension<AppState>,
    _: Authed,
    axum::extract::Query(query): axum::extract::Query<unum_proto::client::ArchiveQuery>,
) -> ApiResult<ArchiveList> {
    let page =
        chat::ArchiveRequest::try_from(query).map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e))?;
    Ok(Json(app.conversations.archive_page(page).await?))
}

async fn archive_count(
    Extension(app): Extension<AppState>,
    _: Authed,
    axum::extract::Query(query): axum::extract::Query<unum_proto::client::ArchiveCountQuery>,
) -> ApiResult<i64> {
    match (query.project, query.days) {
        (Some(project), None) => Ok(Json(app.conversations.project_archive_count(project).await?)),
        (None, Some(days @ (7 | 30 | 90 | 180 | 365))) => Ok(Json(app.conversations.due_count(days).await?)),
        _ => Err(ApiError::new(StatusCode::BAD_REQUEST, "expected project or retention days")),
    }
}

async fn archived_items(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    axum::extract::Query(query): axum::extract::Query<unum_proto::client::ArchiveTranscriptQuery>,
) -> ApiResult<unum_proto::client::TranscriptPage> {
    let limit = query.limit.unwrap_or(50);
    if !(1..=200).contains(&limit) || query.before == Some(0) {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "invalid transcript window"));
    }
    let mut page = app
        .conversations
        .transcript_window(
            id,
            true,
            query.before,
            limit,
            chat::Window::page(query.bounded_items, query.lazy_tools),
        )
        .await?
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "no such archived conversation"))?;
    app.attachments.mark_removed(id, &mut page.items).await?;
    Ok(Json(page))
}

async fn archive_conversation(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if !app.conversations.archive(id).await.map_err(|e| ApiError::new(StatusCode::CONFLICT, e))? {
        return Err(ApiError::new(StatusCode::NOT_FOUND, "no such conversation"));
    }
    app.browsers.close(id).await;
    let _ = app.archives().send(());
    Ok(StatusCode::NO_CONTENT)
}

async fn restore_conversation(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if !app.conversations.restore(id).await.map_err(|e| ApiError::new(StatusCode::CONFLICT, e))? {
        return Err(ApiError::new(StatusCode::NOT_FOUND, "no such archived conversation"));
    }
    let _ = app.archives().send(());
    Ok(StatusCode::NO_CONTENT)
}

async fn set_retention(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(req): Json<PutArchiveRetention>,
) -> Result<StatusCode, ApiError> {
    app.conversations
        .set_archive_days(req.days, req.max_deletions)
        .await
        .map_err(|e| ApiError::new(StatusCode::CONFLICT, e))?;
    let _ = app.archives().send(());
    Ok(StatusCode::NO_CONTENT)
}

async fn branch_conversation(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(req): Json<unum_proto::client::BranchRequest>,
) -> ApiResult<ConversationSummary> {
    let source = app
        .conversations
        .get(id)
        .await?
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "Unknown conversation"))?;
    // Legacy clients promise a separate chat in their confirmation dialog.
    if req.regenerate {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "Update Unum to regenerate in place"));
    }
    let fork = app.conversations.branch(&source, &req, &app.attachments).await.map_err(branch_error)?;
    Ok(Json(fork.summary()))
}

fn branch_error(err: anyhow::Error) -> ApiError {
    if err.is::<chat::InvalidBranch>() {
        ApiError::new(StatusCode::BAD_REQUEST, err)
    } else {
        ApiError::from(err)
    }
}

async fn regenerate_conversation(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
    Path(id): Path<Uuid>,
    Json(req): Json<unum_proto::client::BranchRequest>,
) -> ApiResult<ConversationSummary> {
    let source = app
        .conversations
        .get(id)
        .await?
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "Unknown conversation"))?;
    // A disconnected HTTP client must not cancel a rewrite between swapping
    // the live state, committing it, and starting the turn.
    tokio::spawn(async move { regenerate(app, session.id, source, req).await })
        .await
        .map_err(anyhow::Error::from)?
}

async fn regenerate(
    app: AppState,
    session: Uuid,
    source: Arc<Conversation>,
    req: unum_proto::client::BranchRequest,
) -> ApiResult<ConversationSummary> {
    let id = source.id;
    let plan = app.conversations.regeneration(&source, &req, &app.attachments).await.map_err(branch_error)?;
    let selection = plan.route().map(|m| ModelSelection::Pinned {
        agent_id: m.agent_id,
        provider: m.provider,
        model: m.model,
        context_window: m.context_window,
        effort: m.effort,
    });
    let (llm, model) = resolve_model(&app, Some(&source), selection).await.map_err(anyhow::Error::msg)?;
    let mut deps = turn_deps(&app, &source, llm(id), model.agent_id).await?;
    deps.session = Some(session);
    plan.start(model).await?;
    let summary = source.summary();
    tokio::spawn(async move {
        let _ = chat::execute_turn(source, deps, None, None).await;
    });
    Ok(Json(summary))
}

async fn delete_conversation(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if app.conversations.delete(id).await? {
        let _ = app.archives().send(());
        app.browsers.close(id).await;
        Ok(StatusCode::NO_CONTENT)
    } else {
        Err(ApiError::new(StatusCode::NOT_FOUND, "no such conversation"))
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
