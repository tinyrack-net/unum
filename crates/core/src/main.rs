//! Unum server. Shell operations go through paired envd; scripts run in fresh QuickJS contexts.

mod legacy_oidc;
mod suspension;
mod tenants;
use tenants::{Accounts, UserScope};
const PRIMARY: uuid::Uuid = uuid::Uuid::from_u128(0x40008000000000000001);
mod agent;
mod api;
mod attachments;
mod browser;
mod catalog;
mod chat;
mod composition;
mod connect;
mod context;
mod database_config;
mod db;
mod devices;
mod diagnostics;
mod features;
mod file_preview;
mod file_response;
mod host_features;
mod llm;
mod mcp;
mod mcp_input;
mod mcp_tools;
mod media;
mod policy;
mod projects;
mod prompts;
mod runtime;
mod scheduler;
mod skill_tools;
mod skills;
mod store;
mod subagents;
#[cfg(test)]
mod test_app;
mod tools;
mod turn_log;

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
    // Loaded only in serve(), never from ambient credentials in TestApp or runtime children.
    #[arg(skip)]
    pub(crate) connect: Arc<connect::Controller>,
    #[arg(long, env = "CORE_LISTEN", default_value = "0.0.0.0:7000")]
    listen: SocketAddr,
    /// Offline, single-use legacy primary account binding. Read the original OIDC subject from stdin.
    #[arg(long)]
    restore_legacy_oidc_admin: bool,
    /// Offline capsule database administration. Never accepts SQL or credentials.
    #[arg(long,num_args=1..,conflicts_with="restore_legacy_oidc_admin")]
    capsule_store: Vec<String>,
    #[arg(long, env = "CORE_DATA_DIR", default_value = "./data")]
    data_dir: PathBuf,
    /// Core PostgreSQL URL. Normal startup also requires separate Hub and Vault URLs.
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
    #[arg(long, env = "VAULT_DATABASE_URL", hide_env_values = true)]
    vault_database_url: Option<String>,
    #[arg(long, env = "VAULT_KEY_FILE")]
    vault_key_file: Option<PathBuf>,
    /// Independent raw 32-byte key mounted for network PostgreSQL capsule logins.
    #[arg(long, env = "CAPSULE_DB_KEY_FILE")]
    capsule_db_key_file: Option<PathBuf>,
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
    accounts: Arc<Accounts>,
    diagnostics: diagnostics::Diagnostics,
    auth: Arc<api::oidc::Auth>,
    pub args: Arc<Args>,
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

    /// One-time code required to run first-run setup. Printed to the logs.
    pub setup_code: Arc<str>,
    /// Checked connections that are not saved yet.
    pub(crate) drafts: Arc<api::connections::Drafts>,
}

impl App {
    async fn assemble(
        mut args: Args,
        db: db::Db,
        store: Store,
        auth: api::oidc::Auth,
        (accounts, hub, vault, browser_vault): (Arc<Accounts>, Environments, Vault, vault::BrowserVault),
        setup_code: String,
    ) -> Result<Arc<Self>> {
        let conversations = chat::Conversations::load(db.clone()).await?;
        let env_events = db.clone();
        hub.on_owner_change(move |owner| env_events.scoped(owner).changed("envs"));
        let vault_events = db.clone();
        vault.on_owner_change(move |owner| vault_events.scoped(owner).changed("vault"));
        let runtime =
            Arc::new(runtime::Resources::new(&args.data_dir, db.clone(), browser_vault.clone()).await?);
        Ok(Arc::new(App {
            accounts,
            diagnostics: Default::default(),
            auth: Arc::new(auth),
            models: llm::catalog::Catalog::load(db.clone()).await?,
            hub,
            vault: vault.clone(),
            store,
            conversations,
            attachments: attachments::Attachments::new(db.clone(), runtime.store.clone()),
            runtime,
            skills: std::sync::Arc::new(skills::Skills::new(db.clone())),
            mcp: mcp::Mcp::new(db.clone(), vault),
            devices: devices::Devices::default(),
            browsers: browser::Browsers::from_config(
                args.browser_backend,
                args.browser_cdp_url.take(),
                browser_vault,
                std::time::Duration::from_secs(args.browser_idle_secs),
            ),
            setup_code: setup_code.into(),
            drafts: Default::default(),
            args: Arc::new(args),
        }))
    }
}

fn main() -> Result<()> {
    if std::env::args_os().skip(1).eq(["runtime"]) {
        return unum_runtime::worker();
    }
    // Unoptimized nested capsule dispatch exceeds the default debug worker
    // stack. Reserve headroom on debug workers, not in the sandbox or release.
    #[cfg(debug_assertions)]
    {
        tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .thread_stack_size(16 * 1024 * 1024)
            .build()?
            .block_on(serve())
    }
    #[cfg(not(debug_assertions))]
    serve()
}

#[cfg_attr(not(debug_assertions), tokio::main)]
async fn serve() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "unum_server=info,env_hub=info,browser_hub=info,vault=info".into()),
        )
        .init();
    let mut args = Args::parse();
    let maintenance = !args.capsule_store.is_empty() || args.restore_legacy_oidc_admin;
    let database_url = database_config::validate(
        args.database_url.as_deref(),
        args.hub_database_url.as_deref(),
        args.vault_database_url.as_deref(),
        maintenance,
    )?;
    if !args.restore_legacy_oidc_admin {
        if let Some(path) = args.capsule_db_key_file.as_deref() {
            let vault = args.vault_key_file.clone().unwrap_or_else(|| args.data_dir.join("vault/master.key"));
            anyhow::ensure!(
                path != vault && (!vault.exists() || !same_file::is_same_file(path, &vault)?),
                "separate Vault and capsule keys required"
            );
        }
        runtime::pg_store::configure(database_url, args.capsule_db_key_file.as_deref())?;
    }
    let db = db::Db::connect(database_url).await?;
    if !args.capsule_store.is_empty() {
        return runtime::pg_store::maintenance(&db, &args.capsule_store).await;
    }
    let store = Store::new(db.clone());
    let auth = api::oidc::Auth::load()?;
    if args.restore_legacy_oidc_admin {
        return legacy_oidc::run(&store, &auth).await;
    }
    let vault_key = args.vault_key_file.clone().unwrap_or_else(|| args.data_dir.join("vault/master.key"));
    // After migrations and before listeners, background jobs or Connect writers.
    // A failed optional identity must never take down ordinary direct access.
    // Never create a key in an external deployment's disposable filesystem.
    let (vault, browser_vault) =
        Vault::open(args.data_dir.join("vault"), args.vault_database_url.take(), args.vault_key_file.take())
            .await?;
    args.connect = connect::Controller::configure(&db.pool, &vault_key, &vault).await;
    let listener = tokio::net::TcpListener::bind(args.listen).await?;
    let hub =
        Environments::open(args.data_dir.join("environments"), args.hub_database_url.as_deref()).await?;
    store.migrate_llm().await?;
    api::connections::recover(&store, &vault).await?;
    // Migrate delegation before the notes API can replace the old feature settings.
    store.agent_profiles().await?;
    let accounts = Accounts::load(&store, &auth).await?;
    let setup_code = match args.setup_code.as_deref().map(str::trim) {
        Some(code) if !code.is_empty() => code.to_uppercase(),
        _ => store::new_setup_code(),
    };
    let needs_setup = !store.is_configured().await?;
    if needs_setup {
        warn!("this server is not set up yet. Open the web client and enter setup code {setup_code}");
    }
    if !args.web_dir.join("index.html").exists() {
        warn!(dir = %args.web_dir.display(), "web client not found; only the API is served");
    }
    let app = App::assemble(args, db, store, auth, (accounts, hub, vault, browser_vault), setup_code).await?;
    app.start_maintenance();
    let central = app.args.connect.clone();
    central.start(&app).await;
    let listen = listener.local_addr()?;
    tokio::spawn(scheduler::worker(app.clone()));
    let router = api::router(app);
    let shutdown = shutdown_signal()?;
    info!(addr = %listen, "unum-server listening");
    let result = axum::serve(listener, router).with_graceful_shutdown(shutdown).await;
    central.shutdown().await;
    result?;
    Ok(())
}

// As container PID 1 we must explicitly handle Docker's SIGTERM. Register
// before announcing readiness, then let Axum drain in-flight requests.
#[cfg(unix)]
fn shutdown_signal() -> std::io::Result<impl std::future::Future<Output = ()> + Send + 'static> {
    use tokio::signal::unix::{SignalKind, signal};

    let mut terminate = signal(SignalKind::terminate())?;
    let mut interrupt = signal(SignalKind::interrupt())?;
    Ok(async move {
        let signal = tokio::select! {
            _ = terminate.recv() => "SIGTERM",
            _ = interrupt.recv() => "SIGINT",
        };
        info!(signal, "draining HTTP connections");
    })
}

#[cfg(not(unix))]
fn shutdown_signal() -> std::io::Result<impl std::future::Future<Output = ()> + Send + 'static> {
    Ok(async {
        if let Err(error) = tokio::signal::ctrl_c().await {
            warn!(%error, "failed to listen for Ctrl-C");
        }
    })
}
