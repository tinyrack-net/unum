//! Authorization and ephemeral views over the server's shared managers.
//! Only in-flight requests, sockets and jobs hold a strong lease. Creating an
//! account never allocates a lease, starts a task or opens a database.
use crate::{App, PRIMARY, api, db::Db, store::Store};
use anyhow::Result;
use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex, Weak},
};
use tokio::sync::{broadcast, watch};
use uuid::Uuid;

pub(crate) struct Accounts {
    pub db: Db,
    pub write: tokio::sync::Mutex<()>,
    leases: Mutex<Leases>,
}
#[derive(Default)]
struct Leases {
    disabled: HashSet<Uuid>,
    live: HashMap<Uuid, Weak<Signals>>,
}
struct Signals {
    active: watch::Sender<bool>,
    context: watch::Sender<()>,
    revocations: watch::Sender<()>,
    archives: broadcast::Sender<()>,
}
impl Accounts {
    pub async fn load(store: &Store, auth: &api::oidc::Auth) -> Result<Arc<Self>> {
        let db = store.db.clone();
        api::accounts::bootstrap(&db, &std::env::var("CORE_INITIAL_EMAIL").unwrap_or_default()).await?;
        // No account scan or per-account initialization at boot. Only disabled
        // owners and owners with sessions require reconciliation.
        let mut leases = Leases::default();
        for id in sqlx::query_scalar::<_, String>("SELECT id FROM accounts WHERE status='disabled'")
            .fetch_all(&db.pool)
            .await?
        {
            leases.disabled.insert(id.parse()?);
        }
        // A configured server is never claimable through a new login. On
        // upgrade retain the old admin binding only with persisted proof.
        let issuer = auth.issuer().unwrap_or("");
        if !issuer.is_empty() && store.is_configured().await? {
            sqlx::query(
                "INSERT INTO oidc_identities(identity_hash,issuer,owner_id)
                SELECT MIN(identity_hash),$1,owner_id FROM sessions
                WHERE owner_id=$2 AND identity_hash IS NOT NULL
                GROUP BY owner_id HAVING COUNT(DISTINCT identity_hash)=1
                ON CONFLICT(owner_id) DO NOTHING",
            )
            .bind(issuer)
            .bind(PRIMARY.to_string())
            .execute(&db.pool)
            .await?;
        }
        let primary: Option<String> =
            sqlx::query_scalar("SELECT identity_hash FROM oidc_identities WHERE issuer=$1 AND owner_id=$2")
                .bind(issuer)
                .bind(PRIMARY.to_string())
                .fetch_optional(&db.pool)
                .await?;
        if store.is_configured().await? && !auth.password() {
            anyhow::ensure!(sqlx::query("SELECT 1 FROM accounts a JOIN oidc_identities i ON a.id=i.owner_id WHERE a.role='admin' AND a.status='active' AND i.issuer=$1")
                .bind(issuer).fetch_optional(&db.pool).await?.is_some(),"No active administrator linked to this issuer. Verify the issuer. For an unbound legacy administrator only, stop the server and use --restore-legacy-oidc-admin. Do not reset data.");
        }
        store.apply_auth_policy(auth.password(), primary.as_deref()).await?;
        // Turning off signup leaves existing bindings usable. Changing issuer
        // or disabling OIDC invalidates sessions but preserves the bindings.
        sqlx::query(
            "DELETE FROM sessions WHERE owner_id<>$1 AND (
            (identity_hash IS NULL AND $2=0) OR
            (identity_hash IS NOT NULL AND NOT EXISTS (
              SELECT 1 FROM oidc_identities i WHERE i.owner_id=sessions.owner_id
              AND i.identity_hash=sessions.identity_hash AND i.issuer=$3)))",
        )
        .bind(PRIMARY.to_string())
        .bind(i32::from(auth.password()))
        .bind(auth.issuer().unwrap_or(""))
        .execute(&db.pool)
        .await?;
        Ok(Arc::new(Self { db, write: Default::default(), leases: Mutex::new(leases) }))
    }
    fn acquire(&self, id: Uuid) -> Arc<Signals> {
        let mut leases = self.leases.lock().unwrap();
        if let Some(live) = leases.live.get(&id).and_then(Weak::upgrade) {
            return live;
        }
        let lease = Arc::new(Signals {
            active: watch::channel(!leases.disabled.contains(&id)).0,
            context: watch::channel(()).0,
            revocations: watch::channel(()).0,
            archives: broadcast::Sender::new(1),
        });
        leases.live.insert(id, Arc::downgrade(&lease));
        lease
    }
    pub fn set_active(&self, owner: Uuid, enabled: bool) {
        let mut leases = self.leases.lock().unwrap();
        if enabled {
            leases.disabled.remove(&owner);
        } else {
            leases.disabled.insert(owner);
        }
        if let Some(lease) = leases.live.get(&owner).and_then(Weak::upgrade) {
            lease.active.send_replace(enabled);
        }
    }
}

// No Deref to App: an omitted scope must not silently reach primary data.
pub struct UserScope {
    root: Arc<App>,
    pub(crate) accounts: Arc<Accounts>,
    pub(crate) owner: Uuid,
    pub(crate) active: watch::Sender<bool>,
    signals: Arc<Signals>,
    pub(crate) diagnostics: crate::diagnostics::Diagnostics,
    pub(crate) auth: Arc<api::oidc::Auth>,
    pub(crate) args: Arc<crate::Args>,
    pub(crate) setup_code: Arc<str>,
    pub(crate) drafts: Arc<api::connections::Drafts>,
    pub store: Store,
    pub models: crate::llm::catalog::Catalog,
    pub conversations: crate::chat::Conversations,
    pub attachments: crate::attachments::Attachments,
    pub projects: crate::projects::Projects,
    pub skills: Arc<crate::skills::Skills>,
    pub runtime: Arc<crate::runtime::Resources>,
    pub hub: env_hub::Environments,
    pub vault: vault::Vault,
    pub mcp: crate::mcp::Mcp,
    pub browsers: crate::browser::Browsers,
    pub devices: crate::devices::Devices,
}
impl Drop for UserScope {
    fn drop(&mut self) {
        let mut leases = self.accounts.leases.lock().unwrap();
        if Arc::strong_count(&self.signals) == 1 {
            leases.live.remove(&self.owner);
        }
    }
}
impl UserScope {
    pub(crate) fn for_owner(&self, owner: Uuid) -> Arc<Self> {
        self.root.for_owner(owner)
    }
    pub(crate) fn is_active(&self) -> bool {
        *self.active.borrow()
    }
    pub(crate) fn archives(&self) -> &broadcast::Sender<()> {
        &self.signals.archives
    }
    pub(crate) fn context_updates(&self) -> &watch::Sender<()> {
        &self.signals.context
    }
}
impl App {
    pub(crate) fn for_owner(self: &Arc<Self>, owner: Uuid) -> Arc<UserScope> {
        let signals = self.accounts.acquire(owner);
        let mut store = self.store.scoped(owner);
        store.revocations = signals.revocations.clone();
        let conversations = self.conversations.scoped(owner);
        let projects = crate::projects::Projects::new(store.db.clone(), conversations.sidebar.clone());
        Arc::new(UserScope {
            root: self.clone(),
            owner,
            accounts: self.accounts.clone(),
            active: signals.active.clone(),
            signals,
            diagnostics: self.diagnostics.scoped(owner),
            auth: self.auth.clone(),
            args: self.args.clone(),
            setup_code: self.setup_code.clone(),
            drafts: self.drafts.clone(),
            store,
            conversations,
            projects,
            attachments: self.attachments.scoped(owner),
            models: self.models.scoped(owner),
            skills: Arc::new(self.skills.scoped(owner)),
            runtime: Arc::new(self.runtime.scoped(owner)),
            hub: self.hub.scoped(owner),
            vault: self.vault.scoped(owner),
            mcp: self.mcp.scoped(owner),
            browsers: self.browsers.scoped(owner),
            devices: self.devices.scoped(owner),
        })
    }
    async fn clean(&self) -> Result<()> {
        self.drafts.expire(&self.store, &self.vault).await;
        let owners:Vec<String>=sqlx::query_scalar("SELECT DISTINCT owner_id FROM conversations WHERE archived_at IS NOT NULL UNION SELECT DISTINCT owner_id FROM attachments").fetch_all(&self.store.db.pool).await?;
        for id in owners {
            let owner = id.parse()?;
            match self.conversations.scoped(owner).expire_archives().await {
                Ok(0) => (),
                Ok(_) => {
                    if let Some(lease) =
                        self.accounts.leases.lock().unwrap().live.get(&owner).and_then(Weak::upgrade)
                    {
                        let _ = lease.archives.send(());
                    }
                }
                Err(e) => tracing::warn!("archive cleanup: {e}"),
            }
            if let Err(e) = self.attachments.scoped(owner).expire().await {
                tracing::warn!("attachment cleanup: {e}");
            }
        }
        Ok(())
    }
    pub(crate) fn start_maintenance(self: &Arc<Self>) {
        for owner in &self.accounts.leases.lock().unwrap().disabled {
            self.hub.scoped(*owner).set_account_active(false);
        }
        let app = self.clone();
        tokio::spawn(async move {
            loop {
                if let Err(e) = app.clean().await {
                    tracing::warn!("retention: {e}");
                }
                tokio::time::sleep(std::time::Duration::from_secs(30)).await;
            }
        });
        let db = self.store.db.clone();
        tokio::spawn(async move {
            if let Err(e) = backfill_all(&db).await {
                tracing::warn!("search indexing: {e}");
            }
        });
    }
}

async fn backfill_all(db: &Db) -> Result<()> {
    let owners: Vec<String> = sqlx::query_scalar(
        "SELECT DISTINCT owner_id FROM conversation_entries WHERE stream='items' AND search_text IS NULL",
    )
    .fetch_all(&db.pool)
    .await?;
    for owner in owners {
        crate::chat::search::backfill(&db.scoped(owner.parse()?)).await?;
    }
    Ok(())
}
