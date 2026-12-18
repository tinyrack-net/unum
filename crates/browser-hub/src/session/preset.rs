//! Offline Chromium. Page requests are scoped GETs; explicit transfers are separate.
mod transfer;
use super::*;
use agent_proto::runtime::{BrowserGrant, BrowserStep as Step, PublicPage};
use anyhow::ensure;
use reqwest::Url;
use std::sync::atomic::{AtomicUsize, Ordering};
use transfer::Transport;

pub(super) struct Scope {
    base: Url,
    grant: BrowserGrant,
    transport: Transport,
    interact: bool,
    requests: AtomicUsize,
    bytes: AtomicUsize,
    concurrent: tokio::sync::Semaphore,
}
impl Scope {
    fn new(g: BrowserGrant) -> Result<Self> {
        let base = Url::parse(&g.url)?;
        ensure!(
            base.scheme() == "https"
                && base.domain().is_some()
                && base.port().is_none()
                && base.query().is_none(),
            "expected HTTPS origin and path"
        );
        ensure!(g.origins.len() + g.cdn.len() <= 8, "too many origins");
        for raw in g.origins.iter().chain(&g.cdn) {
            let u = Url::parse(raw)?;
            ensure!(
                u.scheme() == "https"
                    && u.domain().is_some()
                    && u.port().is_none()
                    && u.origin().ascii_serialization() == *raw
                    && u.origin() != base.origin(),
                "invalid extra origin"
            );
        }
        let scope = Self {
            base,
            grant: g.clone(),
            transport: Transport::default(),
            interact: g.interact,
            requests: AtomicUsize::new(0),
            bytes: AtomicUsize::new(0),
            concurrent: tokio::sync::Semaphore::new(6),
        };
        scope.check(&g.url)?;
        Ok(scope)
    }
    fn check(&self, raw: &str) -> Result<()> {
        self.check_resource(raw, false)
    }
    fn check_resource(&self, raw: &str, asset: bool) -> Result<()> {
        let url = Url::parse(raw)?;
        let extra = self.grant.origins.contains(&url.origin().ascii_serialization())
            || (asset && self.grant.cdn.contains(&url.origin().ascii_serialization()));
        let path = self.base.path();
        ensure!(
            raw.len() <= 4096
                && (extra || url.origin() == self.base.origin())
                && url.username().is_empty()
                && url.password().is_none()
                && !url.path().contains(['%', ';'])
                && !url.path().contains("//")
                && (extra || url.path() == path || (path.ends_with('/') && url.path().starts_with(path))),
            "outside approved browser scope"
        );
        Ok(())
    }
    pub(super) async fn fulfill(&self, shared: &Shared, p: &Value) -> Result<()> {
        let req = &p["request"];
        let url = req["url"].as_str().context("URL")?;
        let asset =
            matches!(p["resourceType"].as_str(), Some("Image" | "Stylesheet" | "Font" | "Script" | "Media"));
        self.check_resource(url, asset)?;
        ensure!(
            req["method"] == "GET"
                && req["hasPostData"] != true
                && self.requests.fetch_add(1, Ordering::Relaxed) < 128,
            "blocked request"
        );
        let _permit = self.concurrent.acquire().await?;
        let page = self.fetch(shared, url, None, None).await?;
        let assets = self.grant.cdn.join(" ");
        let policy = format!(
            "default-src 'self'; script-src 'self' 'unsafe-inline' {assets}; style-src 'self' 'unsafe-inline' {assets}; img-src 'self' {assets}; font-src 'self' {assets}; media-src 'self' {assets}; frame-src 'none'; worker-src 'none'; object-src 'none'; base-uri 'self'; form-action 'self'; sandbox allow-scripts allow-same-origin allow-forms"
        );
        shared.cdp.call("Fetch.fulfillRequest",json!({"requestId":p["requestId"],"responseCode":page.status,"body":page.body,"responseHeaders":[
            {"name":"Content-Type","value":page.content_type},
            {"name":"Content-Security-Policy","value":policy},
            {"name":"X-Content-Type-Options","value":"nosniff"}, {"name":"Cache-Control","value":"no-store"}
        ]})).await?;
        Ok(())
    }
}
impl Session {
    pub async fn preset(services: Arc<Services>, grant: BrowserGrant) -> Result<Self> {
        Self::start(services, Some(Scope::new(grant)?)).await
    }
    pub fn is_preset(&self) -> bool {
        self.shared.preset.is_some()
    }
    async fn checked_frame(&self, scope: &Scope) -> Result<String> {
        let tree = self.shared.cdp.call("Page.getFrameTree", json!({})).await?;
        let frame = &tree["frameTree"]["frame"];
        scope.check(frame["url"].as_str().context("page URL")?)?;
        ensure!(frame.get("unreachableUrl").is_none(), "page unavailable");
        Ok(frame["id"].as_str().context("page frame")?.into())
    }
    pub(super) async fn check_handoff(&self) -> Result<()> {
        let scope = self.shared.preset.as_ref().context("no preset")?;
        ensure!(scope.interact, "interaction disabled");
        self.checked_frame(scope).await?;
        Ok(())
    }
    pub async fn step(&self, step: Step) -> Result<Value> {
        let scope = self.shared.preset.as_ref().context("not a preset session")?;
        let cdp = &self.shared.cdp;
        if matches!(step, Step::Screenshot) {
            self.checked_frame(scope).await?;
            ensure!(scope.grant.login.is_none(), "screenshots disabled for delegated sessions");
            return Ok(json!(self.screenshot().await?.jpeg_base64));
        }
        let _lock = self.agent_lock().await?;
        let mut result = Value::Null;
        match &step {
            Step::Open { url } | Step::Goto { url } => {
                scope.check(url)?;
                self.navigate(url).await?;
            }
            Step::Help { .. }
            | Step::Login
            | Step::Verify
            | Step::Submit { .. }
            | Step::Upload { .. }
            | Step::Download { .. }
            | Step::Close => bail!("requires host mediation"),
            _ => {
                let frame = self.checked_frame(scope).await?;
                match &step {
                    Step::Reload => {
                        cdp.call("Page.reload", json!({})).await?;
                        self.settle().await;
                    }
                    Step::Back => {
                        cdp.eval("history.back()").await?;
                        self.settle().await;
                    }
                    Step::Snapshot => result = json!(self.view().await?),
                    Step::Press { key } => {
                        ensure!(scope.interact, "interaction disabled");
                        self.key(key).await?;
                        self.settle().await;
                    }
                    _ => {
                        let changes = matches!(
                            step,
                            Step::Click { .. }
                                | Step::Fill { .. }
                                | Step::Select { .. }
                                | Step::Scroll { .. }
                        );
                        ensure!(!changes || scope.interact, "interaction disabled");
                        let world = cdp
                            .call("Page.createIsolatedWorld", json!({"frameId":frame,"worldName":"preset"}))
                            .await?;
                        let expression =
                            format!("({})({})", include_str!("preset.js"), serde_json::to_string(&step)?);
                        let reply=cdp.call("Runtime.evaluate",json!({"contextId":world["executionContextId"],"expression":expression,"returnByValue":true,"awaitPromise":true})).await?;
                        if let Some(error) = reply.get("exceptionDetails") {
                            bail!(
                                "{}",
                                error
                                    .pointer("/exception/description")
                                    .and_then(Value::as_str)
                                    .unwrap_or("page operation failed")
                                    .lines()
                                    .next()
                                    .unwrap_or_default()
                            )
                        }
                        result = reply["result"]["value"].clone();
                        if changes {
                            self.settle().await;
                        }
                    }
                }
            }
        }
        self.checked_frame(scope).await?;
        ensure!(serde_json::to_vec(&result)?.len() <= 512 * 1024, "browser result too large");
        Ok(result)
    }
}
#[test]
fn scopes() {
    let s = Scope::new(BrowserGrant {
        url: "https://example.org/catalog/".into(),
        interact: false,
        ..Default::default()
    })
    .unwrap();
    s.check("https://example.org/catalog/list?q=1").unwrap();
    for url in [
        "https://example.org/catalog2/",
        "https://example.org/catalog/../admin",
        "https://example.org/catalog/a%2fb",
        "https://example.org:444/catalog/",
        "https://u@example.org/catalog/",
        "https://other.example.org/catalog/",
    ] {
        assert!(s.check(url).is_err());
    }
}
