//! Unum server. Shell operations go through paired envd; scripts run in fresh QuickJS contexts.

mod agent;
mod api;
mod attachments;
mod browser;
mod catalog;
mod chat;
mod context;
mod db;
mod devices;
mod diagnostics;
mod features;
mod file_response;
mod llm;
mod mcp;
mod mcp_input;
mod mcp_tools;
mod media;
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
    /// Desktop child: report readiness on stdout and exit on parent EOF.
    #[arg(long)]
    desktop: bool,
    #[arg(long, env = "CORE_DATA_DIR", default_value = "./data")]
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
    #[arg(long, env = "HUB_DATABASE_URL", hide_env_values = true)]
    hub_database_url: Option<String>,
    #[arg(long, env = "HUB_INITIAL_TOKEN", hide_env_values = true)]
    initial_token: Option<String>,
    #[arg(long, env = "VAULT_DATABASE_URL", hide_env_values = true)]
    vault_database_url: Option<String>,
    #[arg(long, env = "VAULT_KEY_FILE")]
    vault_key_file: Option<PathBuf>,
    /// Without a mode, a configured CDP URL retains the legacy external behavior.
    #[arg(long, env = "BROWSER_BACKEND", value_enum)]
    browser_backend: Option<browser::Mode>,
    #[arg(long, env = "BROWSER_CDP_URL", hide_env_values = true)]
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
    diagnostics: diagnostics::Diagnostics,
    auth: api::oidc::Auth,
    pub args: Args,
    /// Context windows and image support learned per model.
    pub models: llm::catalog::Catalog,
    pub store: Store,
    pub conversations: chat::Conversations,
    pub attachments: attachments::Attachments,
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
    let desktop = args.desktop;
    // Lock before opening databases: a second app must not run recovery or jobs.
    let _guard = if desktop {
        std::fs::create_dir_all(&args.data_dir)?;
        let file = std::fs::File::create(args.data_dir.join("server.lock"))?;
        file.try_lock()?;
        std::thread::spawn(|| {
            let _ = std::io::copy(&mut std::io::stdin().lock(), &mut std::io::sink());
            std::process::exit(0);
        });
        Some(file)
    } else {
        None
    };
    let listener = tokio::net::TcpListener::bind(args.listen).await?;
    let hub = Environments::open(
        args.data_dir.join("environments"),
        args.hub_database_url.as_deref(),
        args.initial_token.take().as_deref(),
    )
    .await?;
    let (vault, browser_vault) =
        Vault::open(args.data_dir.join("vault"), args.vault_database_url.take(), args.vault_key_file.take())
            .await?;
    let database_url = args
        .database_url
        .clone()
        .filter(|u| !u.trim().is_empty())
        .unwrap_or_else(|| unum_proto::sqlite::url(&args.data_dir.join("core.db")));
    let db = db::Db::connect(&database_url).await?;
    let store = Store::new(db.clone());
    // Migrate delegation before the notes API can replace the old feature settings.
    store.agent_profiles().await?;
    let auth = api::oidc::Auth::load()?;
    store.apply_auth_policy(auth.password(), auth.identity()).await?;
    let setup_code = match args.setup_code.as_deref().map(str::trim) {
        Some(code) if !code.is_empty() => code.to_uppercase(),
        _ => store::new_setup_code(),
    };
    let needs_setup = !store.is_configured().await?;
    if desktop && needs_setup {
        anyhow::ensure!(args.listen.ip().is_loopback(), "finish setup locally before enabling sharing");
    }
    if !desktop && needs_setup {
        warn!("this server is not set up yet. Open the web client and enter setup code {setup_code}");
    }
    if !args.web_dir.join("index.html").exists() {
        warn!(dir = %args.web_dir.display(), "web client not found; only the API is served");
    }
    let conversations = chat::Conversations::load(db.clone()).await?;
    let env_events = conversations.sidebar.clone();
    hub.on_change(move || env_events.collection_changed("envs"));
    let vault_events = conversations.sidebar.clone();
    vault.on_change(move || vault_events.collection_changed("vault"));
    let runtime = Arc::new(runtime::Resources::new(&args.data_dir, db.clone()).await?);
    let app = Arc::new(App {
        diagnostics: diagnostics::Diagnostics::default(),
        auth,
        models: llm::catalog::Catalog::load(db.clone()).await?,
        hub,
        vault: vault.clone(),
        store,
        projects: projects::Projects::new(db.clone(), conversations.sidebar.clone()),
        conversations,
        attachments: attachments::Attachments::new(db.clone(), runtime.store.clone()),
        runtime,
        skills: std::sync::Arc::new(skills::Skills::new(db.clone())),
        mcp: mcp::Mcp::new(db.clone(), vault),
        devices: devices::Devices::default(),
        browsers: browser::Browsers::from_config(
            args.browser_backend,
            desktop,
            args.browser_cdp_url.take(),
            browser_vault,
            std::time::Duration::from_secs(args.browser_idle_secs),
        ),
        setup_code,
        args,
    });

    let changes = tokio::sync::broadcast::Sender::new(1);
    let expiry_changes = changes.clone();
    let cleanup = app.clone();
    tokio::spawn(async move {
        loop {
            match cleanup.conversations.expire_archives().await {
                Ok(0) => (),
                Ok(_) => {
                    let _ = expiry_changes.send(());
                }
                Err(e) => tracing::warn!("archive cleanup: {e}"),
            }
            tokio::time::sleep(std::time::Duration::from_secs(30)).await;
            if let Err(e) = cleanup.attachments.expire().await {
                tracing::warn!("attachment cleanup: {e}");
            }
        }
    });
    // Resumes from rows still unextracted after any restart.
    let indexing = app.store.db.clone();
    tokio::spawn(async move {
        match chat::search::backfill(&indexing).await {
            Ok(0) => (),
            Ok(n) => tracing::info!("indexed {n} transcript entries for search"),
            Err(e) => tracing::warn!("transcript search backfill: {e}"),
        }
    });
    let setup_for_app = app.setup_code.clone();
    let listen = listener.local_addr()?;
    tokio::spawn(scheduler::worker(app.clone()));
    let router = api::router(app, changes);
    if desktop {
        use std::io::Write;
        println!("UNUM_READY {}", if needs_setup { setup_for_app.as_str() } else { "-" });
        std::io::stdout().flush()?;
    }
    info!(addr = %listen, "unum-server listening");
    axum::serve(listener, router).await?;
    Ok(())
}
