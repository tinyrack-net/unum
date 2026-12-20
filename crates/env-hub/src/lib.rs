//! Registers user-operated envd connections.

mod conn;
#[cfg(test)]
mod mcp_tests;
mod registry;

use std::{path::PathBuf, sync::Arc, time::Duration};

use anyhow::{Result, bail};
use axum::{
    Json, Router,
    extract::{
        Query, State,
        ws::{Message, WebSocket, WebSocketUpgrade},
    },
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::get,
};

use futures::{SinkExt, StreamExt};
use serde::Deserialize;
use tokio::sync::mpsc;
use tracing::{info, warn};
use unum_proto::{
    envd::{EnvdToHub, ExecRequest, Op, OpResult},
    hub::{CreateEnvRequest, CreateEnvResponse, EnvInfo, EnvState, ErrorBody, ProviderKind},
};

use crate::{
    conn::Conns,
    registry::{EnvRecord, Registry},
};

#[derive(Clone)]
pub struct Environments(AppState);

struct App {
    registry: Registry,
    conns: Conns,
    pairing: tokio::sync::Mutex<()>,
}

type AppState = Arc<App>;

impl App {
    async fn info_with_parent(&self, rec: &EnvRecord) -> Result<EnvInfo> {
        let parent = match &rec.wsl {
            Some(wsl) => self.registry.get(&wsl.parent_env).await?,
            None => None,
        };
        Ok(self.info(rec, parent.as_ref()))
    }

    fn info(&self, rec: &EnvRecord, parent: Option<&EnvRecord>) -> EnvInfo {
        let conn = self.conns.get(&rec.name);
        let state = if conn.is_some() { EnvState::Connected } else { EnvState::Disconnected };
        EnvInfo {
            mcp_tools: conn
                .as_ref()
                .filter(|_| rec.enabled)
                .map(|c| {
                    let mut servers = std::collections::BTreeMap::<String, Vec<String>>::new();
                    for t in &c.hello.mcp {
                        servers.entry(t.server.clone()).or_default().push(t.name.clone());
                    }
                    servers
                })
                .unwrap_or_default(),
            wsl: rec.wsl.clone(),
            enabled: rec.enabled,
            display_name: match (&rec.details, &rec.wsl) {
                (Some(details), _) => details.display_name.clone(),
                (None, Some(wsl)) => {
                    let label = parent
                        .and_then(|p| p.details.as_ref())
                        .map(|d| &d.display_name)
                        .unwrap_or(&wsl.parent_env);
                    format!("{label} · WSL: {}", wsl.distribution)
                }
                _ => rec.name.clone(),
            },
            description: rec.details.as_ref().map(|d| d.description.clone()).unwrap_or_default(),
            name: rec.name.clone(),
            provider: rec.provider,
            state,
            os: conn.as_ref().map(|c| c.hello.os.clone()),
            hostname: conn.as_ref().map(|c| c.hello.hostname.clone()),
            home: conn.as_ref().and_then(|c| c.hello.home.clone()),
            create_dir: conn.as_ref().is_some_and(|c| c.hello.create_dir),
        }
    }

    async fn record(&self, name: &str) -> Result<EnvRecord, ApiError> {
        self.registry
            .get(name)
            .await?
            .ok_or_else(|| ApiError::not_found(format!("environment {name} not found")))
    }
}

impl Environments {
    /// Install the server's single metadata invalidation hook before serving requests.
    pub fn on_change(&self, notify: impl Fn() + Send + Sync + 'static) {
        assert!(self.0.conns.on_change.set(Box::new(notify)).is_ok());
    }

    pub async fn open(
        data_dir: PathBuf,
        database_url: Option<&str>,
        initial_token: Option<&str>,
    ) -> Result<Self> {
        let registry = Registry::load(&data_dir, database_url).await?;
        if let Some(token) = initial_token.filter(|s| !s.is_empty()) {
            registry.seed(token).await?;
        }
        Ok(Self(Arc::new(App { registry, conns: Conns::default(), pairing: tokio::sync::Mutex::new(()) })))
    }
    pub fn routes<S: Clone + Send + Sync + 'static>(&self) -> Router<S> {
        Router::new().route(unum_proto::envd::ENVD_PATH, get(envd_connect)).with_state(self.0.clone())
    }
    pub async fn list(&self) -> Result<Vec<EnvInfo>> {
        Ok(self.all().await?.into_iter().filter(|e| e.enabled).collect())
    }
    pub async fn all(&self) -> Result<Vec<EnvInfo>> {
        let records = self.0.registry.list().await?;
        Ok(records
            .iter()
            .map(|rec| {
                let parent = rec.wsl.as_ref().and_then(|w| records.iter().find(|p| p.name == w.parent_env));
                self.0.info(rec, parent)
            })
            .collect())
    }
    pub async fn get(&self, name: &str) -> Result<EnvInfo> {
        let rec = self.0.record(name).await?;
        anyhow::ensure!(rec.enabled, "environment is disabled");
        self.0.info_with_parent(&rec).await
    }
    pub async fn create(&self, req: &CreateEnvRequest) -> Result<CreateEnvResponse> {
        let app = &self.0;

        registry::validate_name(&req.name).map_err(ApiError::bad_request)?;
        let token = registry::new_token();
        if req.provider != ProviderKind::Node {
            return Err(ApiError::bad_request("only external envd pairing is supported").into());
        }
        if let Some(wsl) = &req.wsl {
            let parent = app.record(&wsl.parent_env).await?;
            if parent.provider != ProviderKind::Node
                || parent.wsl.is_some()
                || wsl.distribution.is_empty()
                || wsl.distribution.len() > 256
                || wsl.distribution.chars().any(char::is_control)
                || !matches!(wsl.version, 1 | 2)
            {
                return Err(ApiError::bad_request("invalid WSL origin").into());
            }
        }
        let rec = EnvRecord {
            wsl: req.wsl.clone(),
            enabled: true,
            details: None,
            name: req.name.clone(),
            provider: ProviderKind::Node,
            token: token.clone(),
        };
        app.registry.insert(rec.clone()).await.map_err(ApiError::bad_request)?;
        app.conns.changed();
        Ok(CreateEnvResponse { env: app.info_with_parent(&rec).await?, pairing_token: Some(token) })
    }
    pub async fn set_details(&self, name: &str, details: unum_proto::hub::EnvDetails) -> Result<EnvInfo> {
        let app = &self.0;
        let _guard = app.pairing.lock().await;
        let mut rec = app.record(name).await?;
        if rec
            .details
            .as_ref()
            .is_some_and(|d| d.display_name == details.display_name && d.description == details.description)
        {
            return app.info_with_parent(&rec).await;
        }
        rec.details = Some(details);
        app.registry.update(&rec).await?;
        app.conns.changed();
        app.info_with_parent(&rec).await
    }
    pub async fn set_enabled(&self, name: &str, body: &unum_proto::hub::EnvEnabled) -> Result<EnvInfo> {
        let app = &self.0;

        let _guard = app.pairing.lock().await;
        let mut rec = app.record(name).await?;
        if rec.enabled == body.enabled {
            return app.info_with_parent(&rec).await;
        }
        if !body.enabled
            && let Some(c) = app.conns.get(name)
        {
            *c.mcp_session.lock().unwrap() = uuid::Uuid::new_v4();
        }
        rec.enabled = body.enabled;
        app.registry.update(&rec).await?;
        app.conns.changed();
        app.info_with_parent(&rec).await
    }
    pub async fn delete(&self, name: &str) -> Result<()> {
        let app = &self.0;

        let _guard = app.pairing.lock().await;
        app.record(name).await?;
        app.registry.remove(name).await?;
        app.conns.forget(name);
        app.conns.changed();
        Ok(())
    }
    pub fn mcp_catalog(&self, name: &str) -> Option<(uuid::Uuid, Vec<unum_proto::envd::LocalTool>)> {
        let conn = self.0.conns.get(name)?;
        Some((*conn.mcp_session.lock().unwrap(), conn.hello.mcp.clone()))
    }

    /// Never forward a call approved for an earlier connection, even under the same name.
    pub async fn mcp_call(
        &self,
        name: &str,
        generation: uuid::Uuid,
        server: &str,
        tool: &str,
        arguments: serde_json::Value,
    ) -> Result<OpResult> {
        let conn = {
            let _guard = self.0.pairing.lock().await;
            anyhow::ensure!(self.0.record(name).await?.enabled, "Environment disabled");
            self.0
                .conns
                .get(name)
                .filter(|c| {
                    *c.mcp_session.lock().unwrap() == generation
                        && c.hello.mcp.iter().any(|t| t.server == server && t.name == tool)
                })
                .ok_or_else(|| anyhow::anyhow!("Environment MCP changed; start a new turn"))?
        };
        conn.call(
            Op::McpCall { server: server.into(), tool: tool.into(), arguments },
            Duration::from_secs(65),
        )
        .await
    }

    pub async fn op(&self, name: &str, op: &Op) -> Result<OpResult> {
        anyhow::ensure!(!matches!(op, Op::McpCall { .. }), "Use the authorized MCP route");
        let app = &self.0;

        let rec = app.record(name).await?;
        let disabled = || ApiError(StatusCode::FORBIDDEN, format!("environment {name} is disabled"));
        if !rec.enabled {
            return Err(disabled().into());
        }
        let conn = match app.conns.get(name) {
            Some(c) => c,
            None => app.conns.wait_connected(name, Duration::from_secs(15)).await.ok_or_else(|| {
                ApiError(
                    StatusCode::SERVICE_UNAVAILABLE,
                    format!("environment {name} is not connected; check its status or repair it"),
                )
            })?,
        };
        // Waiting for a connection may outlive a disable or a re-pairing.
        let current = app.record(name).await?;
        if !current.enabled || current.token != rec.token {
            return Err(disabled().into());
        }
        if matches!(op, Op::ReadBytes { .. }) && !conn.hello.read_bytes {
            bail!("Update envd to send attachments");
        }
        if matches!(op, Op::WriteBytes { .. }) && !conn.hello.write_bytes {
            bail!("Update envd to copy binary attachments");
        }
        if matches!(op, Op::CreateDir { .. }) && !conn.hello.create_dir {
            bail!("Update envd to create folders");
        }
        if matches!(op, Op::SearchDirs { .. }) && !conn.hello.search_dirs {
            bail!("Update envd to search folders");
        }
        let timeout = match op {
            Op::Exec(e) => {
                e.timeout_sec.unwrap_or(ExecRequest::DEFAULT_TIMEOUT_SEC).min(ExecRequest::MAX_TIMEOUT_SEC)
                    + 15
            }
            _ => 30,
        };
        conn.call(op.clone(), Duration::from_secs(timeout)).await
    }
}
#[derive(Debug, thiserror::Error)]
#[error("{1}")]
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
    let mut response = ws.max_frame_size(48 * 1024 * 1024).on_upgrade(move |socket| async move {
        if let Err(e) = envd_session(app, rec, socket).await {
            warn!("envd session ended: {e:#}");
        }
    });
    response.headers_mut().insert(unum_proto::envd::MCP_CAPABILITY, "1".parse().unwrap());
    response.headers_mut().insert(unum_proto::envd::FOLDER_CAPABILITY, "1".parse().unwrap());
    response.headers_mut().insert(unum_proto::envd::SEARCH_CAPABILITY, "1".parse().unwrap());
    response.headers_mut().insert(unum_proto::envd::READ_BYTES_CAPABILITY, "1".parse().unwrap());
    Ok(response)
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
    anyhow::ensure!(
        hello.mcp.len() <= 2048 && serde_json::to_vec(&hello.mcp)?.len() <= 4 << 20,
        "MCP catalog too large"
    );
    info!(env = %rec.name, os = %hello.os, "envd connected");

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
