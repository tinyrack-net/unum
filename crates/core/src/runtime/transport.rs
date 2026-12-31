//! Parent-owned transport. A URL grant never selects a credential. Resolve one
//! redirect at a time, before any new connection or evaluation of a secret.
use anyhow::{Context, Result, ensure};
use reqwest::Url;
use std::time::Duration;
use unum_proto::runtime::{Fetch, FetchResult};
use vault::{Http, Vault};

pub(super) fn next(
    req: &Fetch,
    status: u16,
    location: Option<&str>,
    scope: impl Fn(&Url) -> bool,
) -> Result<Option<String>> {
    if !matches!(status, 301 | 302 | 303 | 307 | 308) || location.is_none() {
        return Ok(None);
    }
    match req.redirect.as_str() {
        "" | "manual" => return Ok(None),
        "follow" => (),
        _ => anyhow::bail!("redirect disallowed by request"),
    }
    ensure!(matches!(req.method.as_str(), "GET" | "HEAD"), "use manual redirects for writes");
    let base = Url::parse(&req.url)?;
    let mut url = base.join(location.unwrap())?;
    url.set_fragment(None);
    ensure!(
        url.origin() == base.origin() && url.username().is_empty() && url.password().is_none() && scope(&url),
        "redirect outside approved URL scope"
    );
    Ok(Some(url.to_string()))
}

pub(super) async fn fetch(vault: &Vault, req: &Fetch, scope: impl Fn(&Url) -> bool) -> Result<FetchResult> {
    ensure!(matches!(req.redirect.as_str(), "" | "manual" | "error" | "follow"), "invalid redirect mode");
    let ms = req.timeout_ms.unwrap_or(20000).min(20000);
    tokio::time::timeout(Duration::from_millis(ms), async {
        let mut hop = req.clone();
        for i in 0..=10 {
            let mut reply = if hop.uses_secrets() {
                Http::authenticated(vault).fetch(&hop).await?
            } else {
                Http.fetch(&hop).await?
            };
            let Some(destination) =
                next(&hop, reply.status, reply.headers.get("location").map(String::as_str), &scope)?
            else {
                reply.redirected = i != 0;
                return Ok(reply);
            };
            hop.url = destination;
        }
        anyhow::bail!("too many redirects (limit 10)")
    })
    .await
    .with_context(|| format!("fetch timed out after {ms} ms"))?
}

pub(super) async fn download(vault: &Vault, req: &Fetch) -> Result<axum::body::Body> {
    ensure!(matches!(req.redirect.as_str(), "" | "manual" | "error"), "save_to requires a final URL");
    Ok(if req.uses_secrets() {
        Http::authenticated(vault).download(req).await?
    } else {
        Http.download(req).await?
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn redirect_checks_scope_before_next_hop() -> Result<()> {
        let mut req: Fetch = serde_json::from_value(
            serde_json::json!({"url":"https://service.test/v1/feed","redirect":"follow"}),
        )?;
        let allow = |u: &Url| u.path().starts_with("/v1/");
        assert_eq!(
            next(&req, 302, Some("list#section"), allow)?.as_deref(),
            Some("https://service.test/v1/list")
        );
        for destination in
            ["//other.test/v1/", "http://service.test/v1/", "/other", "https://user@service.test/v1/"]
        {
            assert!(next(&req, 307, Some(destination), allow).is_err());
        }
        req.redirect = "manual".into();
        assert!(next(&req, 302, Some("/other"), allow)?.is_none());
        req.redirect = "error".into();
        assert!(next(&req, 301, Some("list"), allow).is_err());
        Ok(())
    }
}
