//! Unum server. Shell operations go through paired envd; scripts run in fresh QuickJS contexts.

mod agent;
mod api;
mod browser;
mod chat;
mod context;
mod db;
mod devices;
mod diagnostics;
mod features;
mod llm;
mod mcp;
mod mcp_input;
mod mcp_tools;
mod policy;
mod projects;
mod runtime;
mod scheduler;
mod skill_tools;
mod skills;
mod store;
mod subagents;
mod tools;

use std::{net::SocketAddr, path::PathBuf, sync::Arc};

use anyhow::Result;
use clap::Parser;
use env_hub::Environments;
use tracing::{info, warn};
use vault::Vault;

use crate::store::Store;

#[derive(Debug, Parser)]
#[command(version, about = "Unum server")]
pub struct Args {
    #[arg(long, env = "CORE_LISTEN", default_value = "0.0.0.0:7000")]
    listen: SocketAddr,
    #[arg(long, env = "CORE_DATA_DIR", default_value = "./data/core")]
    data_dir: PathBuf,
    /// `sqlite:///path/core.db` or `postgres://...`. Defaults to a SQLite file
    /// in the data directory.
    #[arg(long, env = "DATABASE_URL", hide_env_values = true)]
    database_url: Option<String>,
    /// Directory with the Flutter web build, served at `/`.
    #[arg(long, env = "CORE_WEB_DIR", default_value = "./web")]
    web_dir: PathBuf,
    /// Display name of this server.
    #[arg(long, env = "CORE_SERVER_NAME", default_value = "Unum")]
    server_name: String,
    #[arg(long, env = "HUB_DATA_DIR")]
    hub_data_dir: Option<PathBuf>,
    #[arg(long, env = "HUB_DATABASE_URL", hide_env_values = true)]
    hub_database_url: Option<String>,
    #[arg(long, env = "HUB_INITIAL_TOKEN", hide_env_values = true)]
    initial_token: Option<String>,
    #[arg(long, env = "VAULT_DATA_DIR")]
    vault_data_dir: Option<PathBuf>,
    #[arg(long, env = "VAULT_DATABASE_URL", hide_env_values = true)]
    vault_database_url: Option<String>,
    #[arg(long, env = "VAULT_KEY_FILE")]
    vault_key_file: Option<PathBuf>,
    #[arg(long, env = "BROWSER_CDP_URL")]
    browser_cdp_url: Option<String>,
    #[arg(long, env = "BROWSER_IDLE_SECS", default_value_t = 600)]
    browser_idle_secs: u64,
    /// Defaults for first-run setup. The admin can change them in the client.
    #[arg(long, env = "LLM_BASE_URL", default_value = "https://api.openai.com/v1")]
    pub llm_base_url: String,
    #[arg(long, env = "LLM_API_KEY", hide_env_values = true)]
    pub llm_api_key: Option<String>,
    #[arg(long, env = "LLM_MODEL", default_value = "gpt-4.1")]
    pub llm_model: String,
    /// Fixed first-run setup code instead of a random one. For local
    /// development only; anyone who knows it can claim an unset server.
    #[arg(long, env = "CORE_SETUP_CODE", hide_env_values = true)]
    setup_code: Option<String>,
}

pub struct App {
    diagnostics: diagnostics::Cache,
    auth: api::oidc::Auth,
    pub args: Args,
    pub detected_windows: std::sync::Mutex<std::collections::HashMap<String, usize>>,
    pub store: Store,
    pub conversations: chat::Conversations,
    pub runtime: Arc<runtime::Resources>,
    pub skills: std::sync::Arc<skills::Skills>,
    pub mcp: mcp::Mcp,
    pub hub: Environments,
    pub vault: Vault,
    pub browsers: browser::Browsers,
    pub devices: devices::Devices,
    pub projects: projects::Projects,
    /// One-time code required to run first-run setup. Printed to the logs.
    pub setup_code: String,
}

fn main() -> Result<()> {
    if std::env::args_os().skip(1).eq(["runtime"]) {
        return unum_runtime::worker();
    }
    serve()
}

#[tokio::main]
async fn serve() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "unum_server=info,env_hub=info,browser_hub=info,vault=info".into()),
        )
        .init();
    let mut args = Args::parse();
    let hub = Environments::open(
        args.hub_data_dir.take().unwrap_or_else(|| args.data_dir.join("env-hub")),
        args.hub_database_url.as_deref(),
        args.initial_token.take().as_deref(),
    )
    .await?;
    let (vault, browser_vault) = Vault::open(
        args.vault_data_dir.take().unwrap_or_else(|| args.data_dir.join("vault")),
        args.vault_database_url.take(),
        args.vault_key_file.take(),
    )
    .await?;
    let database_url = args
        .database_url
        .clone()
        .filter(|u| !u.trim().is_empty())
        .unwrap_or_else(|| format!("sqlite://{}", args.data_dir.join("core.db").display()));
    let db = db::Db::connect(&database_url).await?;
    let store = Store::new(db.clone());
    store.import_legacy(&args.data_dir.join("core.json")).await?;
    let auth = api::oidc::Auth::load()?;
    store.apply_auth_policy(auth.password(), auth.identity()).await?;
    let setup_code = match args.setup_code.as_deref().map(str::trim) {
        Some(code) if !code.is_empty() => code.to_uppercase(),
        _ => store::new_setup_code(),
    };
    if !store.is_configured().await {
        warn!("this server is not set up yet. Open the web client and enter setup code {setup_code}");
    }
    if !args.web_dir.join("index.html").exists() {
        warn!(dir = %args.web_dir.display(), "web client not found; only the API is served");
    }
    let conversations = chat::Conversations::load(db.clone()).await?;
    conversations.import_legacy(&args.data_dir.join("conversations")).await?;
    let app = Arc::new(App {
        diagnostics: diagnostics::Cache::default(),
        auth,
        detected_windows: Default::default(),
        hub,
        vault: vault.clone(),
        store,
        conversations,
        runtime: Arc::new(runtime::Resources::new(&args.data_dir)?),
        skills: std::sync::Arc::new(skills::Skills::new(db.clone())),
        mcp: mcp::Mcp::new(db.clone(), vault),
        devices: devices::Devices::default(),
        projects: projects::Projects::new(db.clone()),
        browsers: browser::Browsers::new(
            args.browser_cdp_url.take(),
            browser_vault,
            std::time::Duration::from_secs(args.browser_idle_secs),
        ),
        setup_code,
        args,
    });

    let cleanup = app.clone();
    tokio::spawn(async move {
        loop {
            tokio::time::sleep(std::time::Duration::from_secs(30)).await;
            cleanup.diagnostics.expire();
        }
    });
    let listen = app.args.listen;
    tokio::spawn(scheduler::worker(app.clone()));
    let router = api::router(app);
    let listener = tokio::net::TcpListener::bind(listen).await?;
    info!(addr = %listen, "unum-server listening");
    axum::serve(listener, router).await?;
    Ok(())
}
