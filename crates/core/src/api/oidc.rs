//! OIDC is only an entry point into the existing device session system.
mod page;
use super::{ApiError, ApiResult, AppState, session_view};
use anyhow::{Context, Result, ensure};
use axum::http::HeaderMap;
use axum::{
    Extension, Form, Json,
    extract::Query,
    http::StatusCode,
    response::{IntoResponse, Redirect, Response},
};
use openidconnect::{
    AuthorizationCode, ClientId, ClientSecret, CsrfToken, IssuerUrl, Nonce, PkceCodeChallenge,
    PkceCodeVerifier, RedirectUrl, Scope, TokenResponse,
    core::{CoreAuthPrompt, CoreAuthenticationFlow, CoreClient, CoreProviderMetadata},
    reqwest,
};
use page::Page;
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    env,
    sync::Mutex,
    time::{Duration, Instant},
};
use unum_proto::client::{
    AuthMode, AuthResponse, AuthStatus, OidcApproval, OidcCallback, OidcExchange, OidcResult, OidcStart,
    OidcStarted,
};

fn random() -> String {
    hex::encode(rand::random::<[u8; 32]>())
}
fn hash(value: &str) -> String {
    hex::encode(Sha256::digest(value))
}
pub(crate) fn identity_key(issuer: &str, subject: &str) -> String {
    hash(&format!("{issuer}\0{subject}"))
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
    auto_signup: bool,
    http: reqwest::Client,
}
struct VerifiedIdentity {
    key: String,
    profile: Option<(String, String)>,
}
#[derive(Clone)]
pub(crate) struct SetupIdentity {
    pub key: String,
    pub issuer: String,
    pub email: String,
    pub display_name: String,
}
struct Login {
    identity: Option<VerifiedIdentity>,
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
    tickets: HashMap<String, (Instant, SetupIdentity)>,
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
            let secret = std::fs::read_to_string(required("CORE_OIDC_CLIENT_SECRET_FILE")?)?;
            ensure!(!secret.trim().is_empty(), "Empty OIDC secret");
            let auto_signup = match env::var("CORE_OIDC_AUTO_SIGNUP").as_deref() {
                Err(env::VarError::NotPresent) | Ok("false") => false,
                Ok("true") => true,
                _ => anyhow::bail!("CORE_OIDC_AUTO_SIGNUP must be true or false"),
            };
            Some(Provider {
                auto_signup,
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
    pub(crate) fn issuer(&self) -> Option<&str> {
        self.provider.as_ref().map(|p| p.issuer.as_str())
    }
    pub(super) fn require_password(&self) -> Result<(), ApiError> {
        self.password().then_some(()).ok_or_else(denied)
    }
    fn lock(&self) -> std::sync::MutexGuard<'_, Transactions> {
        let mut t = self.transactions.lock().unwrap();
        let now = Instant::now();
        t.logins.retain(|_, l| l.expires > now);
        t.tickets.retain(|_, (e, _)| *e > now);
        t
    }
    pub(super) fn check_setup(&self, ticket: Option<&str>) -> Result<Option<SetupIdentity>, ApiError> {
        if self.provider.is_none() {
            return Ok(None);
        }
        let t = self.lock();
        let (_, profile) = t.tickets.get(ticket.ok_or_else(denied)?).ok_or_else(denied)?;
        Ok(Some(profile.clone()))
    }
    pub(super) fn finish_setup(&self) {
        self.lock().tickets.clear();
    }
}
macro_rules! client {
    ($p:expr,$metadata:expr) => {
        CoreClient::from_provider_metadata($metadata, $p.id.clone(), Some($p.secret.clone()))
            .set_redirect_uri(RedirectUrl::new(format!("{}/api/auth/oidc/callback", $p.origin)).unwrap())
    };
}

pub(super) async fn start(
    Extension(app): Extension<AppState>,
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
    if p.auto_signup || !super::configured(&app.store).await? {
        request = request.add_scope(Scope::new("email".into())).add_scope(Scope::new("profile".into()));
    }
    if input.select_account {
        request = request.add_prompt(CoreAuthPrompt::SelectAccount);
    }
    let (url, state, nonce) = request.url();
    let transaction_id = random();
    let confirmation = random()[..8].to_uppercase();
    app.auth.lock().logins.insert(
        transaction_id.clone(),
        Login {
            identity: None,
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
async fn verify(p: &Provider, phase: Phase, code: Option<String>) -> Option<VerifiedIdentity> {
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
    let subject = claims.subject().as_str();
    if subject.is_empty() || subject.contains('\0') {
        return None;
    }
    let key = identity_key(claims.issuer().as_str(), subject);
    let profile = claims
        .email()
        .filter(|_| claims.email_verified() == Some(true))
        .map(|email| email.as_str().trim().to_ascii_lowercase())
        .filter(|email| super::accounts::valid_email(email))
        .map(|email| {
            let name = claims
                .name()
                .and_then(|names| names.get(None))
                .map(|v| v.as_str().trim())
                .filter(|s| !s.is_empty() && !s.chars().any(char::is_control))
                .unwrap_or(&email);
            let display = name.chars().take(80).collect();
            (email, display)
        });
    Some(VerifiedIdentity { key, profile })
}

// Only exchange reaches this point, after verifying PKCE, the client proof,
// and native confirmation. The directory writer lock serializes first logins.
async fn resolve(app: &AppState, identity: &VerifiedIdentity) -> Result<uuid::Uuid, ApiError> {
    let p = app.auth.provider.as_ref().ok_or_else(denied)?;
    let pool = &app.accounts.db.pool;
    let existing: Option<String> =
        sqlx::query_scalar("SELECT owner_id FROM oidc_identities WHERE identity_hash=$1 AND issuer=$2")
            .bind(&identity.key)
            .bind(p.issuer.as_str())
            .fetch_optional(pool)
            .await
            .map_err(|_| unavailable())?;
    if let Some(id) = existing {
        return id.parse().map_err(|_| unavailable());
    }
    if !p.auto_signup {
        return Err(denied());
    }
    let (email, name) = identity.profile.as_ref().ok_or_else(denied)?;
    let owner = uuid::Uuid::new_v4();
    let mut tx = pool.begin().await.map_err(|_| unavailable())?;
    let inserted=sqlx::query("INSERT INTO accounts(id,email,display_name,role,status) VALUES($1,$2,$3,'user','active') ON CONFLICT(email) DO NOTHING")
        .bind(owner.to_string()).bind(email).bind(name).execute(&mut *tx).await.map_err(|_|unavailable())?;
    if inserted.rows_affected() != 1 {
        return Err(denied());
    }
    sqlx::query("INSERT INTO oidc_identities(identity_hash,issuer,owner_id) VALUES($1,$2,$3)")
        .bind(&identity.key)
        .bind(p.issuer.as_str())
        .bind(owner.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| unavailable())?;
    crate::store::audit(&mut tx, owner, owner, "oidc_signup").await.map_err(|_| unavailable())?;
    tx.commit().await.map_err(|_| unavailable())?;
    Ok(owner)
}
pub(super) async fn callback(
    Extension(app): Extension<AppState>,
    headers: HeaderMap,
    Query(q): Query<OidcCallback>,
) -> Result<Response, ApiError> {
    let p = app.auth.provider.as_ref().ok_or_else(denied)?;
    let (id, phase) = {
        let mut t = app.auth.lock();
        let Some((id, l)) =
            t.logins.iter_mut().find(|(_, l)| matches!(&l.phase,Phase::Waiting{state,..} if state==&q.state))
        else {
            return Ok(Page::Expired.render(&headers));
        };
        (id.clone(), std::mem::replace(&mut l.phase, Phase::Checking))
    };
    let identity = verify(p, phase, q.code).await;
    let valid = identity.is_some();
    let mut t = app.auth.lock();
    let Some(l) = t.logins.get_mut(&id) else { return Ok(Page::Expired.render(&headers)) };
    l.identity = identity;
    if !valid {
        l.phase = Phase::Failed;
        if l.native {
            return Ok(Page::Failed.render(&headers));
        }
    } else if l.native {
        let approval = random();
        l.phase = Phase::Approval(approval.clone());
        return Ok(
            Page::Confirm { device: &l.device, code: &l.confirmation, approval: &approval }.render(&headers)
        );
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
    Extension(app): Extension<AppState>,
    headers: HeaderMap,
    Form(q): Form<OidcApproval>,
) -> Response {
    decide(&app.auth, &headers, q, true)
}
pub(super) async fn decline(
    Extension(app): Extension<AppState>,
    headers: HeaderMap,
    Form(q): Form<OidcApproval>,
) -> Response {
    decide(&app.auth, &headers, q, false)
}
fn decide(auth: &Auth, headers: &HeaderMap, q: OidcApproval, approve: bool) -> Response {
    let mut t = auth.lock();
    let Some(l) = t.logins.values_mut().find(|l| matches!(&l.phase,Phase::Approval(a) if a==&q.approval))
    else {
        return Page::Expired.render(headers);
    };
    let page = if approve {
        l.phase = Phase::Ready(None);
        l.expires = Instant::now() + Duration::from_secs(60);
        Page::Approved
    } else {
        l.phase = Phase::Failed;
        Page::Declined
    };
    drop(t);
    page.render(headers)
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
    Extension(app): Extension<AppState>,
    Json(q): Json<OidcExchange>,
) -> Result<StatusCode, ApiError> {
    take(&app.auth, q, true)?;
    Ok(StatusCode::NO_CONTENT)
}
pub(super) async fn exchange(
    Extension(app): Extension<AppState>,
    Json(q): Json<OidcExchange>,
) -> ApiResult<OidcResult> {
    let _guard = app.accounts.write.lock().await;
    let Some(l) = take(&app.auth, q, false)? else { return Ok(Json(OidcResult::Pending)) };
    let identity = l.identity.ok_or_else(denied)?;
    if !super::configured(&app.store).await? {
        let (email, display_name) = identity.profile.ok_or_else(denied)?;
        let profile = SetupIdentity {
            key: identity.key,
            issuer: app.auth.issuer().ok_or_else(denied)?.into(),
            email,
            display_name,
        };
        let setup_ticket = random();
        app.auth
            .lock()
            .tickets
            .insert(setup_ticket.clone(), (Instant::now() + Duration::from_secs(900), profile));
        return Ok(Json(OidcResult::Setup { setup_ticket }));
    }
    let target = app.for_owner(resolve(&app, &identity).await?);
    if !target.is_active() {
        return Err(denied());
    }
    let (s, token) = target.store.create_session(&l.device, Some(identity.key)).await?;

    Ok(Json(OidcResult::SignedIn(AuthResponse { session: session_view(&s, s.id), token })))
}
