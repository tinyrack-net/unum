//! browser-hub: drives stateless browsers for the agent.
//!
//! * Each session is a fresh Chromium container started by env-hub (the only
//!   component with the Docker socket). Nothing is kept in it.
//! * Sign-in state is per site (registrable domain) and sealed in the vault:
//!   it is loaded the moment the browser first requests a page of that site
//!   (the request waits for it) and saved back after every action.
//! * The agent sees pages as text and numbered elements. Password fields,
//!   fields the vault filled and every value typed from the vault are masked
//!   in everything returned.
//! * Sign-in: the vault returns the values for a secret only for a page of
//!   the secret's own origin; this service types them into the page and
//!   forgets them except for masking.
//!
//! Only core calls this service (bearer token).

mod session;

use std::{collections::HashMap, net::SocketAddr, sync::Arc, time::Duration};

use agent_proto::browser::{Action, LoginForm, LoginRequest, PageView, Screenshot, SessionInfo};
use anyhow::Result;
use axum::{
    Json, Router,
    extract::{Path, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use clap::Parser;
use subtle::ConstantTimeEq;
use tokio::sync::Mutex;
use tracing::{info, warn};
use uuid::Uuid;

use crate::session::{Services, Session};

#[derive(Debug, Parser)]
#[command(version, about = "AGENT browser hub")]
struct Args {
    #[arg(long, env = "BROWSER_HUB_LISTEN", default_value = "0.0.0.0:7300")]
    listen: SocketAddr,
    /// Token core uses.
    #[arg(long, env = "BROWSER_HUB_TOKEN", hide_env_values = true)]
    api_token: String,
    #[arg(long, env = "HUB_URL", default_value = "http://env-hub:7100")]
    hub_url: String,
    /// Token for env-hub's browser endpoints.
    #[arg(long, env = "HUB_BROWSER_TOKEN", hide_env_values = true)]
    hub_token: String,
    #[arg(long, env = "VAULT_URL", default_value = "http://vault:7200")]
    vault_url: String,
    /// Token for the vault's browser endpoints.
    #[arg(long, env = "VAULT_BROWSER_TOKEN", hide_env_values = true)]
    vault_token: String,
    /// Sessions unused this long are closed (state is saved first).
    #[arg(long, env = "BROWSER_IDLE_SECS", default_value_t = 600)]
    idle_secs: u64,
}

struct App {
    token: String,
    services: Arc<Services>,
    sessions: Mutex<HashMap<Uuid, Arc<Session>>>,
}

type AppState = Arc<App>;

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "browser_hub=info".into()),
        )
        .init();
    let args = Args::parse();
    let app = Arc::new(App {
        token: args.api_token.clone(),
        services: Arc::new(Services::new(&args.hub_url, &args.hub_token, &args.vault_url, &args.vault_token)),
        sessions: Mutex::default(),
    });
    tokio::spawn(reaper(app.clone(), Duration::from_secs(args.idle_secs)));
    let router = Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .route("/sessions", post(open))
        .route("/presets", post(open_preset))
        .route("/presets/{id}", post(preset_step))
        .route("/presets/{id}/transfer", post(preset_transfer))
        .route("/sessions/{id}", axum::routing::delete(close))
        .route("/sessions/{id}/handoff", post(handoff))
        .route("/sessions/{id}/viewer/{device}", post(viewer))
        .route("/sessions/{id}/act", post(act))
        .route("/sessions/{id}/screenshot", post(screenshot))
        .route("/sessions/{id}/login_form", get(login_form))
        .route("/sessions/{id}/login", post(login))
        .with_state(app);
    let listener = tokio::net::TcpListener::bind(args.listen).await?;
    info!(addr = %args.listen, "browser-hub listening");
    axum::serve(listener, router).await?;
    Ok(())
}

async fn reaper(app: AppState, idle: Duration) {
    let mut tick = tokio::time::interval(Duration::from_secs(30));
    loop {
        tick.tick().await;
        let stale: Vec<Arc<Session>> = {
            let mut s = app.sessions.lock().await;
            let ids: Vec<Uuid> = s.iter().filter(|(_, v)| v.idle_for() > idle).map(|(k, _)| *k).collect();
            ids.into_iter().filter_map(|id| s.remove(&id)).collect()
        };
        for s in stale {
            info!(id = %s.id, "closing idle browser");
            s.close().await;
        }
    }
}

// ---------------------------------------------------------------------------

struct ApiError(StatusCode, String);

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.0, Json(serde_json::json!({"error": self.1}))).into_response()
    }
}

impl From<anyhow::Error> for ApiError {
    fn from(e: anyhow::Error) -> Self {
        Self(StatusCode::BAD_REQUEST, format!("{e:#}"))
    }
}

fn authorize(app: &App, headers: &HeaderMap) -> Result<(), ApiError> {
    let given = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .unwrap_or("");
    if !given.is_empty() && bool::from(given.as_bytes().ct_eq(app.token.as_bytes())) {
        Ok(())
    } else {
        Err(ApiError(StatusCode::UNAUTHORIZED, "unauthorized".into()))
    }
}

async fn session(app: &App, id: Uuid) -> Result<Arc<Session>, ApiError> {
    let s = lookup(app, id).await?;
    if s.is_preset() {
        return Err(ApiError(StatusCode::FORBIDDEN, "isolated session".into()));
    }
    Ok(s)
}
async fn lookup(app: &App, id: Uuid) -> Result<Arc<Session>, ApiError> {
    app.sessions
        .lock()
        .await
        .get(&id)
        .cloned()
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "no such browser session".into()))
}

async fn open(State(app): State<AppState>, headers: HeaderMap) -> Result<Json<SessionInfo>, ApiError> {
    authorize(&app, &headers)?;
    let s = Session::open(app.services.clone()).await.map_err(|e| {
        warn!("could not open a browser: {e:#}");
        ApiError(StatusCode::SERVICE_UNAVAILABLE, format!("could not start a browser: {e:#}"))
    })?;
    let id = s.id;
    app.sessions.lock().await.insert(id, Arc::new(s));
    Ok(Json(SessionInfo { id }))
}

async fn open_preset(
    State(app): State<AppState>,
    headers: HeaderMap,
    Json(grant): Json<agent_proto::runtime::BrowserGrant>,
) -> Result<Json<SessionInfo>, ApiError> {
    authorize(&app, &headers)?;
    let s = Session::preset(app.services.clone(), grant).await?;
    let id = s.id;
    app.sessions.lock().await.insert(id, Arc::new(s));
    Ok(Json(SessionInfo { id }))
}
async fn preset_step(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<Uuid>,
    Json(step): Json<agent_proto::runtime::BrowserStep>,
) -> Result<Json<serde_json::Value>, ApiError> {
    authorize(&app, &headers)?;
    let s = lookup(&app, id).await?;
    Ok(Json(s.step(step).await?))
}
async fn preset_transfer(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<Uuid>,
    Json(action): Json<agent_proto::runtime::PresetAction>,
) -> Result<Json<serde_json::Value>, ApiError> {
    authorize(&app, &headers)?;
    Ok(Json(lookup(&app, id).await?.transfer(action).await?))
}
async fn close(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    authorize(&app, &headers)?;
    let s = app.sessions.lock().await.remove(&id);
    if let Some(s) = s {
        s.close().await;
    }
    Ok(StatusCode::NO_CONTENT)
}

use agent_proto::browser::{Handoff, ViewerPacket, ViewerReply};

async fn handoff(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<Uuid>,
) -> Result<Json<Handoff>, ApiError> {
    authorize(&app, &headers)?;
    Ok(Json(lookup(&app, id).await?.handoff().await?))
}

async fn viewer(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path((id, device)): Path<(Uuid, Uuid)>,
    Json(packet): Json<ViewerPacket>,
) -> Result<Json<ViewerReply>, ApiError> {
    authorize(&app, &headers)?;
    Ok(Json(lookup(&app, id).await?.viewer(device, packet).await?))
}

async fn act(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<Uuid>,
    Json(action): Json<Action>,
) -> Result<Json<PageView>, ApiError> {
    authorize(&app, &headers)?;
    Ok(Json(session(&app, id).await?.act(action).await?))
}

async fn screenshot(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<Uuid>,
) -> Result<Json<Screenshot>, ApiError> {
    authorize(&app, &headers)?;
    Ok(Json(session(&app, id).await?.screenshot().await?))
}

async fn login_form(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<Uuid>,
) -> Result<Json<LoginForm>, ApiError> {
    authorize(&app, &headers)?;
    Ok(Json(session(&app, id).await?.login_form().await?))
}

async fn login(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<Uuid>,
    Json(req): Json<LoginRequest>,
) -> Result<Json<PageView>, ApiError> {
    authorize(&app, &headers)?;
    Ok(Json(session(&app, id).await?.login(req.secret, req.sealed_code).await?))
}
