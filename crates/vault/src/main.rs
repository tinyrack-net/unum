//! agent-vault: sealed secret storage.
//!
//! * Secrets are sealed with a master key that only this process holds (a key
//!   file in local development; a device-wrapped key is planned).
//! * The API returns ids and metadata only. No endpoint returns a secret
//!   value. A secret is opened inside the vault to act on the caller's behalf:
//!   `POST /proxy` sends an HTTP request with headers built from the secret to
//!   the secret's own origin.
//! * Every use is recorded in `secret_uses`.
//! * browser-hub has its own token for `/browser/*` (see `browser.rs`).
//!
//! Runs on the internal network next to core; nothing else can reach it.

mod browser;
mod fetch;
mod oauth;
mod seal;
mod store;

use std::{collections::BTreeMap, net::SocketAddr, path::PathBuf, sync::Arc, time::Duration};

use agent_proto::vault::{ProxyRequest, ProxyResponse, PutSecret, SecretInfo, SecretKind, VaultError};
use anyhow::Result;
use axum::{
    Json, Router,
    extract::{Path, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use clap::Parser;
use subtle::ConstantTimeEq;
use tracing::{info, warn};
use uuid::Uuid;

use crate::{seal::Sealer, store::Store};

#[derive(Debug, Parser)]
#[command(version, about = "AGENT vault")]
struct Args {
    #[arg(long, env = "VAULT_LISTEN", default_value = "0.0.0.0:7200")]
    listen: SocketAddr,
    #[arg(long, env = "VAULT_DATA_DIR", default_value = "./data/vault")]
    data_dir: PathBuf,
    /// `sqlite:///...` or `postgres://...`. Defaults to a SQLite file in the
    /// data directory.
    #[arg(long, env = "VAULT_DATABASE_URL", hide_env_values = true)]
    database_url: Option<String>,
    /// 32-byte master key file. Created on first start when missing.
    #[arg(long, env = "VAULT_KEY_FILE")]
    key_file: Option<PathBuf>,
    /// Bearer token core uses to call the vault.
    #[arg(long, env = "VAULT_API_TOKEN", hide_env_values = true)]
    api_token: String,
    /// Bearer token browser-hub uses; it reaches only `/browser/*`.
    #[arg(long, env = "VAULT_BROWSER_TOKEN", hide_env_values = true)]
    browser_token: Option<String>,
}

struct App {
    store: Store,
    token: String,
    browser_token: Option<String>,
    http: reqwest::Client,
    flows: oauth::Flows,
    /// Serializes refreshes so two requests do not spend one refresh token.
    refreshing: tokio::sync::Mutex<()>,
}

type AppState = Arc<App>;

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env().unwrap_or_else(|_| "vault=info".into()),
        )
        .init();
    let args = Args::parse();
    let key_file = args.key_file.clone().unwrap_or_else(|| args.data_dir.join("master.key"));
    let sealer = Sealer::from_key_file(&key_file)?;
    let url = args
        .database_url
        .clone()
        .filter(|u| !u.trim().is_empty())
        .unwrap_or_else(|| format!("sqlite://{}", args.data_dir.join("vault.db").display()));
    let store = Store::connect(&url, sealer).await?;
    let app = Arc::new(App {
        store,
        token: args.api_token,
        browser_token: args.browser_token.filter(|t| !t.is_empty()),
        http: reqwest::Client::builder()
            .timeout(Duration::from_secs(120))
            // A redirect to another origin would carry the secret headers
            // there; the caller follows redirects itself if it wants to.
            .redirect(reqwest::redirect::Policy::none())
            .build()?,
        flows: oauth::Flows::default(),
        refreshing: tokio::sync::Mutex::new(()),
    });
    let router = Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .route("/secrets", get(list).post(create))
        .route("/secrets/{id}", get(info_one).put(replace).delete(remove))
        .route("/proxy", post(proxy))
        .route("/fetch", post(fetch::get))
        .route("/download", post(fetch::download))
        .route("/oauth/start", post(oauth_start))
        .route("/oauth/finish", post(oauth_finish))
        .route("/browser/fill", post(browser::fill))
        .route("/browser/public", post(fetch::public_page))
        .route("/browser/state", get(browser::get_state).put(browser::put_state))
        .with_state(app);
    let listener = tokio::net::TcpListener::bind(args.listen).await?;
    info!(addr = %args.listen, "vault listening");
    axum::serve(listener, router).await?;
    Ok(())
}

// ---------------------------------------------------------------------------
// Errors and auth

struct ApiError(StatusCode, String);

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.0, Json(VaultError { error: self.1 })).into_response()
    }
}

impl From<anyhow::Error> for ApiError {
    fn from(e: anyhow::Error) -> Self {
        warn!("vault error: {e:#}");
        Self(StatusCode::INTERNAL_SERVER_ERROR, "vault error".into())
    }
}

fn authorize(app: &App, headers: &HeaderMap) -> Result<(), ApiError> {
    let given = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .unwrap_or("");
    if given.as_bytes().ct_eq(app.token.as_bytes()).into() {
        Ok(())
    } else {
        Err(ApiError(StatusCode::UNAUTHORIZED, "unauthorized".into()))
    }
}

fn not_found() -> ApiError {
    ApiError(StatusCode::NOT_FOUND, "no such secret".into())
}

// ---------------------------------------------------------------------------
// Secrets

async fn list(State(app): State<AppState>, headers: HeaderMap) -> Result<Json<Vec<SecretInfo>>, ApiError> {
    authorize(&app, &headers)?;
    Ok(Json(app.store.list().await?))
}

async fn info_one(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<Uuid>,
) -> Result<Json<SecretInfo>, ApiError> {
    authorize(&app, &headers)?;
    app.store.info(id).await?.map(Json).ok_or_else(not_found)
}

fn validate(req: &PutSecret) -> Result<String, ApiError> {
    let bad = |m: &str| ApiError(StatusCode::BAD_REQUEST, m.into());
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
    origin_of(&req.origin).ok_or_else(|| bad("origin must be an http(s) URL"))
}

async fn create(
    State(app): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<PutSecret>,
) -> Result<Json<SecretInfo>, ApiError> {
    authorize(&app, &headers)?;
    let origin = validate(&req)?;
    Ok(Json(app.store.create(req.kind, req.name.trim(), &origin, &req.fields).await?))
}

async fn replace(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<Uuid>,
    Json(req): Json<PutSecret>,
) -> Result<Json<SecretInfo>, ApiError> {
    authorize(&app, &headers)?;
    let origin = validate(&req)?;
    app.store
        .replace(id, req.kind, req.name.trim(), &origin, &req.fields)
        .await?
        .map(Json)
        .ok_or_else(not_found)
}

async fn remove(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    authorize(&app, &headers)?;
    if app.store.delete(id).await? { Ok(StatusCode::NO_CONTENT) } else { Err(not_found()) }
}

// ---------------------------------------------------------------------------
// Proxy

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

async fn proxy(
    State(app): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<ProxyRequest>,
) -> Result<Response, ApiError> {
    authorize(&app, &headers)?;
    let stream = req.stream;
    let resp = proxied(&app, req).await?;
    let status = resp.status().as_u16();
    let headers: BTreeMap<String, String> = resp
        .headers()
        .iter()
        .filter_map(|(k, v)| Some((k.to_string(), v.to_str().ok()?.to_string())))
        .collect();
    if stream {
        // The response is passed through as it arrives: status and headers
        // as one JSON line, then the body bytes. A legacy MCP server sends
        // questions on an open event stream and waits for the answer.
        let head = serde_json::to_vec(&ProxyResponse { status, headers, body: String::new() })
            .map_err(anyhow::Error::from)?;
        let head = futures::stream::once(async move {
            let mut h = head;
            h.push(b'\n');
            Ok::<_, std::io::Error>(axum::body::Bytes::from(h))
        });
        let body = futures::StreamExt::map(resp.bytes_stream(), |r| r.map_err(std::io::Error::other));
        return Ok(axum::body::Body::from_stream(futures::StreamExt::chain(head, body)).into_response());
    }
    let body = resp.text().await.unwrap_or_default();
    Ok(Json(ProxyResponse { status, headers, body }).into_response())
}

/// Opens the secret, checks where it may go, and sends the request.
async fn proxied(app: &App, req: ProxyRequest) -> Result<reqwest::Response, ApiError> {
    let bad = |m: String| ApiError(StatusCode::BAD_REQUEST, m);
    let Some(mut secret) = app.store.open(req.secret).await? else { return Err(not_found()) };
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
        // Tokens are bound to the MCP server URL, not just its origin.
        if secret.fields.get("resource").is_some_and(|r| !req.url.starts_with(r.trim_end_matches('/'))) {
            return Err(ApiError(StatusCode::FORBIDDEN, "this token is for another server".into()));
        }
        if oauth::needs_refresh(&secret.fields) {
            let _guard = app.refreshing.lock().await;
            // Another request may have refreshed while this one waited.
            if let Some(fresh) = app.store.open(req.secret).await? {
                secret = fresh;
            }
            if oauth::needs_refresh(&secret.fields) {
                oauth::refresh(&app.http, &mut secret.fields)
                    .await
                    .map_err(|e| ApiError(StatusCode::UNAUTHORIZED, format!("{e:#}")))?;
                app.store.update_fields(req.secret, secret.kind, &secret.fields).await?;
            }
        }
        secret_headers.entry("Authorization".into()).or_insert_with(|| "Bearer {access_token}".into());
    }
    let method = reqwest::Method::from_bytes(req.method.as_bytes()).map_err(|_| bad("bad method".into()))?;
    let mut builder = app.http.request(method, &req.url);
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

// ---------------------------------------------------------------------------
// OAuth

async fn oauth_start(
    State(app): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<oauth::StartRequest>,
) -> Result<Json<oauth::StartResponse>, ApiError> {
    authorize(&app, &headers)?;
    app.flows.start(req).map(Json).map_err(|e| ApiError(StatusCode::BAD_REQUEST, format!("{e:#}")))
}

/// Exchanges the code and seals the tokens. Returns the secret's metadata.
async fn oauth_finish(
    State(app): State<AppState>,
    headers: HeaderMap,
    Json(f): Json<oauth::FinishRequest>,
) -> Result<Json<SecretInfo>, ApiError> {
    authorize(&app, &headers)?;
    let flow = app.flows.take(&f.state).ok_or_else(|| {
        ApiError(StatusCode::BAD_REQUEST, "this sign-in expired or was already used".into())
    })?;
    let fields = oauth::finish(&app.http, &flow, &f)
        .await
        .map_err(|e| ApiError(StatusCode::BAD_REQUEST, format!("{e:#}")))?;
    let origin = origin_of(&flow.req.resource)
        .ok_or_else(|| ApiError(StatusCode::BAD_REQUEST, "bad resource".into()))?;
    let info = match flow.req.replace {
        Some(id) => app
            .store
            .replace(id, SecretKind::OAuth, &flow.req.name, &origin, &fields)
            .await?
            .ok_or_else(not_found)?,
        None => app.store.create(SecretKind::OAuth, &flow.req.name, &origin, &fields).await?,
    };
    app.store.record_use(info.id, "oauth", &flow.req.resource).await?;
    Ok(Json(info))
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
