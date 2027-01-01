//! Trusted composition boundary. Consumers receive typed capabilities, not raw storage access.
mod connectors;
mod domain;
use crate::{seal::Sealer, store::Store};
use anyhow::Result;
use axum::http::StatusCode;
pub use connectors::{
    browser::{BrowserVault, Profile, Profiles},
    fetch::Http,
    net::Sockets,
    origin::{credential_origin, tls_origin},
    proxy::{ProviderPart, llm_stream_client},
};
use connectors::{oauth, provider, proxy};
use domain::{expression, seal, store};
use proxy::origin_of;

use std::{collections::BTreeMap, path::PathBuf, sync::Arc, time::Duration};
use tracing::warn;
use unum_proto::vault::{ProxyRequest, ProxyResponse, PutSecret, SecretInfo, SecretKind};
use uuid::Uuid;
#[derive(Clone)]
pub struct Vault(Arc<App>);
#[derive(Clone)]
struct App {
    store: Store,
    http: reqwest::Client,
    llm: reqwest::Client,
    flows: Arc<oauth::Flows>,
    providers: Arc<provider::Flows>,
    /// Serializes refreshes so two requests do not spend one refresh token.
    refreshing: Arc<tokio::sync::Mutex<()>>,
    /// Serializes creating the first browser profile of an account.
    profiles: Arc<tokio::sync::Mutex<()>>,
}

#[derive(Debug, thiserror::Error)]
#[error("{1}")]
pub struct ApiError(pub StatusCode, String);
impl From<anyhow::Error> for ApiError {
    fn from(_: anyhow::Error) -> Self {
        warn!("vault operation failed");
        Self(StatusCode::INTERNAL_SERVER_ERROR, "vault error".into())
    }
}

fn not_found() -> ApiError {
    ApiError(StatusCode::NOT_FOUND, "no such secret".into())
}

// ---------------------------------------------------------------------------
fn hints(req: &PutSecret) -> Result<Vec<String>, ApiError> {
    let bad = || {
        ApiError(
            StatusCode::BAD_REQUEST,
            "invalid related address; expected HTTP(S) or TLS host and port".into(),
        )
    };
    if req.origins.len() > 64 {
        return Err(ApiError(StatusCode::BAD_REQUEST, "at most 64 related addresses".into()));
    }
    let mut out = Vec::new();
    for raw in &req.origins {
        if raw.len() > 2048 {
            return Err(bad());
        }
        let value = credential_origin(req.kind, raw.trim()).ok_or_else(bad)?;
        if !out.contains(&value) {
            out.push(value);
        }
    }
    Ok(out)
}
fn validate(req: &PutSecret) -> Result<(), ApiError> {
    let bad = |m: &str| ApiError(StatusCode::BAD_REQUEST, m.into());
    if req.kind == SecretKind::BrowserState {
        return Err(bad("browser data is not a credential"));
    }
    if req.kind == SecretKind::OAuth && req.fields.contains_key(provider::MARKER) {
        return Err(bad("reserved provider field"));
    }
    if req.name.trim().is_empty() {
        return Err(bad("name is required"));
    }
    if req.kind == SecretKind::Login
        && req.fields.keys().any(|k| !matches!(k.as_str(), "username" | "email" | "user" | "password"))
    {
        return Err(bad("only a username and password can be saved for a sign-in"));
    }
    if req.fields.is_empty() || req.fields.values().all(|v| v.is_empty()) {
        return Err(bad("at least one field is required"));
    }
    if !matches!(req.kind, SecretKind::Login | SecretKind::ApiToken) {
        return Err(bad("use the relevant provider to manage this credential"));
    }
    Ok(())
}

impl App {
    fn scoped(&self, owner: Uuid) -> Arc<Self> {
        Arc::new(Self { store: self.store.scoped(owner), ..self.clone() })
    }
}

impl Vault {
    pub fn scoped(&self, owner: Uuid) -> Self {
        Self(self.0.scoped(owner))
    }

    pub fn on_change(&self, notify: impl Fn() + Send + Sync + 'static) {
        let owner = self.0.store.owner;
        self.on_owner_change(move |changed| {
            if changed == owner {
                notify()
            }
        });
    }

    /// Install the server's single metadata invalidation hook before serving requests.
    pub fn on_owner_change(&self, notify: impl Fn(Uuid) + Send + Sync + 'static) {
        assert!(self.0.store.on_change.set(Box::new(notify)).is_ok());
    }

    pub async fn open(
        data_dir: PathBuf,
        database_url: Option<String>,
        key_file: Option<PathBuf>,
    ) -> Result<(Self, BrowserVault)> {
        #[cfg(any(test, feature = "test-postgres"))]
        let database_url = match database_url.filter(|u| !u.trim().is_empty()) {
            Some(url) => Some(url),
            None => Some(unum_test_db::for_path(&data_dir.join("vault")).await?),
        };
        let url = database_url
            .filter(|v| v.starts_with("postgres://") || v.starts_with("postgresql://"))
            .ok_or_else(|| anyhow::anyhow!("Vault requires PostgreSQL"))?;
        let sealer = match &key_file {
            Some(path) => Sealer::from_key_file(path, false)?,
            None => Sealer::from_key_file(&data_dir.join("master.key"), true)?,
        };
        let store = Store::connect(&url, sealer).await?;
        let app = Arc::new(App {
            store,
            http: reqwest::Client::builder()
                .timeout(Duration::from_secs(120))
                // A redirect to another origin would carry the secret headers
                // there; the caller follows redirects itself if it wants to.
                .redirect(reqwest::redirect::Policy::none())
                .build()?,
            llm: llm_stream_client()?,
            flows: Arc::default(),
            providers: Arc::default(),
            refreshing: Arc::default(),
            profiles: Arc::default(),
        });
        Ok((Self(app.clone()), BrowserVault(app, None)))
    }
    /// Installation-only Connect initialization. The caller verifies consent and
    /// authorizes creation only for a pristine Core database. No master-key access.
    pub async fn with_connect_keys<T>(
        &self,
        allow_create: bool,
        initialize: impl FnOnce(&[u8; 32], &[u8; 32]) -> Result<T>,
    ) -> Result<T> {
        self.0.store.with_connect_keys(allow_create, initialize).await
    }

    pub async fn list(&self) -> Result<Vec<SecretInfo>, ApiError> {
        Ok(self.0.store.list().await?)
    }
    pub async fn info(&self, id: Uuid) -> Result<SecretInfo, ApiError> {
        self.0.store.info(id).await?.filter(|s| s.kind != SecretKind::BrowserState).ok_or_else(not_found)
    }
    pub async fn create(&self, req: &PutSecret) -> Result<SecretInfo, ApiError> {
        validate(req)?;
        Ok(self.0.store.create(req.kind, req.name.trim(), None, &hints(req)?, &req.fields).await?)
    }
    pub async fn promote_draft(&self, id: Uuid, name: &str) -> Result<bool, ApiError> {
        Ok(self.0.store.promote(id, name).await?)
    }
    /// Never deletes a credential that was promoted.
    pub async fn discard_draft(&self, id: Uuid) -> Result<bool, ApiError> {
        Ok(self.0.store.discard_draft(id).await?)
    }
    /// `(owner, id)` of every draft, for cleanup after a restart.
    pub async fn drafts(&self) -> Result<Vec<(Uuid, Uuid)>, ApiError> {
        Ok(self.0.store.drafts().await?)
    }
    pub async fn replace(&self, id: Uuid, req: &PutSecret) -> Result<SecretInfo, ApiError> {
        self.replace_checked(id, req, None).await
    }

    pub async fn listed(&self, id: Uuid) -> Result<SecretInfo, ApiError> {
        self.0.store.listed(id).await?.ok_or_else(not_found)
    }

    // The single server shares the refresh lock across scoped Vault handles.
    // Keep it from version check through write, including OAuth rotation.
    async fn check_edit(&self, id: Uuid, expected: Option<u64>) -> Result<(), ApiError> {
        let current = self.listed(id).await?;
        if expected.is_some_and(|at| at != current.updated_at) {
            return Err(ApiError(StatusCode::CONFLICT, "credential changed; reload before editing".into()));
        }
        Ok(())
    }

    pub async fn replace_checked(
        &self,
        id: Uuid,
        req: &PutSecret,
        expected: Option<u64>,
    ) -> Result<SecretInfo, ApiError> {
        let _guard = self.guard_replace(id).await?;
        self.check_edit(id, expected).await?;
        validate(req)?;
        self.0
            .store
            .replace(id, req.kind, req.name.trim(), None, &hints(req)?, &req.fields)
            .await?
            .ok_or_else(not_found)
    }

    /// Editing suggestions never touches encrypted fields, registration, or user grants.
    pub async fn update_hints(
        &self,
        id: Uuid,
        req: &PutSecret,
        expected: Option<u64>,
    ) -> Result<SecretInfo, ApiError> {
        let _guard = self.0.refreshing.lock().await;
        self.check_edit(id, expected).await?;
        let current = self.listed(id).await?;
        if req.kind != current.kind || req.name.trim().is_empty() || !req.fields.is_empty() {
            return Err(ApiError(
                StatusCode::BAD_REQUEST,
                "only a name and related addresses may change".into(),
            ));
        }
        self.0
            .store
            .update_metadata(id, &hints(req)?, Some(current.updated_at), Some(req.name.trim()))
            .await?
            .ok_or_else(|| ApiError(StatusCode::CONFLICT, "credential changed; reload before editing".into()))
    }

    pub async fn rename(&self, id: Uuid, name: &str, expected: u64) -> Result<SecretInfo, ApiError> {
        let _guard = self.0.refreshing.lock().await;
        self.check_edit(id, Some(expected)).await?;
        let name = name.trim();
        if name.is_empty() {
            return Err(ApiError(StatusCode::BAD_REQUEST, "name is required".into()));
        }
        self.0.store.rename(id, name).await?.ok_or_else(not_found)
    }

    pub async fn delete(&self, id: Uuid) -> Result<(), ApiError> {
        self.delete_checked(id, None).await
    }

    pub async fn delete_checked(&self, id: Uuid, expected: Option<u64>) -> Result<(), ApiError> {
        let _guard = self.0.refreshing.lock().await;
        self.check_edit(id, expected).await?;
        if self.0.store.delete(id).await? { Ok(()) } else { Err(not_found()) }
    }
    pub fn proxy_client(&self) -> proxy::ProxyClient<'_> {
        proxy::ProxyClient(&self.0)
    }
    pub fn browser_logins(&self) -> connectors::browser::Logins<'_> {
        connectors::browser::Logins(&self.0)
    }
    pub fn oauth(&self) -> oauth::Client<'_> {
        oauth::Client(self)
    }
    pub fn accounts(&self) -> provider::Accounts<'_> {
        provider::Accounts(&self.0)
    }
}
