//! envd: the daemon that runs inside every execution environment.
//!
//! Running envd grants the paired server shell and file access as this OS user.

mod ops;
mod search;
mod wsl;

use std::{sync::Arc, time::Duration};

use anyhow::{Context, Result};
use clap::Parser;
use futures::{SinkExt, StreamExt};
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::{Message, client::IntoClientRequest, http::HeaderValue};
use tracing::{info, warn};
use unum_proto::envd::{ENVD_PATH, EnvdToHub, Hello, HubToEnvd};

#[derive(Debug, Parser)]
#[command(version, about = "Unum execution environment daemon")]
struct Args {
    /// Server base URL, e.g. ws://core:7000
    #[arg(long, env = "ENVD_HUB_URL")]
    hub_url: String,
    /// Environment name registered in env-hub.
    #[arg(long, env = "ENVD_NAME")]
    name: String,
    /// Per-environment token issued by env-hub.
    #[arg(long, env = "ENVD_TOKEN", hide_env_values = true)]
    token: String,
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
    anyhow::ensure!(args.wsl.is_none() || cfg!(windows), "--wsl requires Windows");
    let state = Arc::new(ops::State::new(args.wsl));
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
    info!(hub = %args.hub_url, "connected");
    let (mut sink, mut stream) = ws.split();

    let folders = response.headers().contains_key(unum_proto::envd::FOLDER_CAPABILITY);
    let hello = EnvdToHub::Hello(Hello {
        env_name: args.name.clone(),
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
