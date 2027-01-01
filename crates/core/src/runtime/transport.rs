//! Parent-owned transport. A URL grant never selects a credential. Resolve one
//! redirect at a time, before any new connection or evaluation of a secret.
use anyhow::{Result, ensure};
use reqwest::Url;
use std::time::Duration;
use unum_proto::runtime::{Fetch, FetchResult, ResourcePolicy, RuntimeFault};
use vault::{Http, Vault};

pub(super) const MAX_REDIRECTS: u64 = 10;

pub(super) fn fetch_fault(code: &str, actual: Option<u64>, limit: u64, unit: &str) -> RuntimeFault {
    RuntimeFault { code: code.into(), actual, limit: Some(limit), unit: Some(unit.into()) }
}

pub(super) fn timeout_fault(ms: u64) -> RuntimeFault {
    fetch_fault("FETCH_TIMEOUT", None, ms, "ms")
}

// Maintain the distinction between a failed read and an ambiguous external
// write. Never promote a policy, Vault, validation or generic IPC failure.
pub(super) fn recover(
    result: Result<super::Reply>,
    read: bool,
    body: bool,
    approval_ms: u64,
) -> Result<super::Reply> {
    let error = match result {
        Ok(reply) => return Ok(reply),
        Err(e) => e,
    };
    let Some(f) = error.downcast_ref::<RuntimeFault>() else { return Err(error) };
    let Some(stage) = f.fetch_stage() else { return Err(error) };
    if !read {
        return Err(error.context(UnknownWrite));
    }
    let stage = if body { "receive_body" } else { stage };
    let mut detail = serde_json::json!(f);
    detail["message"] = f.message().into();
    detail["category"] = "network".into();
    detail["stage"] = stage.into();
    detail["outcome"] = if stage == "receive_body" { "response_incomplete" } else { "no_response" }.into();
    detail["retryable"] = false.into();
    Ok(super::Reply::Data(serde_json::json!({"fetch_error":detail,"approval_ms":approval_ms})))
}
#[derive(Debug)]
pub(crate) struct UnknownWrite;
impl std::fmt::Display for UnknownWrite {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("The result of the external request is unknown.")
    }
}
pub(super) fn direct_error(error: anyhow::Error, req: &Fetch) -> anyhow::Error {
    if !matches!(req.method.as_str(), "GET" | "HEAD")
        && error.downcast_ref::<RuntimeFault>().is_some_and(|f| f.fetch_stage().is_some())
    {
        error.context(UnknownWrite)
    } else {
        error
    }
}
pub(super) fn redirect_fault() -> RuntimeFault {
    fetch_fault("FETCH_REDIRECT_LIMIT", Some(MAX_REDIRECTS + 1), MAX_REDIRECTS, "redirects")
}

pub(super) fn vault_error(error: vault::ApiError, ms: u64, policy: ResourcePolicy) -> anyhow::Error {
    if let Some(fault) = error.fetch_fault(ms, policy) {
        return fault.into();
    }
    error.into()
}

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

pub(super) async fn fetch(
    vault: &Vault,
    req: &Fetch,
    scope: impl Fn(&Url) -> bool,
    policy: ResourcePolicy,
) -> Result<FetchResult> {
    ensure!(matches!(req.redirect.as_str(), "" | "manual" | "error" | "follow"), "invalid redirect mode");
    let ms = Http::timeout_ms(req.timeout_ms, policy);
    tokio::time::timeout(Duration::from_millis(ms), async {
        let mut hop = req.clone();
        for i in 0..=MAX_REDIRECTS {
            let mut reply = if hop.uses_secrets() {
                Http::authenticated(vault).fetch(&hop, policy).await
            } else {
                Http.fetch(&hop, policy).await
            }
            .map_err(|error| vault_error(error, ms, policy))?;
            let Some(destination) =
                next(&hop, reply.status, reply.headers.get("location").map(String::as_str), &scope)?
            else {
                reply.redirected = i != 0;
                return Ok(reply);
            };
            hop.url = destination;
        }
        Err(redirect_fault().into())
    })
    .await
    .map_err(|_| timeout_fault(ms))?
}

pub(super) async fn download(vault: &Vault, req: &Fetch, policy: ResourcePolicy) -> Result<axum::body::Body> {
    ensure!(matches!(req.redirect.as_str(), "" | "manual" | "error"), "save_to requires a final URL");
    if req.uses_secrets() {
        Http::authenticated(vault).download(req, policy).await
    } else {
        Http.download(req, policy).await
    }
    .map_err(|error| vault_error(error, Http::timeout_ms(req.timeout_ms, policy), policy))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn request_can_only_shorten_policy_timeout() {
        let policy = ResourcePolicy { fetch_seconds: 37, ..Default::default() };
        assert_eq!(Http::timeout_ms(None, policy), 37000);
        assert_eq!(Http::timeout_ms(Some(40000), policy), 37000);
        assert_eq!(Http::timeout_ms(Some(17), policy), 17);
    }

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
