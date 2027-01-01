use crate::{
    ApiError, App, BTreeMap, Duration, ProxyRequest, ProxyResponse, PutSecret, SecretKind, StatusCode, Uuid,
    hints, not_found, oauth, provider, validate,
};
/// `scheme://host[:port]`, lowercased, or None for anything but http(s).
pub(crate) fn origin_of(url: &str) -> Option<String> {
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

mod model;
pub use model::ProviderPart;

/// Opens the secret, checks where it may go, and sends the request.
async fn proxied(
    mcp: bool,
    app: &App,
    http: &reqwest::Client,
    req: ProxyRequest,
    model: Option<&mut model::Headers>,
) -> Result<reqwest::Response, ApiError> {
    let bad = |m: String| ApiError(StatusCode::BAD_REQUEST, m);
    let Some(mut secret) = app.store.open(req.secret).await? else { return Err(not_found()) };
    if secret.kind == SecretKind::BrowserState {
        return Err(not_found());
    }
    // Only the owner-configured MCP connection can select a shared API token.
    let target = origin_of(&req.url).ok_or_else(|| bad("url must be an http(s) URL".into()))?;
    let shared = mcp && secret.kind == SecretKind::ApiToken && target.starts_with("https://");
    if shared {
        secret.fields.retain(|field, _| field == "token");
    } else if target != secret.registration {
        return Err(ApiError(
            StatusCode::FORBIDDEN,
            format!("this secret is bound to {} and cannot be sent to {target}", secret.registration),
        ));
    }
    if let Some(headers) = model {
        return headers.send(app, http, req, &secret).await;
    }
    let mut secret_headers = req.secret_headers.clone();
    if secret.kind == SecretKind::OAuth {
        let provider = provider::validate(&secret, &req)?;
        if oauth::needs_refresh(&secret.fields) {
            let _guard = app.refreshing.lock().await;
            secret = app.store.open(req.secret).await?.ok_or_else(not_found)?;
            if secret.kind != SecretKind::OAuth
                || secret.registration != target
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

pub struct ProxyClient<'a>(pub(crate) &'a App);
impl ProxyClient<'_> {
    pub async fn create_connection_draft(&self, req: &PutSecret, endpoint: &str) -> Result<Uuid, ApiError> {
        validate(req)?;
        let target = origin_of(endpoint)
            .ok_or_else(|| ApiError(StatusCode::BAD_REQUEST, "invalid connection endpoint".into()))?;
        Ok(self
            .0
            .store
            .create_draft(req.kind, req.name.trim(), Some(&target), &hints(req)?, &req.fields)
            .await?)
    }
    pub async fn proxy_stream(
        &self,
        req: &ProxyRequest,
    ) -> Result<(ProxyResponse, reqwest::Response), ApiError> {
        self.proxy_with(&self.0.http, req, false).await
    }
    /// Only model inference uses the long-lived client, never arbitrary proxy requests.
    pub async fn proxy_llm_stream(
        &self,
        req: &ProxyRequest,
    ) -> Result<(ProxyResponse, reqwest::Response), ApiError> {
        self.proxy_with(&self.0.llm, req, false).await
    }
    /// Only for an owner-configured MCP endpoint and its selected token.
    pub async fn proxy_mcp_stream(
        &self,
        req: &ProxyRequest,
    ) -> Result<(ProxyResponse, reqwest::Response), ApiError> {
        self.proxy_with(&self.0.http, req, true).await
    }
    async fn proxy_with(
        &self,
        http: &reqwest::Client,
        req: &ProxyRequest,
        mcp: bool,
    ) -> Result<(ProxyResponse, reqwest::Response), ApiError> {
        let resp = proxied(mcp, self.0, http, req.clone(), None).await?;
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
