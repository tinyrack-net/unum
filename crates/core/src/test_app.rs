//! Synthetic application backed by one isolated PostgreSQL test database.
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
    Browsers::from_config(Some(mode), url, vault, Duration::from_secs(600))
}

impl TestApp {
    pub(crate) async fn new() -> Result<Self> {
        Self::open(&unum_test_db::fresh().await?, None).await
    }

    pub(crate) async fn open(database: &str, cdp: Option<String>) -> Result<Self> {
        Box::pin(Self::build(tempfile::tempdir()?, database, cdp, None)).await
    }

    /// Give tests a stable identity across pool replacement and cancellation.
    pub(crate) async fn on_disk(cdp: Option<String>) -> Result<Self> {
        let dir = tempfile::tempdir()?;
        let database = unum_test_db::for_path(&dir.path().join("core.db")).await?;
        Box::pin(Self::build(dir, &database, cdp, None)).await
    }

    pub(crate) async fn external_setup(port: u16) -> Result<Self> {
        let dir = tempfile::tempdir()?;
        let database = unum_test_db::for_path(&dir.path().join("core.db")).await?;
        Box::pin(Self::build(dir, &database, None, Some(port))).await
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
        let key = data.join("vault-test.key");
        std::fs::write(&key, [0x5au8; 32])?;
        let (vault, browser_vault) =
            vault::Vault::open(data.join("vault"), Some(database.to_owned()), Some(key)).await?;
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
            hub: env_hub::Environments::open(data.join("environments"), Some(database)).await?,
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
