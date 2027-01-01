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
    #[arg(long, conflicts_with = "desktop")]
    restore_legacy_oidc_admin: bool,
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
                args.desktop,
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
    // Unoptimized nested capsule dispatch exceeds the default Windows worker
    // stack. Reserve headroom on debug workers, not in the sandbox or release.
    #[cfg(all(windows, debug_assertions))]
    {
        tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .thread_stack_size(16 * 1024 * 1024)
            .build()?
            .block_on(serve())
    }
    #[cfg(not(all(windows, debug_assertions)))]
    serve()
}

#[cfg_attr(not(all(windows, debug_assertions)), tokio::main)]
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
    let database_url = args
        .database_url
        .clone()
        .filter(|u| !u.trim().is_empty())
        .unwrap_or_else(|| unum_proto::sqlite::url(&args.data_dir.join("core.db")));
    let db = db::Db::connect(&database_url).await?;
    let store = Store::new(db.clone());
    let auth = api::oidc::Auth::load()?;
    if args.restore_legacy_oidc_admin {
        return legacy_oidc::run(&store, &auth).await;
    }
    let vault_key = args.vault_key_file.clone().unwrap_or_else(|| args.data_dir.join("vault/master.key"));
    // After migrations and before listeners, background jobs or Connect writers.
    // A failed optional identity must never take down ordinary direct access.
    // Never create a key in an external deployment's disposable filesystem.
    let local_dir = (db.sqlite
        && args.database_url.is_none()
        && args.hub_database_url.is_none()
        && args.vault_database_url.is_none()
        && args.vault_key_file.is_none())
    .then_some(args.data_dir.as_path());
    let (vault, browser_vault) =
        Vault::open(args.data_dir.join("vault"), args.vault_database_url.take(), args.vault_key_file.take())
            .await?;
    args.connect = connect::Controller::configure(&db.pool, &vault_key, local_dir, &vault).await;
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
    if desktop && needs_setup {
        anyhow::ensure!(args.listen.ip().is_loopback(), "finish setup locally before enabling sharing");
    }
    if !desktop && needs_setup {
        warn!("this server is not set up yet. Open the web client and enter setup code {setup_code}");
    }
    if !args.web_dir.join("index.html").exists() {
        warn!(dir = %args.web_dir.display(), "web client not found; only the API is served");
    }
    let app = App::assemble(args, db, store, auth, (accounts, hub, vault, browser_vault), setup_code).await?;
    app.start_maintenance();
    let central = app.args.connect.clone();
    central.start(&app).await;
    let setup_for_app = app.setup_code.clone();
    let listen = listener.local_addr()?;
    tokio::spawn(scheduler::worker(app.clone()));
    let router = api::router(app);
    if desktop {
        use std::io::Write;
        println!("UNUM_READY {}", if needs_setup { setup_for_app.as_ref() } else { "-" });
        std::io::stdout().flush()?;
    }
    info!(addr = %listen, "unum-server listening");
    let result = axum::serve(listener, router).await;
    central.shutdown().await;
    result?;
    Ok(())
}
