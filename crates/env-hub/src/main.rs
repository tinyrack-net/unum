//! env-hub: owns the lifecycle of every execution environment.
//!
//! * Control API for core (bearer token): create, list, operate, snapshot,
//!   repair and destroy environments.
//! * envd endpoint: every environment's envd dials in here.
//! * Watchdog: health-checks connected environments and walks the recovery
//!   ladder for Docker environments that stay down.
//!
//! env-hub is the only component with access to the Docker socket.

mod browsers;
mod conn;
mod provider;
mod registry;
mod runtime;

use std::{
    collections::HashSet,
    net::SocketAddr,
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};

use agent_proto::{
    AccessMode, Capability,
    envd::{EnvdToHub, ExecRequest, Op, OpResult},
    hub::{
        CreateEnvRequest, CreateEnvResponse, EnvInfo, EnvState, ErrorBody, ProviderKind, RepairLevel,
        RepairRequest, SnapshotRequest,
    },
};
use anyhow::{Context, Result, anyhow, bail};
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
use tracing::{error, info, warn};

use crate::{
    conn::Conns,
    provider::{DockerProvider, NodeProvider, Provider},
    registry::{EnvRecord, Registry},
};

#[derive(Debug, Parser)]
#[command(version, about = "AGENT execution environment hub")]
struct Args {
    #[arg(long, env = "HUB_LISTEN", default_value = "0.0.0.0:7100")]
    listen: SocketAddr,
    #[arg(long, env = "HUB_DATA_DIR", default_value = "./data/env-hub")]
    data_dir: PathBuf,
    /// Bearer token core uses for the control API.
    #[arg(long, env = "HUB_API_TOKEN", hide_env_values = true)]
    api_token: String,
    /// Default sandbox image.
    #[arg(long, env = "HUB_SANDBOX_IMAGE", default_value = "agent-sandbox:dev")]
    sandbox_image: String,
    /// Default OCI runtime for sandboxes (`runc` or `runsc`).
    #[arg(long, env = "HUB_DEFAULT_RUNTIME", default_value = "runc")]
    default_runtime: String,
    /// Docker network sandboxes join. Must not reach internal services.
    #[arg(long, env = "HUB_SANDBOX_NETWORK", default_value = "agent-sandbox")]
    sandbox_network: String,
    /// URL sandboxes use to dial home to this hub.
    #[arg(long, env = "HUB_ENVD_URL", default_value = "ws://env-hub:7100")]
    envd_url: String,
    /// Prefix of every container, volume, network, image and label this hub
    /// creates, so several stacks can share one Docker host (tests).
    #[arg(long, env = "HUB_PREFIX", default_value = "agent")]
    prefix: String,
    /// Token browser-hub uses; it can only start and stop browsers.
    #[arg(long, env = "HUB_BROWSER_TOKEN", hide_env_values = true)]
    browser_token: Option<String>,
    #[arg(long, env = "HUB_BROWSER_IMAGE", default_value = "agent-browser:dev")]
    browser_image: String,
    /// Container name of browser-hub (joined to each browser's network).
    #[arg(long, env = "HUB_BROWSER_HUB_CONTAINER", default_value = "agent-browser-hub")]
    browser_hub_container: String,
    /// Extra `/etc/hosts` entries for browsers, comma separated (development:
    /// `host.docker.internal:host-gateway`).
    #[arg(long, env = "HUB_BROWSER_EXTRA_HOSTS", default_value = "")]
    browser_extra_hosts: String,
    /// `a.b.c.0/24` for browser networks (/28 each). Default: Docker's pools.
    #[arg(long, env = "HUB_BROWSER_SUBNET_POOL", default_value = "")]
    browser_subnet_pool: String,
}

struct App {
    args: Args,
    registry: Registry,
    conns: Conns,
    docker: Option<DockerProvider>,
    browsers: Option<browsers::Browsers>,
    node: NodeProvider,
    repairing: Mutex<HashSet<String>>,
}

type AppState = Arc<App>;

impl App {
    fn provider(&self, kind: ProviderKind) -> Result<&dyn Provider> {
        match kind {
            ProviderKind::Docker => {
                self.docker.as_ref().map(|d| d as &dyn Provider).context("docker provider is not available")
            }
            ProviderKind::Node => Ok(&self.node),
        }
    }

    fn info(&self, rec: &EnvRecord) -> EnvInfo {
        let conn = self.conns.get(&rec.name);
        let state = if self.repairing.lock().unwrap().contains(&rec.name) {
            EnvState::Repairing
        } else if conn.is_some() {
            EnvState::Connected
        } else if self.conns.ever_connected(&rec.name) {
            EnvState::Disconnected
        } else {
            EnvState::Starting
        };
        let mut capabilities = conn.as_ref().map(|c| c.hello.capabilities.clone()).unwrap_or_default();
        if let Ok(p) = self.provider(rec.provider) {
            capabilities.extend(p.extra_capabilities());
        }
        EnvInfo {
            name: rec.name.clone(),
            provider: rec.provider,
            runtime: rec.runtime.clone(),
            state,
            mode: conn.as_ref().map(|c| c.hello.mode).unwrap_or(AccessMode::ReadWrite),
            capabilities,
            roots: conn.as_ref().map(|c| c.hello.roots.clone()).unwrap_or_default(),
            snapshots: rec.snapshots.clone(),
            os: conn.as_ref().map(|c| c.hello.os.clone()),
            hostname: conn.as_ref().map(|c| c.hello.hostname.clone()),
        }
    }

    async fn record(&self, name: &str) -> Result<EnvRecord, ApiError> {
        self.registry
            .get(name)
            .await
            .ok_or_else(|| ApiError::not_found(format!("environment {name} not found")))
    }

    /// Runs one recovery step and waits for envd to reconnect.
    async fn repair(&self, rec: &EnvRecord, level: &RepairLevel) -> Result<String> {
        let _guard = RepairGuard::new(self, &rec.name)?;
        let provider = self.provider(rec.provider)?;
        // The new envd may reconnect before the provider call returns, so
        // remember which connection was the old one.
        let old_generation = self.conns.get(&rec.name).map(|c| c.generation);
        let summary = match level {
            RepairLevel::KillProcesses => {
                let conn = self.conns.get(&rec.name).context("environment is not connected")?;
                expect_ok(conn.call(Op::KillAll, Duration::from_secs(10)).await?)?;
                return Ok("killed every process started by the agent".into());
            }
            RepairLevel::Restart => {
                provider.restart(rec).await?;
                "restarted the environment".to_string()
            }
            RepairLevel::Rollback { snapshot } => {
                let label = match snapshot {
                    Some(l) => l.clone(),
                    None => rec.snapshots.last().cloned().context("no snapshot to roll back to")?,
                };
                if !rec.snapshots.contains(&label) {
                    bail!("snapshot {label} does not exist");
                }
                let image = provider::snapshot_image(&self.args.prefix, &rec.name, &label);
                provider.recreate(rec, &image).await?;
                self.registry.update(&rec.name, |r| r.current_image = Some(image.clone())).await?;
                format!("rolled back the system to snapshot {label}; /workspace was kept")
            }
            RepairLevel::Rebuild => {
                let image = rec.base_image.clone().context("environment has no base image")?;
                provider.recreate(rec, &image).await?;
                self.registry.update(&rec.name, |r| r.current_image = Some(image.clone())).await?;
                format!("rebuilt the system from {image}; /workspace was kept")
            }
        };
        match self.conns.wait_reconnected(&rec.name, old_generation, Duration::from_secs(60)).await {
            Some(_) => Ok(summary),
            None => bail!("{summary}, but envd did not reconnect within 60s"),
        }
    }
}

struct RepairGuard<'a> {
    app: &'a App,
    name: String,
}

impl<'a> RepairGuard<'a> {
    fn new(app: &'a App, name: &str) -> Result<Self> {
        if !app.repairing.lock().unwrap().insert(name.to_string()) {
            bail!("a repair of {name} is already running");
        }
        Ok(Self { app, name: name.to_string() })
    }
}

impl Drop for RepairGuard<'_> {
    fn drop(&mut self) {
        self.app.repairing.lock().unwrap().remove(&self.name);
    }
}

fn expect_ok(r: OpResult) -> Result<()> {
    match r {
        OpResult::Ok { .. } => Ok(()),
        OpResult::Err { message } => Err(anyhow!(message)),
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
    tokio::fs::create_dir_all(&args.data_dir).await?;
    let registry = Registry::load(args.data_dir.join("envs.json")).await?;

    let docker = match bollard::Docker::connect_with_local_defaults() {
        Ok(d) => {
            let p = DockerProvider::new(
                d,
                args.sandbox_network.clone(),
                args.envd_url.clone(),
                args.prefix.clone(),
            );
            match p.runtimes().await {
                Ok(r) => {
                    info!(runtimes = ?r, "docker provider ready");
                    Some(p)
                }
                Err(e) => {
                    warn!("docker is not reachable, docker provider disabled: {e:#}");
                    None
                }
            }
        }
        Err(e) => {
            warn!("docker is not configured, docker provider disabled: {e}");
            None
        }
    };

    let browsers = match (&docker, &args.browser_token) {
        (Some(_), Some(_)) => {
            bollard::Docker::connect_with_local_defaults().ok().map(|d| browsers::Browsers {
                docker: d,
                image: args.browser_image.clone(),
                runtime: args.default_runtime.clone(),
                hub_container: args.browser_hub_container.clone(),
                prefix: args.prefix.clone(),
                subnet_pool: browsers::parse_pool(&args.browser_subnet_pool),
                extra_hosts: args
                    .browser_extra_hosts
                    .split(',')
                    .map(str::trim)
                    .filter(|h| !h.is_empty())
                    .map(str::to_string)
                    .collect(),
            })
        }
        _ => None,
    };
    if let Some(b) = &browsers {
        b.sweep().await;
    }
    let app = Arc::new(App {
        args,
        registry,
        conns: Conns::default(),
        docker,
        browsers,
        node: NodeProvider,
        repairing: Mutex::new(HashSet::new()),
    });

    // Bring back every Docker environment after a hub restart.
    for rec in app.registry.list().await {
        if let Ok(p) = app.provider(rec.provider)
            && let Err(e) = p.ensure_running(&rec).await
        {
            warn!(env = %rec.name, "could not start environment: {e:#}");
        }
        app.conns.mark_down(&rec.name);
    }

    tokio::spawn(watchdog(app.clone()));

    let router = Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .route("/runtimes", get(list_runtimes))
        .route("/runtime/execute", post(runtime::execute))
        .route("/runtime/live", get(runtime::live))
        .route("/envs", get(list_envs).post(create_env))
        .route("/envs/{name}", get(get_env).delete(delete_env))
        .route("/envs/{name}/ops", post(run_op))
        .route("/envs/{name}/snapshots", post(create_snapshot))
        .route("/envs/{name}/repair", post(repair_env))
        .route("/browsers", post(create_browser))
        .route("/browsers/{id}", axum::routing::delete(delete_browser))
        .route(agent_proto::envd::ENVD_PATH, get(envd_connect))
        .with_state(app.clone());

    let listener = tokio::net::TcpListener::bind(app.args.listen).await?;
    info!(addr = %app.args.listen, "env-hub listening");
    axum::serve(listener, router).await?;
    Ok(())
}

// ---------------------------------------------------------------------------
// Watchdog

async fn watchdog(app: AppState) {
    let mut tick = tokio::time::interval(Duration::from_secs(5));
    loop {
        tick.tick().await;
        for rec in app.registry.list().await {
            if app.repairing.lock().unwrap().contains(&rec.name) {
                continue;
            }
            if let Some(conn) = app.conns.get(&rec.name) {
                // A connected but unresponsive envd counts as down.
                let alive = conn.call(Op::Status, Duration::from_secs(10)).await.is_ok();
                if !alive {
                    warn!(env = %rec.name, "envd stopped responding");
                    app.conns.unregister(&rec.name, conn.generation);
                }
                continue;
            }
            if rec.provider != ProviderKind::Docker {
                continue;
            }
            let Some((down_for, attempts)) = app.conns.downtime(&rec.name) else {
                continue;
            };
            if down_for < Duration::from_secs(30) {
                continue;
            }
            let level = match attempts {
                0 => RepairLevel::Restart,
                1 if !rec.snapshots.is_empty() => RepairLevel::Rollback { snapshot: None },
                1 | 2 => RepairLevel::Rebuild,
                _ => continue, // Give up; a human or the agent must decide.
            };
            app.conns.record_attempt(&rec.name);
            warn!(env = %rec.name, ?level, "automatic repair");
            let app = app.clone();
            tokio::spawn(async move {
                match app.repair(&rec, &level).await {
                    Ok(s) => info!(env = %rec.name, "automatic repair done: {s}"),
                    Err(e) => error!(env = %rec.name, "automatic repair failed: {e:#}"),
                }
            });
        }
    }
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

fn authorize_browser<'a>(app: &'a App, headers: &HeaderMap) -> Result<&'a browsers::Browsers, ApiError> {
    let token = app.args.browser_token.as_deref().unwrap_or_default();
    let given =
        headers.get("authorization").and_then(|v| v.to_str().ok()).and_then(|v| v.strip_prefix("Bearer "));
    match (given, &app.browsers) {
        (Some(g), Some(b)) if !token.is_empty() && g == token => Ok(b),
        (Some(g), None) if !token.is_empty() && g == token => {
            Err(ApiError(StatusCode::SERVICE_UNAVAILABLE, "browsers are not available".into()))
        }
        _ => Err(ApiError(StatusCode::UNAUTHORIZED, "unauthorized".into())),
    }
}

async fn create_browser(
    State(app): State<AppState>,
    headers: HeaderMap,
) -> Result<Json<agent_proto::browser::BrowserContainer>, ApiError> {
    let b = authorize_browser(&app, &headers)?;
    Ok(Json(b.create(headers.contains_key("x-agent-offline")).await?))
}

async fn delete_browser(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<uuid::Uuid>,
) -> Result<StatusCode, ApiError> {
    let b = authorize_browser(&app, &headers)?;
    b.remove(id).await;
    Ok(StatusCode::NO_CONTENT)
}

async fn list_runtimes(
    State(app): State<AppState>,
    headers: HeaderMap,
) -> Result<Json<Vec<String>>, ApiError> {
    authorize(&app, &headers)?;
    let docker = app.docker.as_ref().context("docker provider is not available")?;
    Ok(Json(docker.runtimes().await?))
}

async fn list_envs(State(app): State<AppState>, headers: HeaderMap) -> Result<Json<Vec<EnvInfo>>, ApiError> {
    authorize(&app, &headers)?;
    Ok(Json(app.registry.list().await.iter().map(|r| app.info(r)).collect()))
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
    let rec = match req.provider {
        ProviderKind::Docker => {
            let docker = app.docker.as_ref().context("docker provider is not available")?;
            let runtime = req.runtime.unwrap_or_else(|| app.args.default_runtime.clone());
            let available = docker.runtimes().await?;
            if !available.contains(&runtime) {
                return Err(ApiError::bad_request(format!(
                    "runtime {runtime} is not installed (available: {})",
                    available.join(", ")
                )));
            }
            let image = req.image.unwrap_or_else(|| app.args.sandbox_image.clone());
            EnvRecord {
                name: req.name.clone(),
                provider: ProviderKind::Docker,
                runtime: Some(runtime),
                base_image: Some(image.clone()),
                current_image: Some(image),
                token: token.clone(),
                snapshots: Vec::new(),
            }
        }
        ProviderKind::Node => EnvRecord {
            name: req.name.clone(),
            provider: ProviderKind::Node,
            runtime: None,
            base_image: None,
            current_image: None,
            token: token.clone(),
            snapshots: Vec::new(),
        },
    };
    app.registry.insert(rec.clone()).await.map_err(ApiError::bad_request)?;
    let provider = app.provider(rec.provider)?;
    if let Err(e) = provider.ensure_running(&rec).await {
        let _ = provider.destroy(&rec).await;
        let _ = app.registry.remove(&rec.name).await;
        return Err(e.into());
    }
    if rec.provider == ProviderKind::Docker {
        app.conns.wait_connected(&rec.name, Duration::from_secs(30)).await;
    }
    Ok(Json(CreateEnvResponse {
        env: app.info(&rec),
        pairing_token: (rec.provider == ProviderKind::Node).then_some(token),
    }))
}

async fn delete_env(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(name): Path<String>,
) -> Result<StatusCode, ApiError> {
    authorize(&app, &headers)?;
    let rec = app.record(&name).await?;
    app.provider(rec.provider)?.destroy(&rec).await?;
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
    let conn = match app.conns.get(&name) {
        Some(c) => c,
        None => app.conns.wait_connected(&name, Duration::from_secs(15)).await.ok_or_else(|| {
            ApiError(
                StatusCode::SERVICE_UNAVAILABLE,
                format!("environment {name} is not connected; check its status or repair it"),
            )
        })?,
    };
    let required = match &op {
        Op::Exec(_) | Op::KillAll => Some(Capability::Exec),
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

async fn create_snapshot(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(name): Path<String>,
    Json(req): Json<SnapshotRequest>,
) -> Result<Json<EnvInfo>, ApiError> {
    authorize(&app, &headers)?;
    registry::validate_label(&req.label).map_err(ApiError::bad_request)?;
    let rec = app.record(&name).await?;
    if rec.snapshots.contains(&req.label) {
        return Err(ApiError::bad_request(format!("snapshot {} already exists", req.label)));
    }
    app.provider(rec.provider)?.snapshot(&rec, &req.label).await?;
    let rec = app.registry.update(&name, |r| r.snapshots.push(req.label.clone())).await?;
    Ok(Json(app.info(&rec)))
}

#[derive(serde::Serialize)]
struct RepairResponse {
    summary: String,
    env: EnvInfo,
}

async fn repair_env(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(name): Path<String>,
    Json(req): Json<RepairRequest>,
) -> Result<Json<RepairResponse>, ApiError> {
    authorize(&app, &headers)?;
    let rec = app.record(&name).await?;
    let summary = app.repair(&rec, &req.level).await?;
    let rec = app.record(&name).await?;
    Ok(Json(RepairResponse { summary, env: app.info(&rec) }))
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
    let conn = app.conns.register(&rec.name, hello, tx);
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
