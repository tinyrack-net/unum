//! OAuth 2.1 authorization code flow with PKCE, run inside the vault so
//! tokens never leave it.
//!
//! core discovers the authorization server and registers a client (none of
//! that is secret), then asks the vault to start a flow. The vault keeps the
//! PKCE verifier and returns the URL the user opens. The authorization server
//! redirects the browser to core, which hands the code to the vault; the
//! vault checks `state` and `iss`, exchanges the code and seals the tokens.
//! Refreshing happens here too, when a proxied request needs a fresh token.

use std::{
    collections::{BTreeMap, HashMap},
    sync::Mutex,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, bail};
use rand::RngCore;
use serde::Deserialize;
use sha2::{Digest, Sha256};

/// A started flow waits this long for the user.
pub(crate) const FLOW_TTL: Duration = Duration::from_secs(15 * 60);

pub use unum_proto::vault::{
    OAuthFinish as FinishRequest, OAuthStart as StartRequest, OAuthStarted as StartResponse,
};

pub struct Flow {
    pub req: StartRequest,
    verifier: String,
    started: Instant,
}

#[derive(Default)]
pub struct Flows {
    map: Mutex<HashMap<(uuid::Uuid, String), Flow>>,
}

pub(crate) fn random_token(bytes: usize) -> String {
    let mut b = vec![0u8; bytes];
    rand::rngs::OsRng.fill_bytes(&mut b);
    base64url(&b)
}

fn base64url(bytes: &[u8]) -> String {
    const A: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::new();
    for chunk in bytes.chunks(3) {
        let n = match chunk.len() {
            3 => (chunk[0] as u32) << 16 | (chunk[1] as u32) << 8 | chunk[2] as u32,
            2 => (chunk[0] as u32) << 16 | (chunk[1] as u32) << 8,
            _ => (chunk[0] as u32) << 16,
        };
        let chars = [(n >> 18) & 63, (n >> 12) & 63, (n >> 6) & 63, n & 63];
        for c in &chars[..chunk.len() + 1] {
            out.push(A[*c as usize] as char);
        }
    }
    out
}

pub fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

fn check_url(url: &str, what: &str) -> Result<reqwest::Url> {
    let u = reqwest::Url::parse(url).with_context(|| format!("{what} is not a URL"))?;
    let local = matches!(u.host_str(), Some("localhost" | "127.0.0.1" | "host.docker.internal"));
    if u.scheme() != "https" && !(u.scheme() == "http" && local) {
        bail!("{what} must use https");
    }
    Ok(u)
}

impl Flows {
    pub fn start(&self, owner: uuid::Uuid, req: StartRequest) -> Result<StartResponse> {
        let mut url = check_url(&req.authorization_endpoint, "authorization endpoint")?;
        check_url(&req.token_endpoint, "token endpoint")?;
        check_url(&req.resource, "resource")?;
        let verifier = random_token(48);
        let challenge = base64url(&Sha256::digest(verifier.as_bytes()));
        let state = random_token(24);
        {
            let mut q = url.query_pairs_mut();
            q.append_pair("response_type", "code")
                .append_pair("client_id", &req.client_id)
                .append_pair("redirect_uri", &req.redirect_uri)
                .append_pair("code_challenge", &challenge)
                .append_pair("code_challenge_method", "S256")
                .append_pair("state", &state)
                .append_pair("resource", &req.resource);
            if let Some(scope) = req.scope.as_deref().filter(|s| !s.is_empty()) {
                q.append_pair("scope", scope);
            }
        }
        let mut map = self.map.lock().unwrap();
        map.retain(|_, f| f.started.elapsed() < FLOW_TTL);
        map.insert((owner, state.clone()), Flow { req, verifier, started: Instant::now() });
        Ok(StartResponse { authorize_url: url.to_string(), state })
    }

    /// Takes the flow for `state`; a state is good for one attempt only.
    pub fn take(&self, owner: uuid::Uuid, state: &str) -> Option<Flow> {
        let mut map = self.map.lock().unwrap();
        map.remove(&(owner, state.to_owned())).filter(|f| f.started.elapsed() < FLOW_TTL)
    }
}

#[derive(Deserialize)]
struct TokenResponse {
    access_token: String,
    #[serde(default)]
    refresh_token: Option<String>,
    #[serde(default)]
    expires_in: Option<u64>,
}

/// Validates the redirect and exchanges the code. Returns the fields to seal.
pub async fn finish(
    http: &reqwest::Client,
    flow: &Flow,
    f: &FinishRequest,
) -> Result<BTreeMap<String, String>> {
    let req = &flow.req;
    // RFC 9207: compare a present `iss` exactly, before anything else is
    // trusted, error responses included.
    match f.iss.as_deref() {
        Some(iss) if iss != req.issuer => bail!("the sign-in came back from an unexpected issuer"),
        None if req.iss_required => bail!("the sign-in response did not identify its issuer"),
        _ => {}
    }
    if let Some(err) = &f.error {
        bail!("the service refused: {}", f.error_description.as_deref().unwrap_or(err));
    }
    let code = f.code.as_deref().context("the sign-in returned no code")?;
    let mut form = vec![
        ("grant_type", "authorization_code"),
        ("code", code),
        ("redirect_uri", req.redirect_uri.as_str()),
        ("client_id", req.client_id.as_str()),
        ("code_verifier", flow.verifier.as_str()),
        ("resource", req.resource.as_str()),
    ];
    if let Some(s) = req.client_secret.as_deref() {
        form.push(("client_secret", s));
    }
    let tokens = token_request(http, &req.token_endpoint, &form).await?;
    let mut fields = base_fields(req);
    put_tokens(&mut fields, tokens);
    Ok(fields)
}

fn base_fields(req: &StartRequest) -> BTreeMap<String, String> {
    let mut f = BTreeMap::new();
    f.insert("token_endpoint".into(), req.token_endpoint.clone());
    f.insert("client_id".into(), req.client_id.clone());
    f.insert("resource".into(), req.resource.clone());
    if let Some(s) = &req.client_secret {
        f.insert("client_secret".into(), s.clone());
    }
    f
}

fn put_tokens(fields: &mut BTreeMap<String, String>, t: TokenResponse) {
    fields.insert("access_token".into(), t.access_token);
    if let Some(r) = t.refresh_token {
        fields.insert("refresh_token".into(), r);
    }
    match t.expires_in {
        Some(s) => fields.insert("expires_at".into(), (now() + s).to_string()),
        None => fields.remove("expires_at"),
    };
}

async fn token_request(
    http: &reqwest::Client,
    endpoint: &str,
    form: &[(&str, &str)],
) -> Result<TokenResponse> {
    let resp = http
        .post(endpoint)
        .header("accept", "application/json")
        .form(form)
        .send()
        .await
        .context("token endpoint unreachable")?;
    let status = resp.status();
    if !status.is_success() {
        #[derive(Deserialize)]
        struct E {
            error: String,
            #[serde(default)]
            error_description: Option<String>,
        }
        let msg = match resp.json::<E>().await {
            Ok(e) => e.error_description.unwrap_or(e.error),
            Err(_) => status.to_string(),
        };
        bail!("token request failed: {msg}");
    }
    resp.json().await.context("invalid token response")
}

/// Whether the stored access token is missing or about to expire.
pub fn needs_refresh(fields: &BTreeMap<String, String>) -> bool {
    let Some(exp) = fields.get("expires_at").and_then(|v| v.parse::<u64>().ok()) else {
        return !fields.contains_key("access_token");
    };
    exp <= now() + 30
}

/// Refreshes in place. Fails when there is no refresh token (the user has
/// to connect again).
pub async fn refresh(http: &reqwest::Client, fields: &mut BTreeMap<String, String>) -> Result<()> {
    let rt = fields.get("refresh_token").cloned().context("the connection expired; connect again")?;
    let endpoint = fields.get("token_endpoint").cloned().context("no token endpoint")?;
    let client_id = fields.get("client_id").cloned().unwrap_or_default();
    let resource = fields.get("resource").cloned().unwrap_or_default();
    let secret = fields.get("client_secret").cloned();
    let mut form = vec![
        ("grant_type", "refresh_token"),
        ("refresh_token", rt.as_str()),
        ("client_id", client_id.as_str()),
        ("resource", resource.as_str()),
    ];
    if let Some(s) = secret.as_deref() {
        form.push(("client_secret", s));
    }
    let tokens = token_request(http, &endpoint, &form).await?;
    put_tokens(fields, tokens);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64url_matches_rfc7636_example() {
        // RFC 7636 Appendix B.
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
        assert_eq!(
            base64url(&Sha256::digest(verifier.as_bytes())),
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        );
    }

    fn start() -> StartRequest {
        StartRequest {
            name: "x".into(),
            resource: "https://mcp.example.com/mcp".into(),
            issuer: "https://auth.example.com".into(),
            authorization_endpoint: "https://auth.example.com/authorize".into(),
            token_endpoint: "https://auth.example.com/token".into(),
            client_id: "c".into(),
            client_secret: None,
            redirect_uri: "https://unum.example/oauth/callback".into(),
            scope: Some("mcp".into()),
            iss_required: true,
            replace: None,
        }
    }

    #[test]
    fn start_builds_a_pkce_url_and_state_is_single_use() {
        let flows = Flows::default();
        let owner = uuid::Uuid::new_v4();
        let r = flows.start(owner, start()).unwrap();
        let url = reqwest::Url::parse(&r.authorize_url).unwrap();
        let q: HashMap<_, _> = url.query_pairs().into_owned().collect();
        assert_eq!(q["code_challenge_method"], "S256");
        assert_eq!(q["resource"], "https://mcp.example.com/mcp");
        assert_eq!(q["state"], r.state);
        assert!(flows.take(uuid::Uuid::new_v4(), &r.state).is_none());
        assert!(flows.take(owner, &r.state).is_some());
        assert!(flows.take(owner, &r.state).is_none());
    }

    #[test]
    fn rejects_plain_http_endpoints_off_localhost() {
        let mut s = start();
        s.token_endpoint = "http://auth.example.com/token".into();
        assert!(Flows::default().start(uuid::Uuid::new_v4(), s).is_err());
    }

    #[tokio::test]
    async fn finish_checks_the_issuer_first() {
        let flows = Flows::default();
        let owner = uuid::Uuid::new_v4();
        let r = flows.start(owner, start()).unwrap();
        let flow = flows.take(owner, &r.state).unwrap();
        let http = reqwest::Client::new();
        let wrong = FinishRequest {
            state: r.state.clone(),
            code: Some("c".into()),
            iss: Some("https://evil.example".into()),
            error: None,
            error_description: None,
        };
        assert!(finish(&http, &flow, &wrong).await.unwrap_err().to_string().contains("unexpected issuer"));
        let missing = FinishRequest { iss: None, ..wrong };
        assert!(finish(&http, &flow, &missing).await.unwrap_err().to_string().contains("did not identify"));
    }
}

pub struct Client<'a>(pub(crate) &'a crate::Vault);
impl Client<'_> {
    pub async fn oauth_start(
        &self,
        req: &self::StartRequest,
    ) -> Result<self::StartResponse, crate::ApiError> {
        if let Some(id) = req.replace {
            self.0.info(id).await?;
        }
        self.0
            .0
            .flows
            .start(self.0.0.store.owner, req.clone())
            .map_err(|e| crate::ApiError(crate::StatusCode::BAD_REQUEST, format!("{e:#}")))
    }
    pub async fn oauth_finish(&self, f: &self::FinishRequest) -> Result<crate::SecretInfo, crate::ApiError> {
        let app = &self.0.0;
        let flow = app.flows.take(app.store.owner, &f.state).ok_or_else(|| {
            crate::ApiError(crate::StatusCode::BAD_REQUEST, "this sign-in expired or was already used".into())
        })?;
        let fields = self::finish(&app.http, &flow, f)
            .await
            .map_err(|e| crate::ApiError(crate::StatusCode::BAD_REQUEST, format!("{e:#}")))?;
        let origin = crate::origin_of(&flow.req.resource)
            .ok_or_else(|| crate::ApiError(crate::StatusCode::BAD_REQUEST, "bad resource".into()))?;
        let info = match flow.req.replace {
            Some(id) => {
                let _guard = self.0.guard_replace(id).await?;
                app.store
                    .replace(
                        id,
                        crate::SecretKind::OAuth,
                        &flow.req.name,
                        Some(&origin),
                        std::slice::from_ref(&origin),
                        &fields,
                    )
                    .await?
                    .ok_or_else(crate::not_found)?
            }
            None => {
                app.store
                    .create(
                        crate::SecretKind::OAuth,
                        &flow.req.name,
                        Some(&origin),
                        std::slice::from_ref(&origin),
                        &fields,
                    )
                    .await?
            }
        };
        app.store.record_use(info.id, "oauth", &flow.req.resource).await?;
        Ok(info)
    }
}
