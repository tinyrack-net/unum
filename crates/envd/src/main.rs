//! envd: the daemon that runs inside every execution environment.
//!
//! It dials home to env-hub, announces its capabilities, then executes the
//! requests it receives. The access mode and allowed roots are fixed by the
//! local command line and can never be raised remotely.

mod ops;

use std::{sync::Arc, time::Duration};

use agent_proto::{
    AccessMode,
    envd::{ENVD_PATH, EnvdToHub, Hello, HubToEnvd},
};
use anyhow::{Context, Result};
use clap::{Parser, ValueEnum};
use futures::{SinkExt, StreamExt};
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::{Message, client::IntoClientRequest, http::HeaderValue};
use tracing::{info, warn};

#[derive(Debug, Clone, Copy, ValueEnum)]
enum Mode {
    ReadOnly,
    ReadWrite,
}

#[derive(Debug, Parser)]
#[command(version, about = "AGENT execution environment daemon")]
struct Args {
    /// env-hub base URL, e.g. ws://env-hub:7100
    #[arg(long, env = "ENVD_HUB_URL")]
    hub_url: String,
    /// Environment name registered in env-hub.
    #[arg(long, env = "ENVD_NAME")]
    name: String,
    /// Per-environment token issued by env-hub.
    #[arg(long, env = "ENVD_TOKEN", hide_env_values = true)]
    token: String,
    #[arg(long, env = "ENVD_MODE", value_enum, default_value = "read-write")]
    mode: Mode,
    /// Allowed root directory. Repeatable. Empty means unrestricted.
    #[arg(long = "root", env = "ENVD_ROOTS", value_delimiter = ',')]
    roots: Vec<String>,
    /// Exit when standard input closes. The desktop app starts envd with a
    /// pipe on stdin, so envd ends with the app even if the app crashes or
    /// is killed (no orphan keeps the computer open to the assistant).
    #[arg(long)]
    exit_with_stdin: bool,
}

#[tokio::main]
async fn main() -> Result<()> {
    // Standalone desktop builds don't inherit a provider from core's HTTP client.
    rustls::crypto::aws_lc_rs::default_provider()
        .install_default()
        .map_err(|_| anyhow::anyhow!("TLS provider already initialized"))?;
    tracing_subscriber::fmt()
        .with_ansi(false)
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env().unwrap_or_else(|_| "envd=info".into()),
        )
        .init();

    let args = Args::parse();
    let mode = match args.mode {
        Mode::ReadOnly => AccessMode::ReadOnly,
        Mode::ReadWrite => AccessMode::ReadWrite,
    };
    let roots = args
        .roots
        .iter()
        .map(|r| std::fs::canonicalize(r).with_context(|| format!("invalid root {r}")))
        .collect::<Result<Vec<_>>>()?;

    if args.exit_with_stdin {
        tokio::spawn(async {
            use tokio::io::AsyncReadExt;
            let mut stdin = tokio::io::stdin();
            let mut buf = [0u8; 64];
            // Returns 0 (EOF) or an error once the parent is gone.
            while matches!(stdin.read(&mut buf).await, Ok(n) if n > 0) {}
            info!("the app closed; exiting");
            std::process::exit(0);
        });
    }
    let state = Arc::new(ops::State::new(mode, roots));
    let mut backoff = Duration::from_millis(500);
    loop {
        match run_session(&args, &state).await {
            Ok(()) => {
                info!("hub closed the connection");
                backoff = Duration::from_millis(500);
            }
            Err(e) => warn!("session error: {e:#}"),
        }
        tokio::time::sleep(backoff).await;
        backoff = (backoff * 2).min(Duration::from_secs(10));
    }
}

async fn run_session(args: &Args, state: &Arc<ops::State>) -> Result<()> {
    let url = format!("{}{}?name={}", args.hub_url.trim_end_matches('/'), ENVD_PATH, args.name);
    let mut request = url.into_client_request()?;
    request.headers_mut().insert("authorization", HeaderValue::from_str(&format!("Bearer {}", args.token))?);
    let (ws, _) = tokio_tungstenite::connect_async(request).await.context("connect to env-hub")?;
    info!(hub = %args.hub_url, "connected");
    let (mut sink, mut stream) = ws.split();

    let hello = EnvdToHub::Hello(Hello {
        env_name: args.name.clone(),
        envd_version: env!("CARGO_PKG_VERSION").into(),
        mode: state.mode,
        capabilities: state.mode.capabilities(),
        roots: state.roots.iter().map(|r| r.display().to_string()).collect(),
        os: std::env::consts::OS.into(),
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

    while let Some(msg) = stream.next().await {
        let text = match msg? {
            Message::Text(t) => t,
            Message::Close(_) => break,
            _ => continue,
        };
        let HubToEnvd::Request { id, op } = match serde_json::from_str(&text) {
            Ok(m) => m,
            Err(e) => {
                warn!("bad frame: {e}");
                continue;
            }
        };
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
