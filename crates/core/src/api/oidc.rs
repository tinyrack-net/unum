//! OIDC is only an entry point into the existing device session system.
use super::{ApiError, ApiResult, AppState, session_view};
use agent_proto::client::{
    AuthMode, AuthResponse, AuthStatus, OidcApproval, OidcCallback, OidcExchange, OidcResult, OidcStart,
    OidcStarted,
};
use anyhow::{Context, Result, ensure};
use axum::{
    Form, Json,
    extract::{Query, State},
    http::StatusCode,
    response::{Html, IntoResponse, Redirect, Response},
};
use openidconnect::{
    AuthorizationCode, ClientId, ClientSecret, CsrfToken, IssuerUrl, Nonce, PkceCodeChallenge,
    PkceCodeVerifier, RedirectUrl, TokenResponse,
    core::{CoreAuthPrompt, CoreAuthenticationFlow, CoreClient, CoreProviderMetadata},
    reqwest,
};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    env,
    sync::Mutex,
    time::{Duration, Instant},
};

fn random() -> String {
    hex::encode(rand::random::<[u8; 32]>())
}
fn hash(value: &str) -> String {
    hex::encode(Sha256::digest(value))
}
fn denied() -> ApiError {
    ApiError::new(StatusCode::FORBIDDEN, "Sign-in denied or expired")
}
fn unavailable() -> ApiError {
    ApiError::new(StatusCode::BAD_GATEWAY, "Identity provider unavailable")
}
fn required(key: &str) -> Result<String> {
    env::var(key).ok().filter(|s| !s.trim().is_empty()).with_context(|| format!("Missing {key}"))
}
fn validate(url: &str) -> Result<()> {
    let u = reqwest::Url::parse(url)?;
    ensure!(
        u.scheme() == "https"
            || (u.scheme() == "http" && matches!(u.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"))),
        "OIDC requires HTTPS except on loopback"
    );
    ensure!(u.fragment().is_none() && u.username().is_empty() && u.password().is_none(), "Invalid OIDC URL");
    Ok(())
}
struct Provider {
    issuer: IssuerUrl,
    id: ClientId,
    secret: ClientSecret,
    origin: String,
    identity: String,
    http: reqwest::Client,
}
struct Login {
    expires: Instant,
    device: String,
    challenge: String,
    native: bool,
    confirmation: String,
    phase: Phase,
}
enum Phase {
    Waiting { state: String, nonce: Nonce, pkce: PkceCodeVerifier, metadata: Box<CoreProviderMetadata> },
    Checking,
    Approval(String),
    Ready(Option<String>),
    Failed,
}
#[derive(Default)]
struct Transactions {
    starts: Vec<Instant>,
    exchanges: Vec<Instant>,
    logins: HashMap<String, Login>,
    tickets: HashMap<String, Instant>,
}
pub(crate) struct Auth {
    pub(super) status: AuthStatus,
    provider: Option<Provider>,
    transactions: Mutex<Transactions>,
}
impl Auth {
    pub(crate) fn load() -> Result<Self> {
        let mode = match env::var("CORE_AUTH_MODE").as_deref() {
            Err(env::VarError::NotPresent) | Ok("password") => AuthMode::Password,
            Ok("mixed") => AuthMode::Mixed,
            Ok("oidc") => AuthMode::Oidc,
            _ => anyhow::bail!("Invalid CORE_AUTH_MODE"),
        };
        let provider = if mode == AuthMode::Password {
            None
        } else {
            let issuer = required("CORE_OIDC_ISSUER")?;
            validate(&issuer)?;
            let origin = required("CORE_PUBLIC_URL")?.trim_end_matches('/').to_owned();
            validate(&origin)?;
            ensure!(
                reqwest::Url::parse(&origin)?.origin().ascii_serialization() == origin,
                "CORE_PUBLIC_URL must be a canonical origin"
            );
            let subject = required("CORE_OIDC_ALLOWED_SUBJECT")?;
            let secret = std::fs::read_to_string(required("CORE_OIDC_CLIENT_SECRET_FILE")?)?;
            ensure!(!secret.trim().is_empty(), "Empty OIDC secret");
            Some(Provider {
                identity: hash(&format!("{issuer}\0{subject}")),
                issuer: IssuerUrl::new(issuer)?,
                id: ClientId::new(required("CORE_OIDC_CLIENT_ID")?),
                secret: ClientSecret::new(secret.trim().into()),
                origin,
                http: reqwest::Client::builder()
                    .timeout(Duration::from_secs(8))
                    .redirect(reqwest::redirect::Policy::none())
                    .build()?,
            })
        };
        let display_name =
            provider.as_ref().map(|_| env::var("CORE_OIDC_DISPLAY_NAME").unwrap_or_else(|_| "SSO".into()));
        Ok(Self { status: AuthStatus { mode, display_name }, provider, transactions: Default::default() })
    }
    pub(crate) fn password(&self) -> bool {
        self.status.mode != AuthMode::Oidc
    }
    pub(crate) fn identity(&self) -> Option<&str> {
        self.provider.as_ref().map(|p| p.identity.as_str())
    }
    pub(super) fn require_password(&self) -> Result<(), ApiError> {
        self.password().then_some(()).ok_or_else(denied)
    }
    fn lock(&self) -> std::sync::MutexGuard<'_, Transactions> {
        let mut t = self.transactions.lock().unwrap();
        let now = Instant::now();
        t.logins.retain(|_, l| l.expires > now);
        t.tickets.retain(|_, e| *e > now);
        t
    }
    pub(super) fn check_setup(&self, ticket: Option<&str>) -> Result<(), ApiError> {
        if self.password() || ticket.is_some_and(|v| self.lock().tickets.contains_key(v)) {
            Ok(())
        } else {
            Err(denied())
        }
    }
}
macro_rules! client {
    ($p:expr,$metadata:expr) => {
        CoreClient::from_provider_metadata($metadata, $p.id.clone(), Some($p.secret.clone()))
            .set_redirect_uri(RedirectUrl::new(format!("{}/api/auth/oidc/callback", $p.origin)).unwrap())
    };
}

pub(super) async fn start(
    State(app): State<AppState>,
    Json(input): Json<OidcStart>,
) -> ApiResult<OidcStarted> {
    let p = app.auth.provider.as_ref().ok_or_else(denied)?;
    if input.challenge.len() != 64 || !input.challenge.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(denied());
    }
    limit(&mut app.auth.lock().starts, 32)?;
    let metadata =
        CoreProviderMetadata::discover_async(p.issuer.clone(), &p.http).await.map_err(|_| unavailable())?;
    validate(metadata.authorization_endpoint().as_str()).map_err(|_| unavailable())?;
    validate(metadata.token_endpoint().ok_or_else(unavailable)?.as_str()).map_err(|_| unavailable())?;
    let client = client!(p, metadata.clone());
    let (challenge, pkce) = PkceCodeChallenge::new_random_sha256();
    let mut request = client
        .authorize_url(CoreAuthenticationFlow::AuthorizationCode, CsrfToken::new_random, Nonce::new_random)
        .set_pkce_challenge(challenge);
    if input.select_account {
        request = request.add_prompt(CoreAuthPrompt::SelectAccount);
    }
    let (url, state, nonce) = request.url();
    let transaction_id = random();
    let confirmation = random()[..8].to_uppercase();
    app.auth.lock().logins.insert(
        transaction_id.clone(),
        Login {
            expires: Instant::now() + Duration::from_secs(300),
            device: input.device_name.chars().take(80).collect(),
            native: input.native,
            challenge: input.challenge,
            confirmation: confirmation.clone(),
            phase: Phase::Waiting {
                state: state.secret().clone(),
                nonce,
                pkce,
                metadata: Box::new(metadata),
            },
        },
    );
    Ok(Json(OidcStarted { transaction_id, authorization_url: url.into(), confirmation }))
}
async fn verify(p: &Provider, phase: Phase, code: Option<String>) -> Option<()> {
    let Phase::Waiting { nonce, pkce, metadata, .. } = phase else { return None };
    let client = client!(p, *metadata);
    let token = client
        .exchange_code(AuthorizationCode::new(code?))
        .ok()?
        .set_pkce_verifier(pkce)
        .request_async(&p.http)
        .await
        .ok()?;
    let claims = token.id_token()?.claims(&client.id_token_verifier(), &nonce).ok()?;
    if claims.authorized_party().is_some_and(|id| id != &p.id)
        || (claims.audiences().len() > 1 && claims.authorized_party().is_none())
    {
        return None;
    }
    (hash(&format!("{}\0{}", claims.issuer().as_str(), claims.subject().as_str())) == p.identity)
        .then_some(())
}
fn page(body: String) -> Response {
    ([("cache-control","no-store"),("referrer-policy","no-referrer"),("content-security-policy","default-src 'none'; form-action 'self'; frame-ancestors 'none'")],Html(format!("<!doctype html><meta name=viewport content='width=device-width'><title>AGENT</title><h1>AGENT</h1>{body}"))).into_response()
}
pub(super) async fn callback(
    State(app): State<AppState>,
    Query(q): Query<OidcCallback>,
) -> Result<Response, ApiError> {
    let p = app.auth.provider.as_ref().ok_or_else(denied)?;
    let (id, phase) = {
        let mut t = app.auth.lock();
        let (id, l) = t
            .logins
            .iter_mut()
            .find(|(_, l)| matches!(&l.phase,Phase::Waiting{state,..} if state==&q.state))
            .ok_or_else(denied)?;
        (id.clone(), std::mem::replace(&mut l.phase, Phase::Checking))
    };
    let valid = verify(p, phase, q.code).await.is_some();
    let mut t = app.auth.lock();
    let l = t.logins.get_mut(&id).ok_or_else(denied)?;
    if !valid {
        l.phase = Phase::Failed;
        if l.native {
            return Ok(page("Sign-in denied. Return to the app.".into()));
        }
    } else if l.native {
        let approval = random();
        l.phase = Phase::Approval(approval.clone());
        let name = l.device.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;");
        return Ok(page(format!(
            "Approve sign-in on <b>{name}</b> only if your app shows <strong>{}</strong>.<form method=post action=/api/auth/oidc/approve><input type=hidden name=approval value='{approval}'><button>Approve sign-in</button></form>",
            l.confirmation
        )));
    }
    let code = random();
    if valid {
        l.phase = Phase::Ready(Some(code.clone()));
        l.expires = Instant::now() + Duration::from_secs(60);
    }
    Ok((
        [("cache-control", "no-store"), ("referrer-policy", "no-referrer")],
        Redirect::to(&format!("{}/#oidc={code}", p.origin)),
    )
        .into_response())
}
pub(super) async fn approve(
    State(app): State<AppState>,
    Form(q): Form<OidcApproval>,
) -> Result<Response, ApiError> {
    let mut t = app.auth.lock();
    let l = t
        .logins
        .values_mut()
        .find(|l| matches!(&l.phase,Phase::Approval(a) if a==&q.approval))
        .ok_or_else(denied)?;
    l.phase = Phase::Ready(None);
    l.expires = Instant::now() + Duration::from_secs(60);
    Ok(page("Signed in. Return to the app.".into()))
}
fn limit(attempts: &mut Vec<Instant>, max: usize) -> Result<(), ApiError> {
    attempts.retain(|t| t.elapsed() < Duration::from_secs(60));
    if attempts.len() >= max {
        return Err(ApiError::new(StatusCode::TOO_MANY_REQUESTS, "Too many sign-in attempts"));
    }
    attempts.push(Instant::now());
    Ok(())
}
fn take(auth: &Auth, q: OidcExchange, cancel: bool) -> Result<Option<Login>, ApiError> {
    let mut t = auth.lock();
    limit(&mut t.exchanges, 600)?;
    let l = t.logins.get(&q.transaction_id).ok_or_else(denied)?;
    if hash(&q.verifier) != l.challenge {
        return Err(denied());
    }
    if !cancel {
        match &l.phase {
            Phase::Failed => return Err(denied()),
            Phase::Ready(c) if c != &q.code => return Err(denied()),
            Phase::Ready(_) => {}
            _ => return Ok(None),
        }
    }
    Ok(t.logins.remove(&q.transaction_id))
}
pub(super) async fn cancel(
    State(app): State<AppState>,
    Json(q): Json<OidcExchange>,
) -> Result<StatusCode, ApiError> {
    take(&app.auth, q, true)?;
    Ok(StatusCode::NO_CONTENT)
}
pub(super) async fn exchange(
    State(app): State<AppState>,
    Json(q): Json<OidcExchange>,
) -> ApiResult<OidcResult> {
    let identity = app.auth.identity().ok_or_else(denied)?;
    let Some(l) = take(&app.auth, q, false)? else { return Ok(Json(OidcResult::Pending)) };
    if !app.store.is_configured().await {
        if app.auth.password() {
            return Err(denied());
        }
        let setup_ticket = random();
        app.auth.lock().tickets.insert(setup_ticket.clone(), Instant::now() + Duration::from_secs(900));
        return Ok(Json(OidcResult::Setup { setup_ticket }));
    }
    let (s, token) = app.store.create_session(&l.device, Some(identity.to_owned())).await?;
    Ok(Json(OidcResult::SignedIn(AuthResponse { session: session_view(&s, s.id), token })))
}
