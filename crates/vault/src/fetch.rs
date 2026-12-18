//! Narrower than MCP proxy: no redirects, proxies or private targets.
use super::{ApiError, AppState, SecretKind, authorize, origin_of};
use agent_proto::runtime::{Fetch, FetchResult};
use axum::{
    Json,
    extract::State,
    http::{HeaderMap, StatusCode},
};
use std::{net::Ipv4Addr, time::Duration};

fn public(ip: Ipv4Addr) -> bool {
    !matches!(
        ip.octets(),
        [0 | 10 | 127 | 224..=255, ..]
            | [100, 64..=127, ..]
            | [169, 254, ..]
            | [172, 16..=31, ..]
            | [192, 0 | 168, ..]
            | [192, 88, 99, _]
            | [198, 18 | 19, ..]
            | [198, 51, 100, _]
            | [203, 0, 113, _]
    )
}
fn denied() -> ApiError {
    ApiError(StatusCode::BAD_REQUEST, "fetch unavailable or not permitted".into())
}

pub(super) async fn get(
    State(app): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<Fetch>,
) -> Result<Json<FetchResult>, ApiError> {
    authorize(&app, &headers)?;
    tokio::time::timeout(Duration::from_secs(20), send(&app, req)).await.map_err(|_| denied())?
}
async fn pinned(raw: &str) -> Result<(reqwest::Url, reqwest::Client), ApiError> {
    let url = reqwest::Url::parse(raw).map_err(|_| denied())?;
    if url.scheme() != "https"
        || url.port().is_some()
        || url.domain().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.fragment().is_some()
    {
        return Err(denied());
    }
    let host = url.domain().unwrap();
    let addr = tokio::net::lookup_host((host, 443))
        .await
        .map_err(|_| denied())?
        .find(|a| matches!(a.ip(),std::net::IpAddr::V4(ip) if public(ip)))
        .ok_or_else(denied)?;
    let client = reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .resolve(host, addr)
        .build()
        .map_err(|_| denied())?;

    Ok((url, client))
}
/// Only the browser service supplies the ephemeral cookie and approved form.
pub(super) async fn public_page(
    State(app): State<AppState>,
    headers: HeaderMap,
    Json(input): Json<agent_proto::runtime::PageRequest>,
) -> Result<Json<agent_proto::runtime::PublicPage>, ApiError> {
    super::browser::authorize(&app, &headers)?;
    tokio::time::timeout(Duration::from_secs(12), async {
        use base64::{Engine, engine::general_purpose::STANDARD};
        let (url, client) = pinned(&input.url).await?;
        let mut request = match (input.form, input.upload) {
            (None, None) => client.get(url),
            (Some(fields), None) => {
                client.post(url.clone()).header("Origin", url.origin().ascii_serialization()).form(&fields)
            }
            (None, Some(file)) => {
                let bytes = STANDARD.decode(file.base64).map_err(|_| denied())?;
                if bytes.len() > 512 * 1024
                    || file.name.contains(['\r', '\n', '"'])
                    || file.field.contains(['\r', '\n', '"'])
                {
                    return Err(denied());
                }
                let part = reqwest::multipart::Part::bytes(bytes).file_name(file.name);
                client
                    .post(url.clone())
                    .header("Origin", url.origin().ascii_serialization())
                    .multipart(reqwest::multipart::Form::new().part(file.field, part))
            }
            _ => return Err(denied()),
        };
        if let Some(cookie) = input.cookie {
            request = request.header("Cookie", cookie);
        }
        let mut response = request.send().await.map_err(|_| denied())?;
        if response.status().is_redirection() {
            return Err(denied());
        }
        let cookies = response
            .headers()
            .get_all("set-cookie")
            .iter()
            .filter_map(|v| v.to_str().ok().map(str::to_owned))
            .collect();
        let status = response.status().as_u16();
        let content_type = response
            .headers()
            .get("content-type")
            .and_then(|v| v.to_str().ok())
            .unwrap_or("application/octet-stream")
            .to_owned();
        let mut data = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|_| denied())? {
            if data.len() + chunk.len() > 2 * 1024 * 1024 {
                return Err(denied());
            }
            data.extend_from_slice(&chunk);
        }
        Ok(Json(agent_proto::runtime::PublicPage {
            cookies,
            content_type,
            status,
            body: base64::engine::general_purpose::STANDARD.encode(data),
        }))
    })
    .await
    .map_err(|_| denied())?
}
pub(super) async fn download(
    State(app): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<Fetch>,
) -> Result<axum::response::Response, ApiError> {
    authorize(&app, &headers)?;
    let (response, secret) =
        tokio::time::timeout(Duration::from_secs(20), request(&app, &req)).await.map_err(|_| denied())??;
    if !response.status().is_success() {
        return Err(denied());
    }
    // Keep the longest possible partial secret in a private suffix across chunks.
    let needles = secret.as_ref().map(protected).unwrap_or_default();
    let keep = needles.iter().map(Vec::len).max().unwrap_or(1) - 1;
    use futures::StreamExt;
    let mut pending = Vec::new();
    let stream = response.bytes_stream().map(Some).chain(futures::stream::once(async { None })).map(
        move |chunk| -> std::io::Result<Vec<u8>> {
            let eof = chunk.is_none();
            if let Some(chunk) = chunk {
                pending.extend_from_slice(&chunk.map_err(|_| std::io::Error::other("download interrupted"))?);
            }
            if contains_secret(&pending, &needles) {
                return Err(std::io::Error::other("response rejected"));
            }
            let n = if eof { pending.len() } else { pending.len().saturating_sub(keep) };
            Ok(pending.drain(..n).collect())
        },
    );
    Ok(axum::response::Response::new(axum::body::Body::from_stream(stream)))
}
fn protected(s: &super::store::Opened) -> Vec<Vec<u8>> {
    [
        "token",
        "access_token",
        "refresh_token",
        "client_secret",
        "secret_access_key",
        "session_token",
        "access_key_id",
    ]
    .iter()
    .filter_map(|k| s.fields.get(*k).filter(|v| !v.is_empty()).map(|v| v.as_bytes().to_vec()))
    .collect()
}
fn contains_secret(data: &[u8], needles: &[Vec<u8>]) -> bool {
    needles.iter().any(|s| data.windows(s.len()).any(|w| w == s))
}
fn request_headers(req: &Fetch, url: &reqwest::Url) -> Result<HeaderMap, ApiError> {
    use reqwest::header::{HeaderName, HeaderValue, USER_AGENT};
    let mut headers = HeaderMap::new();
    let mut remaining = 32 * 1024usize;
    for (key, value) in &req.headers {
        remaining = remaining.checked_sub(key.len() + value.len() + 4).ok_or_else(denied)?;
        let name = HeaderName::from_bytes(key.as_bytes()).map_err(|_| denied())?;
        let value = HeaderValue::from_str(value).map_err(|_| denied())?;
        match name.as_str() {
            // Let the client derive authority and message framing from the URL and body.
            "host" => {
                let host = value.to_str().map_err(|_| denied())?;
                if !host
                    .strip_suffix(":443")
                    .unwrap_or(host)
                    .eq_ignore_ascii_case(url.domain().ok_or_else(denied)?)
                {
                    return Err(denied());
                }
                continue;
            }
            "content-length" | "transfer-encoding" => return Err(denied()),
            // Keep method-based permissions and credential resource checks meaningful.
            "x-http-method-override" | "x-http-method" | "x-method-override" => return Err(denied()),
            "authorization" | "x-original-url" | "x-rewrite-url" | "x-forwarded-host"
                if req.credential.is_some() =>
            {
                return Err(denied());
            }
            _ => {}
        }
        if headers.insert(name, value).is_some() {
            return Err(denied());
        }
    }
    headers
        .entry(USER_AGENT)
        .or_insert(HeaderValue::from_static(concat!("Tinyrack-Agent/", env!("CARGO_PKG_VERSION"))));
    Ok(headers)
}
async fn request(
    app: &super::App,
    req: &Fetch,
) -> Result<(reqwest::Response, Option<super::store::Opened>), ApiError> {
    let (url, client) = pinned(&req.url).await?;
    let headers = request_headers(req, &url)?;
    if !matches!(req.method.as_str(), "GET" | "HEAD" | "POST" | "PUT" | "PATCH" | "DELETE")
        || (matches!(req.method.as_str(), "GET" | "HEAD") && req.body.is_some())
    {
        return Err(denied());
    }
    let mut request = client.request(req.method.parse().map_err(|_| denied())?, url.clone()).headers(headers);
    if let Some(body) = &req.body {
        request = request.body(body.clone());
    }
    let mut request = request.build().map_err(|_| denied())?;
    let mut secret = None;
    if let Some(id) = req.credential {
        let mut s = app.store.open(id).await?.ok_or_else(denied)?;
        if Some(&s.origin) != origin_of(url.as_str()).as_ref() {
            return Err(denied());
        }
        match s.kind {
            SecretKind::ApiToken if s.fields.contains_key("access_key_id") => {
                sign_aws(&mut request, &s.fields)?
            }
            SecretKind::ApiToken => bearer(&mut request, s.fields.get("token"))?,
            SecretKind::OAuth => {
                let _lock = app.refreshing.lock().await;
                s = app.store.open(id).await?.ok_or_else(denied)?;
                if s.kind != SecretKind::OAuth
                    || Some(&s.origin) != origin_of(url.as_str()).as_ref()
                    || !resource_matches(s.fields.get("resource").ok_or_else(denied)?, &url)
                {
                    return Err(denied());
                }
                if super::oauth::needs_refresh(&s.fields) {
                    super::oauth::refresh(&app.http, &mut s.fields).await.map_err(|_| denied())?;
                    app.store.update_fields(id, s.kind, &s.fields).await?;
                }
                bearer(&mut request, s.fields.get("access_token"))?;
            }
            _ => return Err(denied()),
        }
        app.store.record_use(id, "fetch", &s.origin).await?;
        secret = Some(s);
    }
    Ok((client.execute(request).await.map_err(|_| denied())?, secret))
}
async fn send(app: &super::App, req: Fetch) -> Result<Json<FetchResult>, ApiError> {
    let (mut response, secret) = request(app, &req).await?;
    let status = response.status().as_u16();
    let mut data = vec![];
    while let Some(chunk) = response.chunk().await.map_err(|_| denied())? {
        if data.len() + chunk.len() > 512 * 1024 {
            return Err(denied());
        }
        data.extend_from_slice(&chunk);
    }
    if secret.as_ref().is_some_and(|s| contains_secret(&data, &protected(s))) {
        return Err(denied());
    }
    use base64::Engine;
    let body = if req.binary {
        base64::engine::general_purpose::STANDARD.encode(data)
    } else {
        String::from_utf8(data).map_err(|_| denied())?
    };
    Ok(Json(FetchResult { status, body, binary: req.binary }))
}
fn bearer(req: &mut reqwest::Request, value: Option<&String>) -> Result<(), ApiError> {
    let token = value.filter(|v| !v.is_empty()).ok_or_else(denied)?;
    let mut header =
        reqwest::header::HeaderValue::from_str(&format!("Bearer {token}")).map_err(|_| denied())?;
    header.set_sensitive(true);
    req.headers_mut().insert(reqwest::header::AUTHORIZATION, header);
    Ok(())
}
fn resource_matches(resource: &str, url: &reqwest::Url) -> bool {
    let Ok(base) = reqwest::Url::parse(resource) else { return false };
    let path = base.path().trim_end_matches('/');
    base.origin() == url.origin()
        && !url.path().contains(['%', ';'])
        && (url.path() == path || url.path().strip_prefix(path).is_some_and(|p| p.starts_with('/')))
        && (base.query().is_none() || base.query() == url.query())
}
fn sign_aws(
    req: &mut reqwest::Request,
    fields: &std::collections::BTreeMap<String, String>,
) -> Result<(), ApiError> {
    use aws_sigv4::{
        http_request::{
            PayloadChecksumKind, PercentEncodingMode, SignableBody, SignableRequest, SigningSettings,
            UriPathNormalizationMode, sign,
        },
        sign::v4,
    };
    for name in ["authorization", "x-amz-date", "x-amz-security-token", "x-amz-content-sha256"] {
        if req.headers().contains_key(name) {
            return Err(denied());
        }
    }
    let domain = req.url().domain().and_then(|h| h.strip_suffix(".amazonaws.com")).ok_or_else(denied)?;
    let (service, region) = domain.rsplit_once('.').ok_or_else(denied)?;
    let service = service.rsplit('.').next().ok_or_else(denied)?;
    let get = |key: &str| fields.get(key).filter(|s| !s.is_empty()).cloned().ok_or_else(denied);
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
        .map_err(|_| denied())?
        .into();
    let headers = req
        .headers()
        .iter()
        .map(|(k, v)| Ok((k.as_str(), v.to_str().map_err(|_| denied())?)))
        .collect::<Result<Vec<_>, ApiError>>()?;
    let body = req.body().and_then(|b| b.as_bytes()).unwrap_or_default();
    let signable = SignableRequest::new(
        req.method().as_str(),
        req.url().as_str(),
        headers.into_iter(),
        SignableBody::Bytes(body),
    )
    .map_err(|_| denied())?;
    let (instructions, _) = sign(signable, &params).map_err(|_| denied())?.into_parts();
    for (name, value) in instructions.headers() {
        let mut v = reqwest::header::HeaderValue::from_str(value).map_err(|_| denied())?;
        v.set_sensitive(true);
        req.headers_mut()
            .insert(reqwest::header::HeaderName::from_bytes(name.as_bytes()).map_err(|_| denied())?, v);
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
    let headers = request_headers(&req, &url).ok().unwrap();
    assert!(headers["user-agent"].to_str().unwrap().starts_with("Tinyrack-Agent/"));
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
        assert!(request_headers(&bad, &url).is_err(), "{name}");
    }
    req.headers.insert("User-Agent".into(), "custom".into());
    req.headers.insert("AUTHORIZATION".into(), "Bearer example".into());
    let headers = request_headers(&req, &url).ok().unwrap();
    assert_eq!(headers["user-agent"], "custom");
    assert_eq!(headers["authorization"], "Bearer example");
    req.credential = Some(uuid::Uuid::nil());
    assert!(request_headers(&req, &url).is_err());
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

#[test]
fn blocks_non_public_targets() {
    for addr in
        ["127.0.0.1", "10.0.0.1", "169.254.169.254", "100.64.1.1", "192.168.0.1", "172.31.0.1", "224.0.0.1"]
    {
        assert!(!public(addr.parse().unwrap()));
    }
}
