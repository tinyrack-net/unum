//! Built-in account grants. No discovery, caller-supplied endpoints or header templates.
use crate::{ApiError, App, ProxyRequest, SecretKind, StatusCode, Vault, oauth, store::Opened};
use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use reqwest::{Url, header::HeaderValue};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, HashMap},
    sync::Mutex,
    time::Instant,
};
use uuid::Uuid;
use zeroize::Zeroizing;

/// The token endpoint could not answer; the grant itself may still be valid.
#[derive(Debug, thiserror::Error)]
#[error("provider unavailable")]
pub(crate) struct Unavailable;

type Fields = BTreeMap<String, String>;
pub(crate) const MARKER: &str = "builtin_provider";

#[derive(PartialEq, Eq)]
pub(crate) struct Vendor {
    name: &'static str,
    origin: &'static str,
    pub resource: &'static str,
    authorize: &'static str,
    endpoint: &'static str,
    client: &'static str,
    redirect: &'static str,
    scope: &'static str,
}

const CODEX: Vendor = Vendor {
    name: "codex",
    origin: "https://chatgpt.com",
    resource: "https://chatgpt.com/backend-api/codex",
    authorize: "https://auth.openai.com/oauth/authorize",
    endpoint: "https://auth.openai.com/oauth/token",
    client: "app_EMoamEEZ73f0CkXaXp7hrann",
    redirect: "http://localhost:1455/auth/callback",
    scope: "openid email profile offline_access",
};
const CLAUDE: Vendor = Vendor {
    name: "claude",
    origin: "https://api.anthropic.com",
    resource: "https://api.anthropic.com/v1",
    authorize: "https://claude.ai/oauth/authorize",
    endpoint: "https://platform.claude.com/v1/oauth/token",
    client: "9d1c250a-e61b-44d9-88ed-5944d1962f5e",
    redirect: "http://localhost:54545/callback",
    scope: "user:profile user:inference",
};
fn vendor(name: &str) -> Result<&'static Vendor> {
    match name {
        "codex" => Ok(&CODEX),
        "claude" => Ok(&CLAUDE),
        _ => bail!("unknown account provider"),
    }
}

struct Flow {
    account: Uuid,
    owner: Uuid,
    vendor: &'static Vendor,
    verifier: Zeroizing<String>,
    started: Instant,
}
#[derive(Default)]
pub(crate) struct Flows {
    pending: Mutex<HashMap<String, Flow>>,
    /// Base URL replacing every vendor; `/token` exchanges codes.
    #[cfg(any(test, feature = "mock"))]
    pub(crate) mock: std::sync::OnceLock<String>,
}

pub struct Accounts<'a>(pub(crate) &'a App);
impl Accounts<'_> {
    /// Never contact a real vendor from a test.
    #[cfg(any(test, feature = "mock"))]
    pub fn mock_accounts(&self, base: String) {
        self.0.providers.mock.set(base).expect("one mock per vault");
    }

    pub fn provider_start(&self, name: &str, owner: Uuid) -> Result<String> {
        let v = vendor(name)?;
        let state = oauth::random_token(32);
        let verifier = Zeroizing::new(oauth::random_token(48));
        let challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()));
        let mut url = Url::parse(v.authorize)?;
        url.query_pairs_mut().extend_pairs([
            ("client_id", v.client),
            ("response_type", "code"),
            ("redirect_uri", v.redirect),
            ("scope", v.scope),
            ("state", &state),
            ("code_challenge", &challenge),
            ("code_challenge_method", "S256"),
        ]);
        if v == &CODEX {
            url.query_pairs_mut().extend_pairs([
                ("prompt", "login"),
                ("id_token_add_organizations", "true"),
                ("codex_cli_simplified_flow", "true"),
            ]);
        } else {
            url.query_pairs_mut().append_pair("code", "true");
        }
        let mut pending = self.0.providers.pending.lock().unwrap();
        pending.retain(|_, f| f.started.elapsed() < oauth::FLOW_TTL);
        ensure!(pending.len() < 256, "too many pending sign-ins");
        pending.insert(
            state,
            Flow { account: self.0.store.owner, owner, vendor: v, verifier, started: Instant::now() },
        );
        Ok(url.into())
    }

    /// The result is a draft credential until the connection is saved.
    pub async fn provider_finish(&self, name: &str, owner: Uuid, callback: &str) -> Result<Uuid> {
        let v = vendor(name)?;
        let (code, state) = v.callback(callback).context("invalid sign-in response")?;
        let flow = {
            let mut pending = self.0.providers.pending.lock().unwrap();
            if pending
                .get(&state)
                .is_some_and(|f| f.account == self.0.store.owner && f.owner == owner && f.vendor == v)
            {
                pending.remove(&state).filter(|f| f.started.elapsed() < oauth::FLOW_TTL)
            } else {
                None
            }
        }
        .context("invalid or expired sign-in")?;
        let mut params = BTreeMap::from([
            ("grant_type", "authorization_code"),
            ("client_id", v.client),
            ("code", code.as_str()),
            ("redirect_uri", v.redirect),
            ("code_verifier", flow.verifier.as_str()),
        ]);
        if v == &CLAUDE {
            params.insert("state", &state);
        }
        let mut secret = Opened {
            kind: SecretKind::OAuth,
            registration: v.origin.into(),
            fields: Fields::from([(MARKER.into(), v.name.into()), ("resource".into(), v.resource.into())]),
        };
        v.exchange(self.0, params, &mut secret.fields).await?;
        self.0
            .store
            .create_draft(secret.kind, v.name, Some(v.origin), &[v.origin.into()], &secret.fields)
            .await
    }

    // Reconnection always creates a new id. Neither manual edits nor MCP reauth
    // may change the binding under a pending refresh.
}
impl Vault {
    pub(crate) async fn guard_replace(&self, id: Uuid) -> Result<tokio::sync::MutexGuard<'_, ()>, ApiError> {
        let guard = self.0.refreshing.lock().await;
        let info = self.info(id).await?;
        if info.kind == SecretKind::OAuth && info.fields.iter().any(|k| k == MARKER) {
            return Err(denied());
        }
        Ok(guard)
    }
}

impl Vendor {
    fn callback(&self, input: &str) -> Option<(String, String)> {
        let input = input.trim();
        if input.len() > 16384 || input.chars().any(char::is_control) {
            return None;
        }
        let (code, state) = if input.starts_with(&format!("{}?", self.redirect)) {
            let url = Url::parse(input).ok()?;
            if url.fragment().is_some() {
                return None;
            }
            let mut q = Fields::new();
            for (k, v) in url.query_pairs() {
                if k == "error" || q.insert(k.into_owned(), v.into_owned()).is_some() {
                    return None;
                }
            }
            if q.get("iss")
                .is_some_and(|iss| iss != &Url::parse(self.authorize).unwrap().origin().ascii_serialization())
            {
                return None;
            }
            (q.remove("code")?, q.remove("state")?)
        } else {
            let (code, state) = input.split_once('#')?;
            if code.contains([':', '/', '?', '&']) {
                return None;
            }
            (code.into(), state.into())
        };
        (!code.is_empty()
            && code.bytes().all(|b| b.is_ascii_graphic() && b != b'#')
            && !state.is_empty()
            && !state.contains('#'))
        .then_some((code, state))
    }

    pub async fn refresh(&self, app: &App, fields: &mut Fields) -> Result<()> {
        let rt = Zeroizing::new(fields.get("refresh_token").context("reconnect account")?.clone());
        let scope = if self == &CODEX { "openid profile email" } else { self.scope };
        self.exchange(
            app,
            BTreeMap::from([
                ("grant_type", "refresh_token"),
                ("client_id", self.client),
                ("refresh_token", rt.as_str()),
                ("scope", scope),
            ]),
            fields,
        )
        .await
    }

    async fn exchange(&self, app: &App, params: BTreeMap<&str, &str>, fields: &mut Fields) -> Result<()> {
        #[derive(serde::Deserialize)]
        struct Tokens {
            access_token: String,
            refresh_token: Option<String>,
            expires_in: u64,
            id_token: Option<String>,
        }
        #[cfg(not(any(test, feature = "mock")))]
        let endpoint = self.endpoint;
        #[cfg(any(test, feature = "mock"))]
        let endpoint = &app.providers.mock.get().map_or(self.endpoint.into(), |base| format!("{base}/token"));
        let post = app.http.post(endpoint).header("accept", "application/json");
        let post = if self == &CODEX { post.form(&params) } else { post.json(&params) };
        // Never propagate a response body, deserialization detail or request error.
        let resp = post.send().await.map_err(|_| Unavailable)?;
        ensure!(!(resp.status().is_server_error() || resp.status().as_u16() == 429), Unavailable);
        ensure!(resp.status().is_success(), "provider refused token request ({})", resp.status().as_u16());
        let t: Tokens = resp.json().await.ok().context("invalid provider response")?;
        ensure!(
            !t.access_token.is_empty()
                && t.access_token.bytes().all(|b| b.is_ascii_graphic())
                && t.expires_in > 0,
            "invalid provider token"
        );
        if self == &CODEX
            && let Some(id) =
                t.id_token.as_deref().and_then(account_id).or_else(|| account_id(&t.access_token))
        {
            fields.insert("account_id".into(), id);
        }
        fields.insert("access_token".into(), t.access_token);
        fields.insert("expires_at".into(), oauth::now().saturating_add(t.expires_in).to_string());
        if let Some(rt) = t.refresh_token.filter(|r| !r.is_empty()) {
            fields.insert("refresh_token".into(), rt);
        }
        ensure!(fields.contains_key("refresh_token"), "provider did not grant offline access");
        Ok(())
    }
}

// Routing hint only, never used to authenticate or choose an endpoint.
fn account_id(jwt: &str) -> Option<String> {
    let bytes = URL_SAFE_NO_PAD.decode(jwt.split('.').nth(1)?).ok()?;
    let claims: serde_json::Value = serde_json::from_slice(&bytes).ok()?;
    let id = claims["https://api.openai.com/auth"]["chatgpt_account_id"].as_str()?;
    (!id.is_empty() && id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_')))
        .then(|| id.to_owned())
}

fn denied() -> ApiError {
    ApiError(StatusCode::FORBIDDEN, "credential not valid for this request".into())
}

pub(crate) fn validate(secret: &Opened, req: &ProxyRequest) -> Result<Option<&'static Vendor>, ApiError> {
    let Some(name) = secret.fields.get(MARKER) else {
        // MCP grants retain their existing resource binding.
        if secret.fields.get("resource").is_some_and(|r| !req.url.starts_with(r.trim_end_matches('/'))) {
            return Err(ApiError(StatusCode::FORBIDDEN, "this token is for another server".into()));
        }
        return Ok(None);
    };
    let v = vendor(name).map_err(|_| denied())?;
    let path = req.url.split('?').next().and_then(|s| s.strip_prefix(v.resource)).ok_or_else(denied)?;
    let allowed = match (req.method.as_str(), path) {
        ("GET", "/models") => true,
        ("POST", "/responses" | "/responses/compact") => v == &CODEX,
        ("POST", "/messages" | "/messages/count_tokens") => v == &CLAUDE,
        _ => false,
    };
    if !allowed
        || secret.registration != v.origin
        || secret.fields.get("resource").map(String::as_str) != Some(v.resource)
        || req.url.contains('#')
        || !req.secret_headers.is_empty()
        || req.headers.keys().any(|k| {
            !matches!(
                k.to_ascii_lowercase().as_str(),
                "accept"
                    | "content-type"
                    | "user-agent"
                    | "version"
                    | "x-app"
                    | "anthropic-version"
                    | "anthropic-beta"
                    | "openai-beta"
                    | "originator"
                    | "session_id"
                    | "conversation_id"
                    | "x-client-request-id"
            )
        })
    {
        return Err(denied());
    }
    Ok(Some(v))
}

impl Vendor {
    pub fn request(
        &self,
        http: &reqwest::Client,
        req: &ProxyRequest,
        fields: &Fields,
    ) -> Result<reqwest::Request, ApiError> {
        let mut builder = http.request(req.method.parse().map_err(|_| denied())?, &req.url);
        for (k, v) in &req.headers {
            builder = builder.header(k, v);
        }
        if let Some(body) = &req.body {
            builder = builder.body(body.clone());
        }
        let mut request = builder.build().map_err(|_| denied())?;
        let headers = request.headers_mut();
        let token = fields.get("access_token").ok_or_else(denied)?;
        let mut bearer = HeaderValue::from_str(&format!("Bearer {token}")).map_err(|_| denied())?;
        bearer.set_sensitive(true);
        headers.insert("authorization", bearer);
        if self == &CODEX
            && let Some(account) = fields.get("account_id")
        {
            let mut id = HeaderValue::from_str(account).map_err(|_| denied())?;
            id.set_sensitive(true);
            headers.insert("chatgpt-account-id", id);
        }
        if self == &CLAUDE {
            const BETA: &str = "oauth-2025-04-20";
            headers.entry("anthropic-version").or_insert(HeaderValue::from_static("2023-06-01"));
            let beta = headers.get("anthropic-beta").and_then(|v| v.to_str().ok()).unwrap_or_default();
            if !beta.split(',').any(|b| b.trim() == BETA) {
                let value = if beta.is_empty() { BETA.into() } else { format!("{beta},{BETA}") };
                headers.insert("anthropic-beta", HeaderValue::from_str(&value).map_err(|_| denied())?);
            }
        }
        Ok(request)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Sealer, Store};
    use axum::{Json, Router, routing::post};
    use serde_json::json;
    use std::sync::Arc;

    async fn mock() -> Result<(Vault, tokio::sync::mpsc::UnboundedReceiver<Fields>)> {
        let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
        let token = move |headers: axum::http::HeaderMap, body: String| async move {
            let p: Fields = match headers["content-type"].to_str().unwrap() {
                "application/json" => serde_json::from_str(&body).unwrap(),
                "application/x-www-form-urlencoded" => Url::parse(&format!("http://localhost/?{body}"))
                    .unwrap()
                    .query_pairs()
                    .into_owned()
                    .collect(),
                _ => panic!(),
            };
            let refresh = p["grant_type"] == "refresh_token";
            let reject = p.get("code").is_some_and(|c| c == "reject");
            let outage = p.get("refresh_token").is_some_and(|t| t == "outage");
            let revoked = p.get("refresh_token").is_some_and(|t| t == "revoked");
            tx.send(p).unwrap();
            if outage {
                return (StatusCode::SERVICE_UNAVAILABLE, Json(json!({"error":"private fixture"})));
            }
            if reject || revoked {
                return (StatusCode::BAD_REQUEST, Json(json!({"error":"private fixture"})));
            }
            let payload = URL_SAFE_NO_PAD
                .encode(br#"{"https://api.openai.com/auth":{"chatgpt_account_id":"acct-test"}}"#);
            (
                StatusCode::OK,
                Json(if refresh {
                    json!({"access_token":"renewed","refresh_token":"rotated","expires_in":3600})
                } else {
                    json!({"access_token":"fixture","id_token":format!("a.{payload}.c"),"refresh_token":"initial","expires_in":1})
                }),
            )
        };
        let router = Router::new().route("/token", post(token));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let base = format!("http://{}", listener.local_addr()?);
        tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        let http =
            reqwest::Client::builder().no_proxy().redirect(reqwest::redirect::Policy::none()).build()?;
        let vault = Vault(Arc::new(App {
            store: Store::connect(&unum_test_db::fresh().await?, Sealer::new([3; 32])).await?,
            http: http.clone(),
            llm: http,
            flows: Default::default(),
            providers: Default::default(),
            refreshing: Default::default(),
            profiles: Default::default(),
        }));
        vault.accounts().mock_accounts(base);
        Ok((vault, rx))
    }

    #[tokio::test]
    async fn provider_grants_and_rotation() -> Result<()> {
        let (vault, mut rx) = mock().await?;
        let owner = Uuid::new_v4();
        for v in [&CODEX, &CLAUDE] {
            let url = Url::parse(&vault.accounts().provider_start(v.name, owner)?)?;
            let q: Fields = url.query_pairs().into_owned().collect();
            assert_eq!(q["redirect_uri"], v.redirect);
            assert_eq!(q["code_challenge_method"], "S256");
            assert!(!q.contains_key("code_verifier"));
            let state = &q["state"];
            assert!(vault.0.flows.take(vault.0.store.owner, state).is_none());
            let compact = format!("test#{state}");
            let callback =
                if v == &CODEX { format!("{}?code=test&state={state}", v.redirect) } else { compact.clone() };
            assert!(vault.accounts().provider_finish(v.name, Uuid::new_v4(), &compact).await.is_err());
            assert!(
                vault
                    .accounts()
                    .provider_finish(if v == &CODEX { "claude" } else { "codex" }, owner, &compact)
                    .await
                    .is_err()
            );
            let other = vault.scoped(Uuid::new_v4());
            assert!(other.accounts().provider_finish(v.name, owner, &callback).await.is_err());
            let id = vault.accounts().provider_finish(v.name, owner, &callback).await?;
            assert!(other.info(id).await.is_err());
            assert!(vault.accounts().provider_finish(v.name, owner, &callback).await.is_err());
            let params = rx.try_recv()?;
            assert_eq!(params["client_id"], v.client);
            assert_eq!(params["code"], "test");
            assert_eq!(
                URL_SAFE_NO_PAD.encode(Sha256::digest(params["code_verifier"].as_bytes())),
                q["code_challenge"]
            );
            assert_eq!(params.contains_key("state"), v == &CLAUDE);
            let info = vault.info(id).await?;
            assert_eq!(info.kind, SecretKind::OAuth);
            assert_eq!(info.origins, [v.origin]);
            assert!(!serde_json::to_string(&info)?.contains("fixture"));
            assert!(vault.guard_replace(id).await.is_err());
            let mut secret = vault.0.store.open(id).await?.unwrap();
            let mut req = ProxyRequest {
                secret: id,
                method: "POST".into(),
                url: format!("{}/{}", v.resource, if v == &CODEX { "responses" } else { "messages" }),
                headers: Fields::default(),
                secret_headers: Fields::default(),
                body: None,
            };
            for path in
                ["2/messages", "/../messages", "/%2e%2e/messages", "/models#x", "/messages/../responses"]
            {
                let bad = ProxyRequest { url: format!("{}{path}", v.resource), ..req.clone() };
                assert!(validate(&secret, &bad).is_err());
            }
            req.secret_headers.insert("x-test".into(), "{refresh_token}".into());
            assert_eq!(vault.proxy_client().proxy(&req).await.unwrap_err().0, StatusCode::FORBIDDEN);
            req.secret_headers.clear();
            for k in ["Host", "AUTHORIZATION", "chatgpt-account-id", "x-original-url"] {
                req.headers.insert(k.into(), "bad".into());
                assert!(validate(&secret, &req).is_err());
                req.headers.clear();
            }
            assert!(rx.is_empty());
            assert!(oauth::needs_refresh(&secret.fields));
            v.refresh(&vault.0, &mut secret.fields).await?;
            assert_eq!(rx.try_recv()?["refresh_token"], "initial");
            // Only a refused grant needs a new sign-in.
            for (token, unavailable) in [("outage", true), ("revoked", false)] {
                let mut fields = secret.fields.clone();
                fields.insert("refresh_token".into(), token.into());
                let error = v.refresh(&vault.0, &mut fields).await.unwrap_err();
                assert_eq!(error.is::<Unavailable>(), unavailable, "{token}");
                assert_eq!(rx.try_recv()?["refresh_token"], token);
            }
            assert_eq!(secret.fields["refresh_token"], "rotated");
            assert!(!oauth::needs_refresh(&secret.fields));
            let request = validate(&secret, &req)?.unwrap().request(&vault.0.http, &req, &secret.fields)?;
            assert_eq!(request.headers()["authorization"], "Bearer renewed");
            assert!(request.headers()["authorization"].is_sensitive());
            if v == &CODEX {
                assert_eq!(request.headers()["chatgpt-account-id"], "acct-test");
            } else {
                assert!(!request.headers().contains_key("chatgpt-account-id"));
                assert!(request.headers().contains_key("anthropic-beta"));
            }
        }
        Ok(())
    }

    #[tokio::test]
    async fn callback_rejections_are_private() -> Result<()> {
        let (vault, mut rx) = mock().await?;
        let owner = Uuid::new_v4();
        assert!(vault.accounts().provider_start("unknown", owner).is_err());
        let q: Fields = Url::parse(&vault.accounts().provider_start("codex", owner)?)?
            .query_pairs()
            .into_owned()
            .collect();
        let state = &q["state"];
        for input in [
            format!("https://example.org/?code=c&state={state}"),
            format!("{}?code=c&state={state}&state={state}", CODEX.redirect),
            format!("{}?code=c&state={state}&error=denied", CODEX.redirect),
            "bare".into(),
            "code#wrong".into(),
        ] {
            assert!(vault.accounts().provider_finish("codex", owner, &input).await.is_err());
        }
        assert!(rx.is_empty());
        let e =
            vault.accounts().provider_finish("codex", owner, &format!("reject#{state}")).await.unwrap_err();
        assert!(!format!("{e:?}").contains("private fixture"));
        assert_eq!(rx.try_recv()?["code"], "reject");
        assert!(vault.list().await?.is_empty());
        let _ = vault.accounts().provider_start("claude", owner)?;
        let state = {
            let mut pending = vault.0.providers.pending.lock().unwrap();
            let (state, flow) = pending.iter_mut().next().unwrap();
            flow.started -= oauth::FLOW_TTL;
            state.clone()
        };
        assert!(vault.accounts().provider_finish("claude", owner, &format!("test#{state}")).await.is_err());
        assert!(rx.is_empty());
        Ok(())
    }
}
