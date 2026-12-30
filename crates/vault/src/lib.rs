//! Sealed storage. Only the browser receives the separate sign-in capability.
mod browser;
mod fetch;
mod net;
mod oauth;
mod origin;
mod provider;
mod seal;
mod store;
use crate::{seal::Sealer, store::Store};
use anyhow::Result;
use axum::http::StatusCode;
pub use browser::{BrowserVault, Profile, Profiles};
pub use net::Sockets;
pub use origin::{credential_origin, tls_origin};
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
    fn from(e: anyhow::Error) -> Self {
        warn!("vault error: {e:#}");
        Self(StatusCode::INTERNAL_SERVER_ERROR, "vault error".into())
    }
}

fn not_found() -> ApiError {
    ApiError(StatusCode::NOT_FOUND, "no such secret".into())
}

// ---------------------------------------------------------------------------
fn validate(req: &PutSecret) -> Result<String, ApiError> {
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
    credential_origin(req.kind, &req.origin)
        .ok_or_else(|| bad("expected an http(s) URL or, for login/api_token only, tls://hostname:port"))
}

/// `scheme://host[:port]`, lowercased, or None for anything but http(s).
fn origin_of(url: &str) -> Option<String> {
    let url = reqwest::Url::parse(url.trim()).ok()?;
    if !matches!(url.scheme(), "http" | "https") || url.host_str().is_none() {
        return None;
    }
    Some(url.origin().ascii_serialization())
}

/// Fills `{field}` placeholders. Unknown placeholders are an error rather than
/// being sent literally.
fn render(template: &str, fields: &BTreeMap<String, String>) -> Result<String, String> {
    let mut out = String::new();
    let mut rest = template;
    while let Some(start) = rest.find('{') {
        out.push_str(&rest[..start]);
        let Some(end) = rest[start..].find('}') else { return Err("unclosed placeholder".into()) };
        let name = &rest[start + 1..start + end];
        out.push_str(fields.get(name).ok_or_else(|| format!("the secret has no field `{name}`"))?);
        rest = &rest[start + end + 1..];
    }
    out.push_str(rest);
    Ok(out)
}

/// Shared by direct and credentialed inference. The read deadline covers response
/// headers and resets on each read, including SSE heartbeats. No total deadline.
pub fn llm_stream_client() -> reqwest::Result<reqwest::Client> {
    reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(15))
        .read_timeout(Duration::from_secs(300))
        .build()
}

/// Opens the secret, checks where it may go, and sends the request.
async fn proxied(
    app: &App,
    http: &reqwest::Client,
    req: ProxyRequest,
) -> Result<reqwest::Response, ApiError> {
    let bad = |m: String| ApiError(StatusCode::BAD_REQUEST, m);
    let Some(mut secret) = app.store.open(req.secret).await? else { return Err(not_found()) };
    if secret.kind == SecretKind::BrowserState {
        return Err(not_found());
    }
    // The secret only goes to the origin it was stored for.
    let target = origin_of(&req.url).ok_or_else(|| bad("url must be an http(s) URL".into()))?;
    if target != secret.origin {
        return Err(ApiError(
            StatusCode::FORBIDDEN,
            format!("this secret is bound to {} and cannot be sent to {target}", secret.origin),
        ));
    }
    let mut secret_headers = req.secret_headers.clone();
    if secret.kind == SecretKind::OAuth {
        let provider = provider::validate(&secret, &req)?;
        if oauth::needs_refresh(&secret.fields) {
            let _guard = app.refreshing.lock().await;
            secret = app.store.open(req.secret).await?.ok_or_else(not_found)?;
            if secret.kind != SecretKind::OAuth
                || secret.origin != target
                || provider::validate(&secret, &req)? != provider
            {
                return Err(not_found());
            }
            if oauth::needs_refresh(&secret.fields) {
                if let Some(vendor) = provider {
                    vendor.refresh(app, &mut secret.fields).await.map_err(|e| {
                        if e.is::<provider::Unavailable>() {
                            return ApiError(StatusCode::BAD_GATEWAY, "provider unavailable".into());
                        }
                        ApiError(StatusCode::UNAUTHORIZED, "provider refresh failed; reconnect".into())
                    })?;
                } else {
                    oauth::refresh(&app.http, &mut secret.fields)
                        .await
                        .map_err(|e| ApiError(StatusCode::UNAUTHORIZED, format!("{e:#}")))?;
                }
                app.store.update_fields(req.secret, secret.kind, &secret.fields).await?;
            }
        }
        if let Some(vendor) = provider {
            #[cfg_attr(not(any(test, feature = "mock")), expect(unused_mut))]
            let mut request = vendor.request(http, &req, &secret.fields)?;
            #[cfg(any(test, feature = "mock"))]
            if let Some(base) = app.providers.mock.get() {
                let url = request.url().as_str().replacen(vendor.resource, base, 1);
                *request.url_mut() = url.parse().expect("mock URL");
            }
            app.store.record_use(req.secret, "proxy", vendor.resource).await?;
            return http
                .execute(request)
                .await
                .map_err(|_| ApiError(StatusCode::BAD_GATEWAY, "provider request failed".into()));
        }
        secret_headers.entry("Authorization".into()).or_insert_with(|| "Bearer {access_token}".into());
    }
    let method = reqwest::Method::from_bytes(req.method.as_bytes()).map_err(|_| bad("bad method".into()))?;
    let mut builder = http.request(method, &req.url);
    for (k, v) in &req.headers {
        builder = builder.header(k, v);
    }
    for (k, template) in &secret_headers {
        let value = render(template, &secret.fields).map_err(bad)?;
        builder = builder.header(k, value);
    }
    if let Some(body) = req.body {
        builder = builder.body(body);
    }
    app.store.record_use(req.secret, "proxy", &req.url).await?;
    builder.send().await.map_err(|e| ApiError(StatusCode::BAD_GATEWAY, format!("request failed: {e}")))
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
        let sealer = match &key_file {
            Some(path) => Sealer::from_key_file(path, false)?,
            None => Sealer::from_key_file(&data_dir.join("master.key"), true)?,
        };
        let url = database_url
            .filter(|u| !u.trim().is_empty())
            .unwrap_or_else(|| unum_proto::sqlite::url(&data_dir.join("vault.db")));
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
    pub async fn list(&self) -> Result<Vec<SecretInfo>, ApiError> {
        Ok(self.0.store.list().await?)
    }
    pub async fn info(&self, id: Uuid) -> Result<SecretInfo, ApiError> {
        self.0.store.info(id).await?.filter(|s| s.kind != SecretKind::BrowserState).ok_or_else(not_found)
    }
    pub async fn create(&self, req: &PutSecret) -> Result<SecretInfo, ApiError> {
        let origin = validate(req)?;
        Ok(self.0.store.create(req.kind, req.name.trim(), &origin, &req.fields).await?)
    }
    /// Stores the credential of an unsaved connection. It stays unlisted until
    /// [`Self::promote_draft`].
    pub async fn create_draft(&self, req: &PutSecret) -> Result<Uuid, ApiError> {
        let origin = validate(req)?;
        Ok(self.0.store.create_draft(req.kind, req.name.trim(), &origin, &req.fields).await?)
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
        let origin = validate(req)?;
        self.0.store.replace(id, req.kind, req.name.trim(), &origin, &req.fields).await?.ok_or_else(not_found)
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
    pub async fn proxy_stream(
        &self,
        req: &ProxyRequest,
    ) -> Result<(ProxyResponse, reqwest::Response), ApiError> {
        self.proxy_with(&self.0.http, req).await
    }
    /// Only model inference uses the long-lived client, never arbitrary proxy requests.
    pub async fn proxy_llm_stream(
        &self,
        req: &ProxyRequest,
    ) -> Result<(ProxyResponse, reqwest::Response), ApiError> {
        self.proxy_with(&self.0.llm, req).await
    }
    async fn proxy_with(
        &self,
        http: &reqwest::Client,
        req: &ProxyRequest,
    ) -> Result<(ProxyResponse, reqwest::Response), ApiError> {
        let resp = proxied(&self.0, http, req.clone()).await?;
        let status = resp.status().as_u16();
        let headers: BTreeMap<String, String> = resp
            .headers()
            .iter()
            .filter_map(|(k, v)| Some((k.to_string(), v.to_str().ok()?.to_string())))
            .collect();
        Ok((ProxyResponse { status, headers, body: String::new() }, resp))
    }
    pub async fn proxy(&self, req: &ProxyRequest) -> Result<ProxyResponse, ApiError> {
        let (mut info, resp) = self.proxy_stream(req).await?;
        info.body = resp.text().await.unwrap_or_default();
        Ok(info)
    }
    pub async fn oauth_start(&self, req: &oauth::StartRequest) -> Result<oauth::StartResponse, ApiError> {
        if let Some(id) = req.replace {
            self.info(id).await?;
        }
        self.0
            .flows
            .start(self.0.store.owner, req.clone())
            .map_err(|e| ApiError(StatusCode::BAD_REQUEST, format!("{e:#}")))
    }
    pub async fn oauth_finish(&self, f: &oauth::FinishRequest) -> Result<SecretInfo, ApiError> {
        let app = &self.0;
        let flow = app.flows.take(app.store.owner, &f.state).ok_or_else(|| {
            ApiError(StatusCode::BAD_REQUEST, "this sign-in expired or was already used".into())
        })?;
        let fields = oauth::finish(&app.http, &flow, f)
            .await
            .map_err(|e| ApiError(StatusCode::BAD_REQUEST, format!("{e:#}")))?;
        let origin = origin_of(&flow.req.resource)
            .ok_or_else(|| ApiError(StatusCode::BAD_REQUEST, "bad resource".into()))?;
        let info = match flow.req.replace {
            Some(id) => {
                let _guard = self.guard_replace(id).await?;
                app.store
                    .replace(id, SecretKind::OAuth, &flow.req.name, &origin, &fields)
                    .await?
                    .ok_or_else(not_found)?
            }
            None => app.store.create(SecretKind::OAuth, &flow.req.name, &origin, &fields).await?,
        };
        app.store.record_use(info.id, "oauth", &flow.req.resource).await?;
        Ok(info)
    }
}
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn origins_are_normalized() {
        assert_eq!(origin_of("https://GitHub.com/login?x=1").as_deref(), Some("https://github.com"));
        assert_eq!(origin_of("http://localhost:8080/").as_deref(), Some("http://localhost:8080"));
        assert_eq!(origin_of("https://example.com:443/").as_deref(), Some("https://example.com"));
        assert_eq!(origin_of("file:///etc/passwd"), None);
        assert_eq!(origin_of("not a url"), None);
    }

    #[test]
    fn renders_templates_and_rejects_unknown_fields() {
        let fields = BTreeMap::from([("token".to_string(), "abc".to_string())]);
        assert_eq!(render("Bearer {token}", &fields).unwrap(), "Bearer abc");
        assert!(render("Bearer {nope}", &fields).is_err());
        assert!(render("Bearer {token", &fields).is_err());
    }
}
