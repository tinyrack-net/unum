//! An in-memory application for unit tests. No sockets, provider or browser are contacted.
use crate::{App, Args, PRIMARY, UserScope, browser::Browsers};
use anyhow::Result;
use clap::Parser;
use std::{sync::Arc, time::Duration};

pub(crate) struct TestApp {
    pub root: Arc<App>,
    pub app: Arc<UserScope>,
    pub browser_vault: vault::BrowserVault,
    _dir: tempfile::TempDir,
}

pub(crate) fn browsers(url: Option<String>, vault: vault::BrowserVault) -> Browsers {
    use crate::browser::Mode;
    let mode = if url.is_some() { Mode::Cdp } else { Mode::Disabled };
    Browsers::from_config(Some(mode), false, url, vault, Duration::from_secs(600))
}

impl TestApp {
    pub(crate) async fn new() -> Result<Self> {
        Self::open("sqlite::memory:", None).await
    }

    pub(crate) async fn open(database: &str, cdp: Option<String>) -> Result<Self> {
        Self::build(tempfile::tempdir()?, database, cdp, None).await
    }

    /// A file, as in production. An in-memory database is lost with its only
    /// connection, which the pool may replace after a query is cancelled.
    pub(crate) async fn on_disk(cdp: Option<String>) -> Result<Self> {
        let dir = tempfile::tempdir()?;
        let database = unum_proto::sqlite::url(&dir.path().join("core.db"));
        Self::build(dir, &database, cdp, None).await
    }

    pub(crate) async fn external_setup(port: u16) -> Result<Self> {
        let dir = tempfile::tempdir()?;
        let database = unum_proto::sqlite::url(&dir.path().join("core.db"));
        Self::build(dir, &database, None, Some(port)).await
    }

    async fn build(
        dir: tempfile::TempDir,
        database: &str,
        cdp: Option<String>,
        connect_port: Option<u16>,
    ) -> Result<Self> {
        let data = dir.path();
        let db = crate::db::Db::connect(database).await?;
        let store = crate::store::Store::new(db.clone());
        let auth = crate::api::oidc::Auth::load()?;
        let (vault, browser_vault) = vault::Vault::open(data.join("vault"), None, None).await?;
        let runtime =
            Arc::new(crate::runtime::Resources::new(data, db.clone(), browser_vault.clone()).await?);
        let mut args = Args::parse_from(["unum-server"]);
        if let Some(port) = connect_port {
            args.connect = crate::connect::Controller::test_external(&vault, port);
        }
        let root = Arc::new(App {
            accounts: crate::Accounts::load(&store, &auth).await?,
            diagnostics: Default::default(),
            drafts: Default::default(),
            auth: Arc::new(auth),
            models: crate::llm::catalog::Catalog::load(db.clone()).await?,
            hub: env_hub::Environments::open(data.join("environments"), None).await?,
            vault: vault.clone(),
            store,
            conversations: crate::chat::Conversations::load(db.clone()).await?,
            attachments: crate::attachments::Attachments::new(db.clone(), runtime.store.clone()),
            runtime,
            skills: Arc::new(crate::skills::Skills::new(db.clone())),
            mcp: crate::mcp::Mcp::new(db.clone(), vault),
            devices: Default::default(),
            browsers: browsers(cdp, browser_vault.clone()),
            setup_code: "TEST".into(),
            args: Arc::new(args),
        });
        Ok(Self { app: root.for_owner(PRIMARY), root, browser_vault, _dir: dir })
    }
}
