//! Single-hop HTTP requests. Network reachability is deployment policy.
use crate::expression::{Error as ExpressionError, Evaluator};
use crate::{ApiError, App, SecretKind, Vault, store::Opened};
use axum::http::{HeaderMap, StatusCode};
use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;
use unum_proto::runtime::{Fetch, FetchResult};
use uuid::Uuid;

fn invalid(reason: &str) -> ApiError {
    ApiError(StatusCode::BAD_REQUEST, reason.into())
}
fn limit(req: &Fetch) -> Duration {
    Duration::from_millis(req.timeout_ms.unwrap_or(20000).min(20000))
}
fn timeout(_: tokio::time::error::Elapsed) -> ApiError {
    ApiError(StatusCode::GATEWAY_TIMEOUT, "fetch timed out".into())
}
fn upstream(error: reqwest::Error) -> ApiError {
    ApiError(StatusCode::BAD_GATEWAY, format!("{:#}", anyhow::Error::new(error.without_url())))
}

/// Plain HTTP capability: no store, keys or access to the Vault.
#[derive(Clone, Copy, Default)]
pub struct Http;
impl Http {
    pub async fn fetch(&self, req: &Fetch) -> Result<FetchResult, ApiError> {
        fetch(None, req).await
    }
    pub async fn download(&self, req: &Fetch) -> Result<axum::body::Body, ApiError> {
        download(None, req).await
    }
}
pub struct AuthenticatedHttp<'a>(&'a App);
impl Http {
    pub fn authenticated(vault: &Vault) -> AuthenticatedHttp<'_> {
        AuthenticatedHttp(&vault.0)
    }
}
impl AuthenticatedHttp<'_> {
    pub async fn fetch(&self, req: &Fetch) -> Result<FetchResult, ApiError> {
        fetch(Some(self.0), req).await
    }
    pub async fn download(&self, req: &Fetch) -> Result<axum::body::Body, ApiError> {
        download(Some(self.0), req).await
    }
}
async fn fetch(app: Option<&App>, req: &Fetch) -> Result<FetchResult, ApiError> {
    tokio::time::timeout(limit(req), send(app, req)).await.map_err(timeout)?
}
fn target(req: &Fetch) -> Result<reqwest::Url, ApiError> {
    let url = reqwest::Url::parse(&req.url).map_err(|e| invalid(&e.to_string()))?;
    if !url.username().is_empty() || url.password().is_some() {
        return Err(invalid("fetch does not accept URL credentials"));
    }
    if req.uses_secrets() && url.scheme() != "https" {
        return Err(invalid("Vault credentials require HTTPS"));
    }
    Ok(url)
}
async fn download(app: Option<&App>, req: &Fetch) -> Result<axum::body::Body, ApiError> {
    let (response, guard) = tokio::time::timeout(limit(req), request(app, req)).await.map_err(timeout)??;
    if !response.status().is_success() {
        return Err(ApiError(
            StatusCode::BAD_GATEWAY,
            format!("download returned HTTP {}", response.status()),
        ));
    }
    use futures::StreamExt;
    let stream = response.bytes_stream().map(Some).chain(futures::stream::once(async { None }));
    let mut pending = Vec::new();
    let stream = stream.map(move |chunk| -> Result<Vec<u8>, ApiError> {
        let Some(chunk) = chunk else {
            return Ok(std::mem::take(&mut pending));
        };
        guard.chunk(&mut pending, &chunk.map_err(upstream)?)
    });
    Ok(axum::body::Body::from_stream(stream))
}

/// Exact raw field values only. No inference about transformed upstream content.
#[derive(Default)]
struct RawGuard(Vec<zeroize::Zeroizing<Vec<u8>>>);
impl RawGuard {
    fn add(&mut self, s: &Opened) {
        for (key, value) in &s.fields {
            if s.kind == SecretKind::OAuth
                && !matches!(key.as_str(), "access_token" | "refresh_token" | "client_secret")
            {
                continue;
            }
            if !value.is_empty() {
                self.0.push(zeroize::Zeroizing::new(value.as_bytes().to_vec()));
            }
        }
    }
    fn contains(&self, data: &[u8]) -> bool {
        self.0.iter().any(|v| data.windows(v.len()).any(|w| w == v.as_slice()))
    }
    fn check(&self, data: &[u8]) -> Result<(), ApiError> {
        if self.contains(data) {
            return Err(invalid("Vault blocked raw credential disclosure"));
        }
        Ok(())
    }
    fn chunk(&self, pending: &mut Vec<u8>, data: &[u8]) -> Result<Vec<u8>, ApiError> {
        pending.extend_from_slice(data);
        if let Err(e) = self.check(pending) {
            pending.clear();
            return Err(e);
        }
        // Withhold any suffix that could become a match in the next chunk.
        let keep = self.0.iter().map(|v| v.len() - 1).max().unwrap_or(0);
        Ok(pending.drain(..pending.len().saturating_sub(keep)).collect())
    }
}
fn request_headers(
    req: &Fetch,
    url: &reqwest::Url,
    secret: &BTreeMap<String, String>,
) -> Result<HeaderMap, ApiError> {
    use reqwest::header::{HeaderName, HeaderValue, USER_AGENT};
    let mut headers = HeaderMap::new();
    let mut remaining = 32 * 1024usize;
    for (key, value) in req.headers.iter().chain(secret) {
        remaining = remaining
            .checked_sub(key.len() + value.len() + 4)
            .ok_or_else(|| invalid("request headers exceed 32 KiB"))?;
        let name = HeaderName::from_bytes(key.as_bytes()).map_err(|_| invalid("invalid header name"))?;
        let mut value = HeaderValue::from_str(value).map_err(|_| invalid("invalid header value"))?;
        value.set_sensitive(
            secret.contains_key(key)
                || matches!(name.as_str(), "authorization" | "cookie" | "proxy-authorization"),
        );
        match name.as_str() {
            // Let the client derive authority and message framing from the URL and body.
            "host" if secret.contains_key(key) => return Err(invalid("Host cannot contain credentials")),
            "host" => {
                let host = value.to_str().map_err(|_| invalid("invalid Host header"))?;
                let authority = url.host_str().filter(|_| url.port().is_none()).unwrap_or_default();
                let explicit = url
                    .port_or_known_default()
                    .map(|p| format!("{}:{p}", url.host_str().unwrap_or_default()));
                if !host.eq_ignore_ascii_case(authority)
                    && !explicit.is_some_and(|v| host.eq_ignore_ascii_case(&v))
                {
                    return Err(invalid("Host header does not match request URL"));
                }
                continue;
            }
            "content-length" | "transfer-encoding" => {
                return Err(invalid("request framing headers are managed by the HTTP client"));
            }
            // Keep method-based permissions and credential resource checks meaningful.
            "x-http-method-override" | "x-http-method" | "x-method-override" => {
                return Err(invalid("method overrides are not allowed"));
            }
            "authorization" if req.sign.is_some() => {
                return Err(invalid("authorization conflicts with explicit authentication"));
            }
            "proxy-authorization"
            | "forwarded"
            | "x-original-url"
            | "x-rewrite-url"
            | "x-forwarded-host"
            | "x-forwarded-proto"
            | "x-forwarded-port"
                if req.uses_secrets() =>
            {
                return Err(invalid("authorization and routing overrides conflict with Vault credentials"));
            }
            _ => {}
        }
        if headers.insert(name, value).is_some() {
            return Err(invalid("duplicate header name"));
        }
    }
    headers
        .entry(USER_AGENT)
        .or_insert(HeaderValue::from_static(concat!("Tinyrack-Unum/", env!("CARGO_PKG_VERSION"))));
    Ok(headers)
}
fn alias(req: &Fetch, name: &str) -> Result<Uuid, ApiError> {
    req.credentials.get(name).copied().ok_or_else(|| invalid("unknown Vault reference"))
}
fn field(s: &Opened, key: &str) -> Result<String, ApiError> {
    let allowed = match s.kind {
        SecretKind::Login => matches!(key, "user" | "username" | "email" | "password"),
        SecretKind::ApiToken => {
            !key.is_empty()
                && !key.starts_with('_')
                && !matches!(
                    key,
                    crate::connectors::provider::MARKER
                        | "resource"
                        | "token_endpoint"
                        | "refresh_token"
                        | "expires_at"
                )
        }
        SecretKind::OAuth => key == "access_token",
        _ => false,
    };
    s.fields.get(key).filter(|_| allowed).cloned().ok_or_else(|| invalid("Vault field unavailable"))
}
fn authorize(s: &Opened, url: &reqwest::Url) -> Result<(), ApiError> {
    // Each request and redirect hop is authorized by the parent. Related addresses
    // do not select credentials or constrain generic references.
    if url.scheme() != "https" {
        return Err(invalid("Vault credentials require HTTPS"));
    }
    if s.fields.contains_key(crate::connectors::provider::MARKER)
        || !matches!(s.kind, SecretKind::Login | SecretKind::ApiToken | SecretKind::OAuth)
    {
        return Err(invalid("unsupported Vault credential"));
    }
    if s.kind == SecretKind::OAuth && !s.fields.get("resource").is_some_and(|r| resource_matches(r, url)) {
        return Err(invalid("OAuth credential not authorized for this resource"));
    }
    Ok(())
}
async fn open(app: &App, id: Uuid, url: &reqwest::Url) -> Result<Opened, ApiError> {
    let read = || async { app.store.open(id).await?.ok_or_else(|| invalid("Vault credential not found")) };
    let mut s = read().await?;
    authorize(&s, url)?;
    if s.kind == SecretKind::OAuth {
        let _lock = app.refreshing.lock().await;
        s = read().await?;
        authorize(&s, url)?;
        if s.kind != SecretKind::OAuth {
            return Err(invalid("Vault credential changed"));
        }
        if crate::connectors::oauth::needs_refresh(&s.fields) {
            crate::connectors::oauth::refresh(&app.http, &mut s.fields)
                .await
                .map_err(|_| invalid("Vault OAuth refresh failed"))?;
            app.store.update_fields(id, s.kind, &s.fields).await?;
        }
    }
    Ok(s)
}
fn expression_error(error: ExpressionError<ApiError>) -> ApiError {
    match error {
        ExpressionError::Malformed => invalid("invalid Vault expression"),
        ExpressionError::TooLarge => invalid("Vault expression too large"),
        ExpressionError::Lookup(error) => error,
    }
}

/// Validate all expressions and resolve aliases before opening any rows.
fn referenced(req: &Fetch) -> Result<BTreeSet<Uuid>, ApiError> {
    let mut ids = BTreeSet::new();
    if let Some(name) = &req.sign {
        ids.insert(alias(req, name)?);
    }
    let mut check = Evaluator::new(|name, _| {
        ids.insert(alias(req, name)?);
        Ok(String::new())
    });
    for x in req.secret_headers.values().chain(&req.secret_body) {
        check.eval(x).map_err(expression_error)?;
    }
    Ok(ids)
}
fn prepare(
    client: &reqwest::Client,
    req: &Fetch,
    url: reqwest::Url,
    secrets: &BTreeMap<Uuid, Opened>,
) -> Result<reqwest::Request, ApiError> {
    let get =
        |name: &str| secrets.get(&alias(req, name)?).ok_or_else(|| invalid("Vault credential unavailable"));
    let mut eval = Evaluator::new(|name, key| field(get(name)?, key));
    let secret_headers = req
        .secret_headers
        .iter()
        .map(|(k, x)| Ok((k.clone(), eval.eval(x).map_err(expression_error)?)))
        .collect::<Result<_, ApiError>>()?;
    let headers = request_headers(req, &url, &secret_headers)?;
    let mut request =
        client.request(req.method.parse().map_err(|_| invalid("invalid HTTP method"))?, url).headers(headers);
    if let Some(x) = &req.secret_body {
        request = request.body(eval.eval(x).map_err(expression_error)?);
    } else if let Some(body) = &req.body {
        request = request.body(body.clone());
    }
    let mut request = request.build().map_err(upstream)?;
    if let Some(name) = &req.sign {
        let s = get(name)?;
        if s.kind != SecretKind::ApiToken {
            return Err(invalid("AWS signing requires API credentials"));
        }
        sign_aws(&mut request, &s.fields)?;
    }
    Ok(request)
}
async fn request(app: Option<&App>, req: &Fetch) -> Result<(reqwest::Response, RawGuard), ApiError> {
    let url = target(req)?;
    if app.is_none() && req.uses_secrets() {
        return Err(invalid("Vault required for credentials"));
    }
    if !matches!(req.method.as_str(), "GET" | "HEAD" | "POST" | "PUT" | "PATCH" | "DELETE")
        || (matches!(req.method.as_str(), "GET" | "HEAD")
            && (req.body.is_some() || req.secret_body.is_some()))
        || (req.body.is_some() && req.secret_body.is_some())
    {
        return Err(invalid("unsupported method or request body"));
    }
    let mut secrets = BTreeMap::new();
    if let Some(app) = app {
        for id in referenced(req)? {
            secrets.insert(id, open(app, id, &url).await?);
        }
    }
    // Core authorizes each hop. Never let the transport replay a request at another URL.
    let client = reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(limit(req))
        .build()
        .map_err(upstream)?;
    let outgoing = prepare(&client, req, url, &secrets)?;
    if let Some(app) = app {
        for id in secrets.keys() {
            app.store.record_use(*id, "fetch", &outgoing.url().origin().ascii_serialization()).await?;
        }
    }
    let mut guard = RawGuard::default();
    for s in secrets.values() {
        guard.add(s);
    }
    drop(secrets);
    let response = client.execute(outgoing).await.map_err(upstream)?;
    if req.redirect == "error" && matches!(response.status().as_u16(), 301 | 302 | 303 | 307 | 308) {
        return Err(invalid("HTTP redirect disallowed"));
    }
    Ok((response, guard))
}
fn response_headers(map: &HeaderMap) -> BTreeMap<String, String> {
    map.iter()
        .filter(|(k, v)| {
            !v.is_sensitive()
                && matches!(
                    k.as_str(),
                    "content-type"
                        | "content-length"
                        | "content-encoding"
                        | "content-language"
                        | "content-range"
                        | "accept-ranges"
                        | "cache-control"
                        | "date"
                        | "expires"
                        | "etag"
                        | "last-modified"
                        | "location"
                        | "link"
                        | "retry-after"
                        | "vary"
                        | "allow"
                        | "x-ratelimit-limit"
                        | "x-ratelimit-remaining"
                        | "x-ratelimit-reset"
                )
        })
        .filter_map(|(k, v)| Some((k.to_string(), v.to_str().ok()?.to_owned())))
        .collect()
}
async fn send(app: Option<&App>, req: &Fetch) -> Result<FetchResult, ApiError> {
    let (mut response, guard) = request(app, req).await?;
    let status = response.status().as_u16();
    let status_text = response.status().canonical_reason().unwrap_or_default().to_owned();
    let url = response.url().to_string();
    let mut headers = response_headers(response.headers());
    headers.retain(|_, v| !guard.contains(v.as_bytes()));
    let mut data = vec![];
    while let Some(chunk) = response.chunk().await.map_err(upstream)? {
        if data.len() + chunk.len() > 512 * 1024 {
            return Err(invalid("inline response exceeds 512 KiB; use save_to"));
        }
        data.extend_from_slice(&chunk);
    }
    guard.check(&data)?;
    use base64::Engine;
    let body = if req.binary {
        base64::engine::general_purpose::STANDARD.encode(data)
    } else {
        String::from_utf8(data).map_err(|_| invalid("response is not UTF-8; use binary or save_to"))?
    };
    Ok(FetchResult {
        status,
        body,
        binary: req.binary,
        status_text,
        url,
        headers,
        redirected: false,
        ..Default::default()
    })
}
fn resource_matches(resource: &str, url: &reqwest::Url) -> bool {
    let Ok(base) = reqwest::Url::parse(resource) else { return false };
    let path = base.path().trim_end_matches('/');
    base.scheme() == "https"
        && base.username().is_empty()
        && base.password().is_none()
        && base.fragment().is_none()
        && base.origin() == url.origin()
        && !url.path().contains(['%', ';'])
        && (url.path() == path || url.path().strip_prefix(path).is_some_and(|p| p.starts_with('/')))
        && (base.query().is_none() || base.query() == url.query())
}
fn sign_aws(req: &mut reqwest::Request, fields: &BTreeMap<String, String>) -> Result<(), ApiError> {
    use aws_sigv4::{
        http_request::{
            PayloadChecksumKind, PercentEncodingMode, SignableBody, SignableRequest, SigningSettings,
            UriPathNormalizationMode, sign,
        },
        sign::v4,
    };
    for name in ["authorization", "x-amz-date", "x-amz-security-token", "x-amz-content-sha256"] {
        if req.headers().contains_key(name) {
            return Err(invalid("AWS signing header conflict"));
        }
    }
    let domain = req
        .url()
        .domain()
        .and_then(|h| h.strip_suffix(".amazonaws.com"))
        .ok_or_else(|| invalid("AWS signing requires an AWS service endpoint"))?;
    let (service, region) = domain.rsplit_once('.').ok_or_else(|| invalid("missing AWS region"))?;
    let service = service.rsplit('.').next().ok_or_else(|| invalid("missing AWS service"))?;
    let get = |key: &str| {
        fields
            .get(key)
            .filter(|s| !s.is_empty())
            .cloned()
            .ok_or_else(|| invalid("missing AWS credential field"))
    };
    let identity = aws_credential_types::Credentials::new(
        get("access_key_id")?,
        get("secret_access_key")?,
        fields.get("session_token").filter(|s| !s.is_empty()).cloned(),
        None,
        "vault",
    )
    .into();
    let mut settings = SigningSettings::default();
    if service == "s3" {
        settings.percent_encoding_mode = PercentEncodingMode::Single;
        settings.uri_path_normalization_mode = UriPathNormalizationMode::Disabled;
        settings.payload_checksum_kind = PayloadChecksumKind::XAmzSha256;
    }
    let params = v4::SigningParams::builder()
        .identity(&identity)
        .region(region)
        .name(service)
        .time(std::time::SystemTime::now())
        .settings(settings)
        .build()
        .map_err(|_| invalid("AWS request signing failed"))?
        .into();
    let headers = req
        .headers()
        .iter()
        .map(|(k, v)| Ok((k.as_str(), v.to_str().map_err(|_| invalid("AWS request signing failed"))?)))
        .collect::<Result<Vec<_>, ApiError>>()?;
    let body = req.body().and_then(|b| b.as_bytes()).unwrap_or_default();
    let signable = SignableRequest::new(
        req.method().as_str(),
        req.url().as_str(),
        headers.into_iter(),
        SignableBody::Bytes(body),
    )
    .map_err(|_| invalid("AWS request signing failed"))?;
    let (instructions, _) =
        sign(signable, &params).map_err(|_| invalid("AWS request signing failed"))?.into_parts();
    for (name, value) in instructions.headers() {
        let mut v = reqwest::header::HeaderValue::from_str(value)
            .map_err(|_| invalid("AWS request signing failed"))?;
        v.set_sensitive(true);
        req.headers_mut().insert(
            reqwest::header::HeaderName::from_bytes(name.as_bytes())
                .map_err(|_| invalid("AWS request signing failed"))?,
            v,
        );
    }
    Ok(())
}

#[test]
fn fetch_header_policy() {
    let url = reqwest::Url::parse("https://api.github.com/").unwrap();
    let mut req: Fetch = serde_json::from_value(serde_json::json!({"url":url.as_str(), "headers":{
        "X-GitHub-Api-Version":"2022-11-28", "Cookie":"a=b", "Host":"API.GITHUB.COM:443"
    }}))
    .unwrap();
    let headers = request_headers(&req, &url, &BTreeMap::new()).ok().unwrap();
    assert!(headers["user-agent"].to_str().unwrap().starts_with("Tinyrack-Unum/"));
    assert_eq!(headers["x-github-api-version"], "2022-11-28");
    assert_eq!(headers["cookie"], "a=b");
    assert!(!headers.contains_key("host"));
    for (name, value) in [
        ("Host", "other.example"),
        ("Content-Length", "1"),
        ("Transfer-Encoding", "chunked"),
        ("X-HTTP-Method-Override", "DELETE"),
        ("Bad Name", "x"),
        ("X-Test", "a\r\nb"),
        ("cookie", "duplicate"),
    ] {
        let mut bad = req.clone();
        bad.headers.insert(name.into(), value.into());
        assert!(request_headers(&bad, &url, &BTreeMap::new()).is_err(), "{name}");
    }
    req.headers.insert("User-Agent".into(), "custom".into());
    req.headers.insert("AUTHORIZATION".into(), "Bearer example".into());
    let headers = request_headers(&req, &url, &BTreeMap::new()).ok().unwrap();
    assert_eq!(headers["user-agent"], "custom");
    assert_eq!(headers["authorization"], "Bearer example");
    req.sign = Some("a".into());
    assert!(request_headers(&req, &url, &BTreeMap::new()).is_err());
}

#[test]
fn signed_request_and_oauth_scope() {
    let mut r = reqwest::Client::new().get("https://ec2.us-east-1.amazonaws.com/").build().unwrap();
    let fields =
        [("access_key_id".into(), "EXAMPLE".into()), ("secret_access_key".into(), "fixture".into())].into();
    r.headers_mut().insert("x-amz-date", "conflict".parse().unwrap());
    assert!(sign_aws(&mut r, &fields).is_err());
    r.headers_mut().remove("x-amz-date");
    assert!(sign_aws(&mut r, &fields).is_ok());
    assert!(r.headers()["authorization"].to_str().unwrap().contains("/us-east-1/ec2/aws4_request"));
    for (path, ok) in [("api/v1", true), ("api2", false), ("api/%2Fprivate", false)] {
        assert_eq!(
            resource_matches(
                "https://example.org/api",
                &reqwest::Url::parse(&format!("https://example.org/{path}")).unwrap()
            ),
            ok
        );
    }
}

#[tokio::test]
async fn fetch_http_response_and_transport_errors() -> anyhow::Result<()> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 0)).await?;
    let url = format!("http://{}/feed?key=query-marker", listener.local_addr()?);
    let mut req: Fetch = serde_json::from_value(serde_json::json!({"url":url}))?;
    let server = tokio::spawn(async move {
        for (status, mime, body) in [
            (403, "Content-Type: application/rss+xml\r\n", "<rss/>"),
            (200, "", "no type"),
            (200, "Content-Type: application/octet-stream\r\n", "bytes"),
        ] {
            let (mut stream, _) = listener.accept().await?;
            let mut buf = [0; 2048];
            stream.read_exact(&mut buf[..1]).await?;
            let mut len = 1;
            while !buf[..len].windows(4).any(|w| w == b"\r\n\r\n") {
                let n = stream.read(&mut buf[len..]).await?;
                anyhow::ensure!(n > 0);
                len += n;
            }
            stream.write_all(format!("HTTP/1.1 {status} Test\r\n{mime}Content-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len()).as_bytes()).await?;
        }
        anyhow::Ok(())
    });
    let reply = Http.fetch(&req).await?;
    assert_eq!((reply.status, reply.body.as_str()), (403, "<rss/>"));
    assert_eq!(Http.fetch(&req).await?.body, "no type");
    req.binary = true;
    assert_eq!(Http.fetch(&req).await?.body, "Ynl0ZXM=");
    server.await??;
    let error = Http.fetch(&req).await.unwrap_err();
    assert_eq!(error.0, StatusCode::BAD_GATEWAY);
    assert!(error.1.contains(": ") && !error.1.contains("query-marker"), "{error}");
    req.secret_headers.insert("X-Key".into(), serde_json::json!({"ref":"a","field":"token"}));
    assert!(Http.fetch(&req).await.unwrap_err().1.contains("require HTTPS"));
    Ok(())
}

#[cfg(test)]
mod protected_tests {
    use super::*;
    use serde_json::json;

    fn fixture(kind: SecretKind) -> Opened {
        Opened {
            kind,
            registration: "https://example.test".into(),
            fields: [
                ("token".into(), "fixture value".into()),
                ("password".into(), "test-only".into()),
                ("resource".into(), "https://example.test/api".into()),
                ("access_token".into(), "synthetic".into()),
                ("refresh_token".into(), "refresh-fixture".into()),
            ]
            .into(),
        }
    }
    fn fetch_spec() -> Fetch {
        let mut req: Fetch =
            serde_json::from_value(json!({"url":"https://example.test/api/send","method":"POST"})).unwrap();
        req.credentials.insert("a".into(), Uuid::nil());
        req
    }

    #[test]
    fn explicit_refs_only() {
        let mut req = fetch_spec();
        let url = target(&req).unwrap();
        let client = reqwest::Client::new();
        assert!(referenced(&req).unwrap().is_empty());
        let plain = prepare(&client, &req, url.clone(), &BTreeMap::new()).unwrap();
        assert!(!plain.headers().contains_key("authorization"));
        req.secret_headers
            .insert("Authorization".into(), json!({"concat":["Bearer ",{"ref":"a","field":"token"}]}));
        req.secret_body = Some(json!({"json":{"k":{"ref":"a","field":"token"}}}));
        assert_eq!(referenced(&req).unwrap(), BTreeSet::from([Uuid::nil()]));
        let secrets = BTreeMap::from([(Uuid::nil(), fixture(SecretKind::ApiToken))]);
        let out = prepare(&client, &req, url.clone(), &secrets).unwrap();
        assert!(out.headers()["authorization"].is_sensitive());
        assert_eq!(out.headers()["authorization"], "Bearer fixture value");
        assert_eq!(out.body().unwrap().as_bytes().unwrap(), br#"{"k":"fixture value"}"#);
        req.headers.insert("authorization".into(), "duplicate".into());
        assert!(prepare(&client, &req, url, &secrets).is_err());
        req.secret_body = Some(json!({"ref":Uuid::nil().to_string(),"field":"token"}));
        assert!(referenced(&req).is_err());
        req.secret_body = None;
        req.sign = Some(Uuid::nil().to_string());
        assert!(referenced(&req).is_err());
    }

    #[test]
    fn aws_fields_do_not_select_signing() {
        let mut req = fetch_spec();
        req.url = "https://ec2.us-east-1.amazonaws.com/".into();
        let mut api = fixture(SecretKind::ApiToken);
        api.fields.insert("access_key_id".into(), "EXAMPLE".into());
        api.fields.insert("secret_access_key".into(), "fixture".into());
        let secrets = BTreeMap::from([(Uuid::nil(), api)]);
        let client = reqwest::Client::new();
        req.secret_body = Some(json!({"ref":"a","field":"token"}));
        let plain = prepare(&client, &req, target(&req).unwrap(), &secrets).unwrap();
        assert!(!plain.headers().contains_key("authorization"));
        req.secret_body = None;
        req.sign = Some("a".into());
        assert_eq!(referenced(&req).unwrap(), BTreeSet::from([Uuid::nil()]));
        let signed = prepare(&client, &req, target(&req).unwrap(), &secrets).unwrap();
        assert!(signed.headers()["authorization"].is_sensitive());
    }

    #[test]
    fn kind_and_resource_scope() {
        let login = fixture(SecretKind::Login);
        assert!(authorize(&login, &"https://other.example/".parse().unwrap()).is_ok());
        assert!(authorize(&login, &"http://other.example/".parse().unwrap()).is_err());
        assert!(field(&login, "password").is_ok());
        assert!(field(&login, "token").is_err());
        let mut oauth = fixture(SecretKind::OAuth);
        assert!(field(&oauth, "access_token").is_ok());
        for k in ["resource", "refresh_token", "password", "token"] {
            assert!(field(&oauth, k).is_err());
        }
        let url = target(&fetch_spec()).unwrap();
        assert!(authorize(&oauth, &url).is_ok());
        for u in [
            "http://example.test/api",
            "https://example.test:444/api",
            "https://sub.example.test/api",
            "https://example.test/api2",
        ] {
            assert!(authorize(&oauth, &reqwest::Url::parse(u).unwrap()).is_err());
        }
        oauth.fields.insert(crate::connectors::provider::MARKER.into(), "fixture".into());
        assert!(authorize(&oauth, &url).is_err());
    }

    #[test]
    fn raw_guard_holds_partial_matches_and_filters_sensitive_metadata() {
        let mut guard = RawGuard::default();
        guard.add(&fixture(SecretKind::OAuth));
        let mut pending = Vec::new();
        assert!(guard.chunk(&mut pending, b"synth").unwrap().is_empty());
        assert!(guard.chunk(&mut pending, b"etic").is_err());
        assert!(pending.is_empty());
        assert!(guard.check(b"ordinary response").is_ok());
        let mut h = HeaderMap::new();
        h.insert("set-cookie", "fixture".parse().unwrap());
        h.insert("authorization", "fixture".parse().unwrap());
        h.insert("content-type", "text/plain".parse().unwrap());
        assert_eq!(response_headers(&h), BTreeMap::from([("content-type".into(), "text/plain".into())]));
    }

    #[tokio::test]
    async fn plain_capability_fails_closed() {
        let mut req = fetch_spec();
        req.timeout_ms = Some(99999);
        assert_eq!(limit(&req), Duration::from_secs(20));
        assert_eq!(Http.fetch(&req).await.unwrap_err().0, StatusCode::BAD_REQUEST);
        req.timeout_ms = Some(17);
        assert_eq!(limit(&req), Duration::from_millis(17));
        req.url = "http://example.test".into();
        assert!(target(&req).is_err());
    }
}
