//! envd: the daemon that runs inside every execution environment.
//!
//! Running envd grants the paired server shell and file access as this OS user.

mod config;
mod mcp;
mod ops;
mod search;
#[cfg(unix)]
mod unix_locale;
#[cfg(windows)]
mod windows_shell;
mod wsl;

use std::{sync::Arc, time::Duration};

use anyhow::{Context, Result};
use clap::Parser;
use futures::{SinkExt, StreamExt};
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::{Message, client::IntoClientRequest, http::HeaderValue};
use tracing::{info, warn};
use unum_proto::envd::{
    ENVD_PATH, ENVD_PROTOCOL_HEADER, ENVD_PROTOCOL_VERSION, ENVD_UPDATE_REQUIRED, EnvdToHub, Hello, HubToEnvd,
};

#[derive(Debug, Parser)]
#[command(version, about = "Unum execution environment daemon")]
struct Args {
    /// Server base URL, e.g. ws://core:7000
    #[arg(long, required_unless_present = "mcp_probe", default_value = "", env = "ENVD_HUB_URL")]
    hub_url: String,
    /// Environment name registered in env-hub.
    #[arg(long, required_unless_present = "mcp_probe", default_value = "", env = "ENVD_NAME")]
    name: String,
    /// Per-environment token issued by env-hub.
    #[arg(
        long,
        required_unless_present = "mcp_probe",
        default_value = "",
        env = "ENVD_TOKEN",
        hide_env_values = true
    )]
    token: String,
    /// Local MCP settings file (created on first change), or - to receive one
    /// read-only JSON line on stdin. Defaults to unum/envd/mcp.json in the
    /// user's configuration folder.
    #[arg(long, env = "ENVD_MCP_CONFIG")]
    mcp_config: Option<String>,
    /// Discover tools locally and exit without pairing.
    #[arg(long, requires = "mcp_config")]
    mcp_probe: bool,
    /// Exit when standard input closes. The desktop app starts envd with a
    /// pipe on stdin, so envd ends with the app even if the app crashes or
    /// is killed (no orphan keeps the computer open to the assistant).
    #[arg(long)]
    exit_with_stdin: bool,
    /// Windows WSL registration GUID. Connecting does not boot the distribution.
    #[arg(long)]
    wsl: Option<uuid::Uuid>,
}

#[tokio::main]
async fn main() -> Result<()> {
    // Standalone desktop builds don't inherit a provider from core's HTTP client.
    rustls::crypto::aws_lc_rs::default_provider()
        .install_default()
        .map_err(|_| anyhow::anyhow!("TLS provider already initialized"))?;
    tracing_subscriber::fmt()
        .with_writer(std::io::stderr)
        .with_ansi(false)
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env().unwrap_or_else(|_| "envd=info".into()),
        )
        .init();

    let args = Args::parse();
    anyhow::ensure!(
        std::env::var_os("ENVD_MODE").is_none() && std::env::var_os("ENVD_ROOTS").is_none(),
        "Restricted access is no longer supported. Remove ENVD_MODE and ENVD_ROOTS only if you want full shell access."
    );
    anyhow::ensure!(args.wsl.is_none() || cfg!(windows), "--wsl requires Windows");
    use tokio::io::{AsyncBufReadExt, AsyncReadExt};
    let mut stdin = tokio::io::BufReader::new(tokio::io::stdin());
    let mut input = String::new();
    let path = match args.mcp_config.as_deref().filter(|p| !p.is_empty()) {
        Some("-") => {
            stdin.read_line(&mut input).await?;
            None
        }
        Some(path) => Some(std::path::PathBuf::from(path)),
        None => config::default_path(args.wsl),
    };
    if let Some(path) = &path {
        match tokio::fs::read_to_string(path).await {
            Ok(text) => input = text,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound && !args.mcp_probe => {}
            Err(e) => return Err(e).with_context(|| format!("read {}", path.display())),
        }
    }
    let mut closed = std::pin::pin!(async {
        if !args.exit_with_stdin {
            std::future::pending::<()>().await;
        }
        let mut buf = [0u8; 64];
        while matches!(stdin.read(&mut buf).await, Ok(n) if n > 0) {}
    });
    let local = config::Local::open(&input, path, args.wsl, !args.mcp_probe);
    let local = tokio::select! { _ = &mut closed => return Ok(()), result = local => result? };
    if args.mcp_probe {
        let mcp = local.manager();
        mcp.disconnect().await;
        anyhow::ensure!(mcp.failed == 0, "One or more MCP servers failed discovery");
        println!("{}", serde_json::to_string(&mcp.tools)?);
        return Ok(());
    }
    anyhow::ensure!(
        !args.token.is_empty() && !args.name.is_empty() && !args.hub_url.is_empty(),
        "Pairing parameters required"
    );
    let mcp = Arc::new(local);
    let state = Arc::new(ops::State::new(args.wsl));
    let mut backoff = Duration::from_millis(500);
    loop {
        let result = tokio::select! { _ = &mut closed => {mcp.manager().disconnect().await;return Ok(())}, r = run_session(&args,&state,&mcp) => r };
        mcp.manager().disconnect().await;
        match result {
            Ok(()) => {
                info!("hub closed the connection");
                backoff = Duration::from_millis(500);
            }
            Err(e) => warn!("session error: {e:#}"),
        }
        tokio::select! { _ = &mut closed => return Ok(()), _ = tokio::time::sleep(backoff) => {} }
        backoff = (backoff * 2).min(Duration::from_secs(10));
    }
}

fn check_hub_protocol(headers: &tokio_tungstenite::tungstenite::http::HeaderMap) -> Result<()> {
    let mut versions = headers.get_all(ENVD_PROTOCOL_HEADER).iter();
    anyhow::ensure!(
        versions.next() == Some(&HeaderValue::from(ENVD_PROTOCOL_VERSION)) && versions.next().is_none(),
        "{ENVD_UPDATE_REQUIRED}"
    );
    Ok(())
}

#[test]
fn hub_protocol_requires_one_matching_version() {
    let mut headers = tokio_tungstenite::tungstenite::http::HeaderMap::new();
    assert_eq!(check_hub_protocol(&headers).unwrap_err().to_string(), ENVD_UPDATE_REQUIRED);
    headers.insert(ENVD_PROTOCOL_HEADER, HeaderValue::from(ENVD_PROTOCOL_VERSION + 1));
    assert!(check_hub_protocol(&headers).is_err());
    headers.insert(ENVD_PROTOCOL_HEADER, HeaderValue::from(ENVD_PROTOCOL_VERSION));
    check_hub_protocol(&headers).unwrap();
    headers.append(ENVD_PROTOCOL_HEADER, HeaderValue::from(ENVD_PROTOCOL_VERSION));
    assert!(check_hub_protocol(&headers).is_err());
}

async fn run_session(args: &Args, state: &Arc<ops::State>, mcp: &Arc<config::Local>) -> Result<()> {
    let url = format!("{}{}?name={}", args.hub_url.trim_end_matches('/'), ENVD_PATH, args.name);
    let mut request = url.into_client_request()?;
    request.headers_mut().insert("authorization", HeaderValue::from_str(&format!("Bearer {}", args.token))?);
    let (ws, response) = tokio_tungstenite::connect_async_with_config(
        request,
        Some(
            tokio_tungstenite::tungstenite::protocol::WebSocketConfig::default()
                .max_frame_size(Some(48 * 1024 * 1024)),
        ),
        false,
    )
    .await
    .context("connect to env-hub")?;
    check_hub_protocol(response.headers())?;
    info!(hub = %args.hub_url, "connected");
    let (mut sink, mut stream) = ws.split();

    let folders = response.headers().contains_key(unum_proto::envd::FOLDER_CAPABILITY);
    let negotiated = response.headers().get(unum_proto::envd::MCP_CAPABILITY).is_some_and(|v| v == "1");
    let managed = negotiated
        && response.headers().get(unum_proto::envd::MCP_CONFIG_CAPABILITY).is_some_and(|v| v == "1");
    let hello = EnvdToHub::Hello(Hello {
        protocol_version: ENVD_PROTOCOL_VERSION,
        env_name: args.name.clone(),
        mcp: if negotiated { mcp.tools() } else { vec![] },
        mcp_servers: if managed { mcp.status() } else { vec![] },
        mcp_config: managed,
        write_bytes: true,
        read_bytes: response.headers().contains_key(unum_proto::envd::READ_BYTES_CAPABILITY),
        create_dir: folders,
        search_dirs: response.headers().contains_key(unum_proto::envd::SEARCH_CAPABILITY),
        home: (folders && args.wsl.is_none())
            .then(std::env::home_dir)
            .flatten()
            .and_then(|p| p.into_os_string().into_string().ok()),
        envd_version: env!("CARGO_PKG_VERSION").into(),
        os: if args.wsl.is_some() { "linux" } else { std::env::consts::OS }.into(),
        hostname: hostname(),
    });
    sink.send(Message::text(serde_json::to_string(&hello)?)).await?;

    let (tx, mut rx) = mpsc::channel::<EnvdToHub>(64);
    let writer = tokio::spawn(async move {
        while let Some(msg) = rx.recv().await {
            let text = serde_json::to_string(&msg)?;
            sink.send(Message::text(text)).await?;
        }
        anyhow::Ok(())
    });

    let mut calls = tokio::task::JoinSet::new();
    let mut active = std::collections::HashMap::<uuid::Uuid, tokio::task::AbortHandle>::new();
    while let Some(msg) = stream.next().await {
        let text = match msg? {
            Message::Text(t) => t,
            Message::Close(Some(frame))
                if frame.code
                    == tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode::Protocol =>
            {
                warn!("{ENVD_UPDATE_REQUIRED}");
                break;
            }
            Message::Close(_) => break,
            _ => continue,
        };
        let (id, op) = match serde_json::from_str(&text) {
            Ok(HubToEnvd::Request { id, op }) => (id, op),
            Ok(HubToEnvd::CancelMcp { id }) => {
                if let Some(handle) = active.remove(&id) {
                    handle.abort();
                }
                continue;
            }
            Err(e) => {
                warn!("bad frame: {e}");
                continue;
            }
        };
        use unum_proto::envd::{Op, OpResult, OpValue};
        if managed && matches!(op, Op::McpGet | Op::McpUpdate(_)) {
            let mcp = mcp.clone();
            let tx = tx.clone();
            tokio::spawn(async move {
                let result = match op {
                    Op::McpUpdate(change) => match mcp.update(change).await {
                        Ok(config) => {
                            // Publish the catalog first so the hub never routes to removed tools.
                            let catalog =
                                EnvdToHub::Catalog { mcp: mcp.tools(), mcp_servers: config.status.clone() };
                            let _ = tx.send(catalog).await;
                            OpResult::Ok { value: OpValue::McpConfig(config) }
                        }
                        Err(e) => OpResult::Err { message: format!("{e:#}") },
                    },
                    _ => OpResult::Ok { value: OpValue::McpConfig(mcp.config()) },
                };
                let _ = tx.send(EnvdToHub::Response { id, result }).await;
            });
            continue;
        }
        if negotiated && let Op::McpCall { server, tool, arguments } = op {
            while calls.try_join_next().is_some() {}
            active.retain(|_, handle| !handle.is_finished());
            if active.len() >= 32 || active.contains_key(&id) {
                tx.send(EnvdToHub::Response {
                    id,
                    result: unum_proto::envd::OpResult::Err {
                        message: "Too many concurrent MCP calls".into(),
                    },
                })
                .await?;
                continue;
            }
            let mcp = mcp.manager();
            let tx = tx.clone();
            let handle = calls.spawn(async move {
                let result = mcp.call(&server, &tool, arguments).await;
                let _ = tx.send(EnvdToHub::Response { id, result }).await;
            });
            active.insert(id, handle);
            continue;
        }
        let state = state.clone();
        let tx = tx.clone();
        tokio::spawn(async move {
            let result = state.handle(op).await;
            let _ = tx.send(EnvdToHub::Response { id, result }).await;
        });
    }
    drop(tx);
    writer.abort();
    Ok(())
}

fn hostname() -> String {
    std::fs::read_to_string("/etc/hostname")
        .map(|s| s.trim().to_string())
        .or_else(|_| std::env::var("COMPUTERNAME"))
        .unwrap_or_else(|_| "unknown".into())
}
