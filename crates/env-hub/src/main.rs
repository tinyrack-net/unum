//! Registers user-operated envd connections.

mod conn;
mod registry;
mod runtime;

use std::{net::SocketAddr, path::PathBuf, sync::Arc, time::Duration};

use agent_proto::{
    AccessMode, Capability,
    envd::{EnvdToHub, ExecRequest, Op, OpResult},
    hub::{CreateEnvRequest, CreateEnvResponse, EnvInfo, EnvState, ErrorBody, ProviderKind},
};
use anyhow::{Result, bail};
use axum::{
    Json, Router,
    extract::{
        Path, Query, State,
        ws::{Message, WebSocket, WebSocketUpgrade},
    },
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use clap::Parser;
use futures::{SinkExt, StreamExt};
use serde::Deserialize;
use tokio::sync::mpsc;
use tracing::{info, warn};

use crate::{
    conn::Conns,
    registry::{EnvRecord, Registry},
};

#[derive(Debug, Parser)]
#[command(version, about = "AGENT execution environment hub")]
struct Args {
    #[arg(long, env = "HUB_LISTEN", default_value = "0.0.0.0:7100")]
    listen: SocketAddr,
    #[arg(long, env = "HUB_DATA_DIR", default_value = "./data/env-hub")]
    data_dir: PathBuf,
    #[arg(long, env = "HUB_DATABASE_URL", hide_env_values = true)]
    database_url: Option<String>,
    /// Bearer token core uses for the control API.
    #[arg(long, env = "HUB_API_TOKEN", hide_env_values = true)]
    api_token: String,
    /// Pair a deployment-provided envd once, never re-add it after unlinking.
    #[arg(long, env = "HUB_INITIAL_TOKEN", hide_env_values = true)]
    initial_token: Option<String>,
}

struct App {
    args: Args,
    registry: Registry,
    conns: Conns,
    pairing: tokio::sync::Mutex<()>,
}

type AppState = Arc<App>;

impl App {
    fn info(&self, rec: &EnvRecord) -> EnvInfo {
        let conn = self.conns.get(&rec.name);
        let state = if conn.is_some() {
            EnvState::Connected
        } else if self.conns.ever_connected(&rec.name) {
            EnvState::Disconnected
        } else {
            EnvState::Starting
        };
        let capabilities = conn.as_ref().map(|c| c.hello.capabilities.clone()).unwrap_or_default();
        EnvInfo {
            enabled: rec.enabled,
            name: rec.name.clone(),
            provider: rec.provider,
            state,
            mode: conn.as_ref().map(|c| c.hello.mode).unwrap_or(AccessMode::ReadWrite),
            capabilities,
            roots: conn.as_ref().map(|c| c.hello.roots.clone()).unwrap_or_default(),
            os: conn.as_ref().map(|c| c.hello.os.clone()),
            hostname: conn.as_ref().map(|c| c.hello.hostname.clone()),
        }
    }

    async fn record(&self, name: &str) -> Result<EnvRecord, ApiError> {
        self.registry
            .get(name)
            .await?
            .ok_or_else(|| ApiError::not_found(format!("environment {name} not found")))
    }
}

fn main() -> Result<()> {
    #[cfg(windows)]
    {
        // sandboxrs launches a copy of this executable for its AppContainer probe.
        if std::env::current_exe()?.file_name().is_some_and(|f| f == "sandboxrs-probe-helper.exe") {
            return Ok(());
        }
        // Probe before starting any threads: the library mutates the environment.
        let _ = sandboxrs_windows::Sandbox::probe();
    }
    serve()
}

#[tokio::main]
async fn serve() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env().unwrap_or_else(|_| "env_hub=info".into()),
        )
        .init();
    let args = Args::parse();
    let registry = Registry::load(&args.data_dir, args.database_url.as_deref()).await?;

    if let Some(token) = args.initial_token.as_deref().filter(|s| !s.is_empty()) {
        registry.seed(token).await?;
    }
    let app = Arc::new(App { args, registry, conns: Conns::default(), pairing: tokio::sync::Mutex::new(()) });

    let router = Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .route("/runtime/execute", post(runtime::execute))
        .route("/runtime/live", get(runtime::live))
        .route("/envs", get(list_envs).post(create_env))
        .route("/envs/{name}", get(get_env).delete(delete_env))
        .route("/envs/{name}/enabled", axum::routing::put(set_enabled))
        .route("/envs/{name}/ops", post(run_op))
        .route(agent_proto::envd::ENVD_PATH, get(envd_connect))
        .with_state(app.clone());

    let listener = tokio::net::TcpListener::bind(app.args.listen).await?;
    info!(addr = %app.args.listen, "env-hub listening");
    axum::serve(listener, router).await?;
    Ok(())
}

// ---------------------------------------------------------------------------
// Control API

struct ApiError(StatusCode, String);

impl ApiError {
    fn not_found(msg: String) -> Self {
        Self(StatusCode::NOT_FOUND, msg)
    }
    fn bad_request(msg: impl ToString) -> Self {
        Self(StatusCode::BAD_REQUEST, msg.to_string())
    }
}

impl From<anyhow::Error> for ApiError {
    fn from(e: anyhow::Error) -> Self {
        Self(StatusCode::INTERNAL_SERVER_ERROR, format!("{e:#}"))
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.0, Json(ErrorBody { error: self.1 })).into_response()
    }
}

fn authorize(app: &App, headers: &HeaderMap) -> Result<(), ApiError> {
    let expected = format!("Bearer {}", app.args.api_token);
    match headers.get("authorization").and_then(|v| v.to_str().ok()) {
        Some(v) if v == expected => Ok(()),
        _ => Err(ApiError(StatusCode::UNAUTHORIZED, "unauthorized".into())),
    }
}

async fn list_envs(State(app): State<AppState>, headers: HeaderMap) -> Result<Json<Vec<EnvInfo>>, ApiError> {
    authorize(&app, &headers)?;
    Ok(Json(app.registry.list().await?.iter().map(|r| app.info(r)).collect()))
}

async fn get_env(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(name): Path<String>,
) -> Result<Json<EnvInfo>, ApiError> {
    authorize(&app, &headers)?;
    let rec = app.record(&name).await?;
    Ok(Json(app.info(&rec)))
}

async fn create_env(
    State(app): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<CreateEnvRequest>,
) -> Result<Json<CreateEnvResponse>, ApiError> {
    authorize(&app, &headers)?;
    registry::validate_name(&req.name).map_err(ApiError::bad_request)?;
    let token = registry::new_token();
    if req.provider != ProviderKind::Node {
        return Err(ApiError::bad_request("only external envd pairing is supported"));
    }
    let rec = EnvRecord { enabled: true, name: req.name, provider: ProviderKind::Node, token: token.clone() };
    app.registry.insert(rec.clone()).await.map_err(ApiError::bad_request)?;
    Ok(Json(CreateEnvResponse { env: app.info(&rec), pairing_token: Some(token) }))
}

async fn set_enabled(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(name): Path<String>,
    Json(body): Json<agent_proto::hub::EnvEnabled>,
) -> Result<Json<EnvInfo>, ApiError> {
    authorize(&app, &headers)?;
    let _guard = app.pairing.lock().await;
    let mut rec = app.record(&name).await?;
    rec.enabled = body.enabled;
    app.registry.update(&rec).await?;
    Ok(Json(app.info(&rec)))
}

async fn delete_env(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(name): Path<String>,
) -> Result<StatusCode, ApiError> {
    authorize(&app, &headers)?;
    let _guard = app.pairing.lock().await;
    app.record(&name).await?;
    app.registry.remove(&name).await?;
    app.conns.forget(&name);
    Ok(StatusCode::NO_CONTENT)
}

async fn run_op(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(name): Path<String>,
    Json(op): Json<Op>,
) -> Result<Json<OpResult>, ApiError> {
    authorize(&app, &headers)?;
    let rec = app.record(&name).await?;
    let disabled = || ApiError(StatusCode::FORBIDDEN, format!("environment {name} is disabled"));
    if !rec.enabled {
        return Err(disabled());
    }
    let conn = match app.conns.get(&name) {
        Some(c) => c,
        None => app.conns.wait_connected(&name, Duration::from_secs(15)).await.ok_or_else(|| {
            ApiError(
                StatusCode::SERVICE_UNAVAILABLE,
                format!("environment {name} is not connected; check its status or repair it"),
            )
        })?,
    };
    // Waiting for a connection may outlive a disable or a re-pairing.
    let current = app.record(&name).await?;
    if !current.enabled || current.token != rec.token {
        return Err(disabled());
    }
    let required = match &op {
        Op::Exec(_) => Some(Capability::Exec),
        Op::WriteFile { .. } => Some(Capability::FsWrite),
        Op::ReadFile { .. } | Op::ListDir { .. } | Op::Stat { .. } => Some(Capability::FsRead),
        Op::Status => None,
    };
    if let Some(cap) = required
        && !conn.hello.capabilities.contains(&cap)
    {
        return Err(ApiError(
            StatusCode::FORBIDDEN,
            format!("environment {} does not allow {cap:?} (mode {:?})", rec.name, conn.hello.mode),
        ));
    }
    let timeout = match &op {
        Op::Exec(e) => {
            e.timeout_sec.unwrap_or(ExecRequest::DEFAULT_TIMEOUT_SEC).min(ExecRequest::MAX_TIMEOUT_SEC) + 15
        }
        _ => 30,
    };
    Ok(Json(conn.call(op, Duration::from_secs(timeout)).await?))
}

// ---------------------------------------------------------------------------
// envd endpoint

#[derive(Deserialize)]
struct ConnectQuery {
    name: String,
}

async fn envd_connect(
    State(app): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<ConnectQuery>,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    let rec = app.record(&q.name).await?;
    let expected = format!("Bearer {}", rec.token);
    if headers.get("authorization").and_then(|v| v.to_str().ok()) != Some(expected.as_str()) {
        return Err(ApiError(StatusCode::UNAUTHORIZED, "invalid environment token".into()));
    }
    Ok(ws.on_upgrade(move |socket| async move {
        if let Err(e) = envd_session(app, rec, socket).await {
            warn!("envd session ended: {e:#}");
        }
    }))
}

async fn envd_session(app: AppState, rec: EnvRecord, socket: WebSocket) -> Result<()> {
    let (mut sink, mut stream) = socket.split();
    let hello = match stream.next().await {
        Some(Ok(Message::Text(t))) => match serde_json::from_str::<EnvdToHub>(&t)? {
            EnvdToHub::Hello(h) => h,
            _ => bail!("expected hello"),
        },
        _ => bail!("connection closed before hello"),
    };
    if hello.env_name != rec.name {
        bail!("envd announced {} but authenticated as {}", hello.env_name, rec.name);
    }
    info!(env = %rec.name, mode = ?hello.mode, os = %hello.os, "envd connected");

    let (tx, mut rx) = mpsc::channel(64);
    let conn = {
        let _guard = app.pairing.lock().await;
        if !app.registry.get(&rec.name).await?.is_some_and(|r| r.token == rec.token) {
            bail!("pairing removed");
        }
        app.conns.register(&rec.name, hello, tx)
    };
    let writer = tokio::spawn(async move {
        while let Some(msg) = rx.recv().await {
            let text = serde_json::to_string(&msg)?;
            sink.send(Message::Text(text.into())).await?;
        }
        anyhow::Ok(())
    });

    while let Some(msg) = stream.next().await {
        let text = match msg {
            Ok(Message::Text(t)) => t,
            Ok(Message::Close(_)) | Err(_) => break,
            Ok(_) => continue,
        };
        match serde_json::from_str::<EnvdToHub>(&text) {
            Ok(EnvdToHub::Response { id, result }) => conn.complete(id, result),
            Ok(EnvdToHub::Hello(_)) => warn!(env = %rec.name, "duplicate hello"),
            Err(e) => warn!(env = %rec.name, "bad frame: {e}"),
        }
    }
    writer.abort();
    app.conns.unregister(&rec.name, conn.generation);
    info!(env = %rec.name, "envd disconnected");
    Ok(())
}
