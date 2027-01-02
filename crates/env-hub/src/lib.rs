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
        ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade, close_code},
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
    envd::{
        ENVD_PROTOCOL_HEADER, ENVD_PROTOCOL_VERSION, ENVD_UPDATE_REQUIRED, EnvdToHub, ExecRequest, Hello, Op,
        OpResult,
    },
    hub::{CreateEnvRequest, CreateEnvResponse, EnvInfo, EnvState, ErrorBody},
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
    pairing: Arc<tokio::sync::Mutex<()>>,
}

type AppState = Arc<App>;

impl App {
    fn scoped(&self, owner: uuid::Uuid) -> AppState {
        Arc::new(Self {
            registry: self.registry.scoped(owner),
            conns: self.conns.scoped(owner),
            pairing: self.pairing.clone(),
        })
    }

    fn require_active(&self) -> Result<(), ApiError> {
        if !self.conns.is_active() {
            return Err(ApiError(StatusCode::FORBIDDEN, "inactive account".into()));
        }
        Ok(())
    }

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
        let catalog = conn.as_ref().map(|c| c.catalog());
        EnvInfo {
            mcp_tools: catalog
                .as_ref()
                .filter(|_| rec.enabled)
                .map(|c| {
                    let mut servers = std::collections::BTreeMap::<String, Vec<String>>::new();
                    for t in &c.tools {
                        servers.entry(t.server.clone()).or_default().push(t.name.clone());
                    }
                    servers
                })
                .unwrap_or_default(),
            mcp_servers: match &catalog {
                Some(c) if conn.as_ref().is_some_and(|c| c.hello.mcp_config) => c.servers.clone(),
                Some(_) => vec![],
                None => rec.mcp_servers.clone(),
            },
            mcp_config: conn.as_ref().is_some_and(|c| c.hello.mcp_config),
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
            state,
            os: conn.as_ref().map(|c| c.hello.os.clone()),
            hostname: conn.as_ref().map(|c| c.hello.hostname.clone()),
            home: conn.as_ref().and_then(|c| c.hello.home.clone()),
            create_dir: conn.as_ref().is_some_and(|c| c.hello.create_dir),
        }
    }

    /// Caller holds `pairing`. Failure only affects the offline display.
    async fn remember_servers(&self, name: &str, token: &str, servers: Vec<unum_proto::envd::LocalServer>) {
        let result = async {
            let Some(mut rec) = self.registry.get(name).await? else { return anyhow::Ok(()) };
            if rec.token != token || rec.mcp_servers == servers {
                return Ok(());
            }
            rec.mcp_servers = servers;
            self.registry.update(&rec).await
        };
        if let Err(e) = result.await {
            warn!(env = %name, "could not remember MCP servers: {e:#}");
        }
    }

    async fn record(&self, name: &str) -> Result<EnvRecord, ApiError> {
        self.require_active()?;
        self.registry
            .get(name)
            .await?
            .ok_or_else(|| ApiError::not_found(format!("environment {name} not found")))
    }
}

impl Environments {
    /// Install the server's single metadata invalidation hook before serving requests.
    pub fn on_owner_change(&self, notify: impl Fn(uuid::Uuid) + Send + Sync + 'static) {
        self.0.conns.on_change(notify);
    }

    pub fn scoped(&self, owner: uuid::Uuid) -> Self {
        Self(self.0.scoped(owner))
    }

    pub async fn open(data_dir: PathBuf, database_url: Option<&str>) -> Result<Self> {
        let registry = Registry::load(&data_dir, database_url).await?;
        Ok(Self(Arc::new(App { registry, conns: Conns::new(registry::PRIMARY), pairing: Arc::default() })))
    }
    /// Only drop the transport. Pairings and user-operated daemons are untouched.
    pub fn set_account_active(&self, active: bool) {
        self.0.conns.set_active(active);
    }
    pub fn routes<S: Clone + Send + Sync + 'static>(&self) -> Router<S> {
        Router::new().route(unum_proto::envd::ENVD_PATH, get(envd_connect)).with_state(self.0.clone())
    }
    pub async fn list(&self) -> Result<Vec<EnvInfo>> {
        Ok(self.all().await?.into_iter().filter(|e| e.enabled).collect())
    }
    pub async fn all(&self) -> Result<Vec<EnvInfo>> {
        self.0.require_active()?;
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

        let _guard = app.pairing.lock().await;
        app.require_active()?;
        registry::validate_name(&req.name).map_err(ApiError::bad_request)?;
        let token = registry::new_token();
        if let Some(wsl) = &req.wsl {
            let parent = app.record(&wsl.parent_env).await?;
            if parent.wsl.is_some()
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
            token: token.clone(),
            mcp_servers: vec![],
        };
        app.registry.insert(&rec).await.map_err(ApiError::bad_request)?;
        app.conns.changed();
        Ok(CreateEnvResponse { env: app.info_with_parent(&rec).await?, pairing_token: token })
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
        let session = conn.mcp_session.lock().unwrap();
        Some((*session, conn.catalog.lock().unwrap().tools.clone()))
    }

    /// Read the environment's local MCP settings, including launch commands.
    pub async fn mcp_settings(&self, name: &str) -> Result<unum_proto::envd::LocalMcpConfig> {
        self.mcp_op(name, Op::McpGet, Duration::from_secs(30)).await
    }

    /// Replace local MCP settings. Changed servers are started and tested first.
    pub async fn update_mcp(
        &self,
        name: &str,
        change: unum_proto::envd::LocalMcpUpdate,
    ) -> Result<unum_proto::envd::LocalMcpConfig> {
        // Each server may take 15 seconds; four are tested at a time.
        let tested = change.set.len() + change.refresh.len();
        let timeout = 30 + 15 * tested.div_ceil(4) as u64;
        self.mcp_op(name, Op::McpUpdate(change), Duration::from_secs(timeout)).await
    }

    async fn mcp_op(
        &self,
        name: &str,
        op: Op,
        timeout: Duration,
    ) -> Result<unum_proto::envd::LocalMcpConfig> {
        use unum_proto::envd::OpValue;
        let app = &self.0;
        let rec = app.record(name).await?;
        if !rec.enabled {
            return Err(ApiError(StatusCode::FORBIDDEN, format!("environment {name} is disabled")).into());
        }
        let conn = app.conns.get(name).ok_or_else(|| {
            ApiError(StatusCode::SERVICE_UNAVAILABLE, format!("environment {name} is not connected"))
        })?;
        if !conn.hello.mcp_config {
            return Err(ApiError(StatusCode::CONFLICT, "Update envd to manage its MCP servers".into()).into());
        }
        match conn.call(op, timeout).await? {
            OpResult::Ok { value: OpValue::McpConfig(config) } => Ok(config),
            OpResult::Err { message } => Err(ApiError::bad_request(message).into()),
            _ => bail!("Unexpected envd reply"),
        }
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
                    let session = c.mcp_session.lock().unwrap();
                    *session == generation
                        && c.catalog
                            .lock()
                            .unwrap()
                            .tools
                            .iter()
                            .any(|t| t.server == server && t.name == tool)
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
        anyhow::ensure!(
            !matches!(op, Op::McpCall { .. } | Op::McpGet | Op::McpUpdate(_)),
            "Use the authorized MCP route"
        );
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

/// The HTTP status the hub chose for an error, if any.
pub fn error_status(e: &anyhow::Error) -> Option<StatusCode> {
    e.downcast_ref::<ApiError>().map(|e| e.0)
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.0, Json(ErrorBody { error: self.1 })).into_response()
    }
}

// envd endpoint

fn check_catalog(
    tools: &[unum_proto::envd::LocalTool],
    servers: &[unum_proto::envd::LocalServer],
) -> Result<()> {
    anyhow::ensure!(
        tools.len() <= 2048
            && serde_json::to_vec(tools)?.len() <= 4 << 20
            && servers.len() <= 64
            && serde_json::to_vec(servers)?.len() <= 1 << 20,
        "MCP catalog too large"
    );
    Ok(())
}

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
    let unauthorized = || ApiError(StatusCode::UNAUTHORIZED, "invalid environment token".into());
    let token = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .filter(|t| !t.is_empty())
        .ok_or_else(unauthorized)?;
    let (owner, rec) = app.registry.authenticate(&q.name, token).await?.ok_or_else(unauthorized)?;
    let app = app.scoped(owner);
    let mut active = app.conns.subscribe();
    if !*active.borrow() {
        return Err(ApiError(StatusCode::UNAUTHORIZED, "inactive account".into()));
    }
    let mut response = ws.max_frame_size(48 * 1024 * 1024).on_upgrade(move |socket| async move {
        if let Err(e) = envd_session(app, rec, socket, &mut active).await {
            warn!("envd session ended: {e:#}");
        }
    });
    response.headers_mut().insert(ENVD_PROTOCOL_HEADER, ENVD_PROTOCOL_VERSION.into());
    response.headers_mut().insert(unum_proto::envd::MCP_CAPABILITY, "1".parse().unwrap());
    response.headers_mut().insert(unum_proto::envd::MCP_CONFIG_CAPABILITY, "1".parse().unwrap());
    response.headers_mut().insert(unum_proto::envd::FOLDER_CAPABILITY, "1".parse().unwrap());
    response.headers_mut().insert(unum_proto::envd::SEARCH_CAPABILITY, "1".parse().unwrap());
    response.headers_mut().insert(unum_proto::envd::READ_BYTES_CAPABILITY, "1".parse().unwrap());
    Ok(response)
}

fn parse_hello(text: &str) -> Result<Hello> {
    match serde_json::from_str::<EnvdToHub>(text) {
        Ok(EnvdToHub::Hello(hello)) if hello.protocol_version == ENVD_PROTOCOL_VERSION => Ok(hello),
        _ => bail!("{ENVD_UPDATE_REQUIRED}"),
    }
}

#[test]
fn hello_requires_matching_protocol_before_registration() {
    let mut hello = serde_json::json!({"type":"hello", "env_name":"pc", "envd_version":"test", "os":"test", "hostname":"host"});
    assert_eq!(parse_hello(&hello.to_string()).unwrap_err().to_string(), ENVD_UPDATE_REQUIRED);
    for version in
        [serde_json::json!(ENVD_PROTOCOL_VERSION + 1), serde_json::json!("1"), serde_json::Value::Null]
    {
        hello["protocol_version"] = version;
        assert!(parse_hello(&hello.to_string()).is_err());
    }
    hello["protocol_version"] = ENVD_PROTOCOL_VERSION.into();
    assert_eq!(parse_hello(&hello.to_string()).unwrap().env_name, "pc");
}

async fn envd_session(
    app: AppState,
    rec: EnvRecord,
    socket: WebSocket,
    active: &mut tokio::sync::watch::Receiver<bool>,
) -> Result<()> {
    let (mut sink, mut stream) = socket.split();
    let hello = match tokio::select! {biased; _=active.changed()=>return Ok(()), frame=stream.next()=>frame} {
        Some(Ok(Message::Text(t))) => match parse_hello(&t) {
            Ok(hello) => hello,
            Err(error) => {
                sink.send(Message::Close(Some(CloseFrame {
                    code: close_code::PROTOCOL,
                    reason: ENVD_UPDATE_REQUIRED.into(),
                })))
                .await?;
                return Err(error);
            }
        },
        _ => bail!("connection closed before hello"),
    };
    if hello.env_name != rec.name {
        bail!("envd announced {} but authenticated as {}", hello.env_name, rec.name);
    }
    check_catalog(&hello.mcp, &hello.mcp_servers)?;
    info!(env = %rec.name, os = %hello.os, "envd connected");

    let (tx, mut rx) = mpsc::channel(64);
    let conn = {
        let _guard = app.pairing.lock().await;
        if !app.registry.get(&rec.name).await?.is_some_and(|r| r.token == rec.token) {
            bail!("pairing removed");
        }
        let managed = hello.mcp_config;
        let servers = hello.mcp_servers.clone();
        let conn = app.conns.register(&rec.name, hello, tx, active)?;
        if managed {
            app.remember_servers(&rec.name, &rec.token, servers).await;
        }
        conn
    };
    let mut closed = conn.closed.subscribe();
    let writer = async move {
        while let Some(msg) = rx.recv().await {
            let text = serde_json::to_string(&msg)?;
            sink.send(Message::Text(text.into())).await?;
        }
        anyhow::Ok(())
    };
    tokio::pin!(writer);
    while let Some(msg) = tokio::select! {
        biased;
        _ = closed.wait_for(|v| *v) => None,
        _ = &mut writer => None,
        frame = stream.next() => frame,
    } {
        let text = match msg {
            Ok(Message::Text(t)) => t,
            Ok(Message::Close(_)) | Err(_) => break,
            Ok(_) => continue,
        };
        match serde_json::from_str::<EnvdToHub>(&text) {
            Ok(EnvdToHub::Response { id, result }) => conn.complete(id, result),
            Ok(EnvdToHub::Catalog { mcp, mcp_servers }) if conn.hello.mcp_config => {
                if let Err(e) = check_catalog(&mcp, &mcp_servers) {
                    warn!(env = %rec.name, "rejected MCP catalog: {e:#}");
                    break;
                }
                let _guard = app.pairing.lock().await;
                if *conn.closed.borrow() {
                    break;
                }
                conn.replace_catalog(conn::Catalog { tools: mcp, servers: mcp_servers.clone() });
                app.remember_servers(&rec.name, &rec.token, mcp_servers).await;
                app.conns.changed();
            }
            Ok(EnvdToHub::Catalog { .. }) => warn!(env = %rec.name, "unexpected MCP catalog"),
            Ok(EnvdToHub::Hello(_)) => warn!(env = %rec.name, "duplicate hello"),
            Err(e) => warn!(env = %rec.name, "bad frame: {e}"),
        }
    }
    app.conns.unregister(&rec.name, conn.generation);
    info!(env = %rec.name, "envd disconnected");
    Ok(())
}

#[tokio::test]
async fn every_account_starts_without_environments() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let primary = Environments::open(tmp.path().into(), None).await?;
    let id = uuid::Uuid::new_v4();
    let secondary = primary.scoped(id);
    assert!(primary.all().await?.is_empty());
    assert!(secondary.all().await?.is_empty());
    Ok(())
}

#[tokio::test]
async fn pairing_accepts_a_name_and_only_exposes_the_token_at_creation() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let hub = Environments::open(tmp.path().into(), None).await?;
    let request = serde_json::json!({"name": "desktop"});
    let created = hub.create(&serde_json::from_value(request)?).await?;
    assert!(!created.pairing_token.is_empty());
    let info = serde_json::to_value(hub.get("desktop").await?)?;
    assert_eq!(info, serde_json::to_value(created.env)?);
    assert!(info.get("provider").is_none());
    assert!(info.get("pairing_token").is_none());
    assert!(
        serde_json::from_value::<CreateEnvRequest>(serde_json::json!({"name":"other", "provider":"node"}))
            .is_err()
    );
    Ok(())
}
