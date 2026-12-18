//! One browser session: a fresh container, one page, and the sign-in state
//! of every site it touched.

use std::{
    collections::{BTreeMap, HashMap, HashSet},
    sync::{Arc, Mutex as StdMutex},
    time::{Duration, Instant},
};

use agent_proto::browser::{
    Action, BrowserContainer, BrowserState, FillRequest, FillValues, LoginForm, PageView, Screenshot,
    SiteState,
};
use anyhow::{Context, Result, anyhow, bail};
use cdp::Cdp;
use serde_json::{Value, json};
use tokio::sync::{Mutex, OnceCell};
use tracing::{debug, warn};
use uuid::Uuid;

const PAGE_JS: &str = include_str!("page.js");
const LOGIN_JS: &str = include_str!("login.js");
const MASK: &str = "••••";

/// Runs in every document: links and `window.open` stay in this one page,
/// since the agent has no way to see other tabs.
const ONE_TAB_JS: &str = r#"(() => {
  window.open = (u) => { if (u) location.href = new URL(u, location.href).href; return null; };
  document.addEventListener('click', (e) => {
    const a = e.target && e.target.closest && e.target.closest('a[target]');
    if (a) a.removeAttribute('target');
  }, true);
})()"#;

/// env-hub and vault endpoints for browsers.
pub struct Services {
    http: reqwest::Client,
    hub: String,
    hub_token: String,
    vault: String,
    vault_token: String,
}

impl Services {
    pub fn new(hub: &str, hub_token: &str, vault: &str, vault_token: &str) -> Self {
        Self {
            http: reqwest::Client::builder().timeout(Duration::from_secs(60)).build().expect("http client"),
            hub: hub.trim_end_matches('/').into(),
            hub_token: hub_token.into(),
            vault: vault.trim_end_matches('/').into(),
            vault_token: vault_token.into(),
        }
    }

    async fn check(resp: reqwest::Response) -> Result<reqwest::Response> {
        if resp.status().is_success() {
            return Ok(resp);
        }
        let status = resp.status();
        let body: Value = resp.json().await.unwrap_or(Value::Null);
        bail!("{}", body.get("error").and_then(Value::as_str).unwrap_or(status.as_str()))
    }

    async fn create_browser(&self, offline: bool) -> Result<BrowserContainer> {
        let mut req = self.http.post(format!("{}/browsers", self.hub)).bearer_auth(&self.hub_token);
        if offline {
            req = req.header("x-agent-offline", "1");
        }
        let r = req.send().await?;
        Ok(Self::check(r).await?.json().await?)
    }

    async fn delete_browser(&self, id: Uuid) {
        let _ =
            self.http.delete(format!("{}/browsers/{id}", self.hub)).bearer_auth(&self.hub_token).send().await;
    }

    async fn state(&self, site: &str) -> Result<BrowserState> {
        let r = self
            .http
            // `site` is a checked host name (letters, digits, dots, dashes).
            .get(format!("{}/browser/state?site={site}", self.vault))
            .bearer_auth(&self.vault_token)
            .send()
            .await?;
        Ok(Self::check(r).await?.json().await?)
    }

    async fn save_state(&self, site: &str, state: &BrowserState) -> Result<()> {
        let r = self
            .http
            .put(format!("{}/browser/state", self.vault))
            .bearer_auth(&self.vault_token)
            .json(&SiteState { site: site.into(), state: state.clone() })
            .send()
            .await?;
        Self::check(r).await?;
        Ok(())
    }

    async fn fill_values(&self, secret: Uuid, origin: &str) -> Result<FillValues> {
        let r = self
            .http
            .post(format!("{}/browser/fill", self.vault))
            .bearer_auth(&self.vault_token)
            .json(&FillRequest { secret, origin: origin.into() })
            .send()
            .await?;
        Ok(Self::check(r).await?.json().await?)
    }
}

/// Registrable domain of a host (`www.github.com` -> `github.com`); the IP
/// itself for addresses. None when the state cannot be stored by site.
pub fn site_of(host: &str) -> Option<String> {
    let host = host.trim_start_matches('.').trim_end_matches('.').to_ascii_lowercase();
    if host.is_empty() || host.contains(':') || host.contains('[') {
        return None;
    }
    if host.parse::<std::net::Ipv4Addr>().is_ok() || !host.contains('.') {
        return Some(host);
    }
    Some(psl::domain_str(&host).unwrap_or(&host).to_string())
}

fn host_of(url: &str) -> Option<String> {
    let url = reqwest::Url::parse(url).ok()?;
    matches!(url.scheme(), "http" | "https").then(|| url.host_str().map(str::to_string)).flatten()
}

fn origin_of(url: &str) -> Option<String> {
    let url = reqwest::Url::parse(url).ok()?;
    matches!(url.scheme(), "http" | "https").then(|| url.origin().ascii_serialization())
}

/// Shared between the session and its request handler.
struct Shared {
    preset: Option<preset::Scope>,
    services: Arc<Services>,
    cdp: Cdp,
    /// Sites whose saved state is in the browser (or being loaded).
    loaded: Mutex<HashMap<String, Arc<OnceCell<()>>>>,
    /// Last saved state per site, to save only what changed.
    saved: Mutex<HashMap<String, String>>,
    /// Local storage seen per origin (the page can only read its own).
    storage: Mutex<BTreeMap<String, BTreeMap<String, String>>>,
    /// Local storage restore scripts not registered yet. Chromium does not
    /// answer `addScriptToEvaluateOnNewDocument` while a navigation request
    /// is paused, so they are added once the request continues.
    scripts: Mutex<Vec<String>>,
}

mod preset;
mod viewer;

pub struct Session {
    viewer: Mutex<Option<viewer::Lease>>,
    verification: StdMutex<Option<Verification>>,
    pub id: Uuid,
    shared: Arc<Shared>,
    /// Values typed from the vault; masked in everything returned.
    secrets: StdMutex<Vec<String>>,
    used: StdMutex<Instant>,
    /// One action at a time.
    busy: Mutex<()>,
}

impl Session {
    pub async fn open(services: Arc<Services>) -> Result<Self> {
        Self::start(services, None).await
    }
    async fn start(services: Arc<Services>, preset: Option<preset::Scope>) -> Result<Self> {
        let browser = services.create_browser(preset.is_some()).await?;
        match Self::attach(services.clone(), &browser, preset).await {
            Ok(s) => Ok(s),
            Err(e) => {
                services.delete_browser(browser.id).await;
                Err(e)
            }
        }
    }

    async fn attach(
        services: Arc<Services>,
        browser: &BrowserContainer,
        preset: Option<preset::Scope>,
    ) -> Result<Self> {
        // Chromium needs a moment to start listening.
        let deadline = Instant::now() + Duration::from_secs(20);
        let ws = loop {
            match cdp::page_ws(&browser.cdp_url).await {
                Ok(ws) => break ws,
                Err(e) if Instant::now() > deadline => return Err(e.context("the browser did not start")),
                Err(_) => tokio::time::sleep(Duration::from_millis(250)).await,
            }
        };
        let cdp = Cdp::connect(&ws).await?;
        let shared = Arc::new(Shared {
            preset,
            services,
            cdp: cdp.clone(),
            loaded: Mutex::default(),
            saved: Mutex::default(),
            storage: Mutex::default(),
            scripts: Mutex::default(),
        });
        // Every request waits until the saved state of its site is loaded.
        let mut events = cdp.events();
        let handler = shared.clone();
        tokio::spawn(async move {
            loop {
                match events.recv().await {
                    Ok(ev) if ev.get("method").and_then(Value::as_str) == Some("Fetch.requestPaused") => {
                        let h = handler.clone();
                        tokio::spawn(async move { h.on_request(ev["params"].clone()).await });
                    }
                    Ok(_) => {}
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(n)) => {
                        warn!("missed {n} browser events")
                    }
                    Err(_) => break,
                }
            }
        });
        for m in ["Page.enable", "Runtime.enable", "Network.enable"] {
            cdp.call(m, json!({})).await?;
        }
        cdp.call("Page.addScriptToEvaluateOnNewDocument", json!({"source": ONE_TAB_JS})).await?;
        // The viewer streams the tab, not Chromium's native passkey dialog.
        // No authenticators are attached to this disposable browser. Keep the
        // page interactive so the user can choose another sign-in method.
        cdp.call("WebAuthn.enable", json!({"enableUI": false})).await?;
        cdp.call("Browser.setDownloadBehavior", json!({"behavior": "deny"})).await.ok();
        cdp.call("Fetch.enable", json!({"patterns": [{"urlPattern": "*", "requestStage": "Request"}]}))
            .await?;
        let id = browser.id;
        Ok(Self {
            id,
            shared,
            secrets: StdMutex::default(),
            verification: StdMutex::default(),
            used: StdMutex::new(Instant::now()),
            busy: Mutex::default(),
            viewer: Mutex::default(),
        })
    }

    pub fn idle_for(&self) -> Duration {
        self.used.lock().unwrap().elapsed()
    }

    fn touch(&self) {
        *self.used.lock().unwrap() = Instant::now();
    }

    /// Saves the state and removes the browser.
    pub async fn close(&self) {
        let _busy = self.busy.lock().await;
        if self.viewer.lock().await.is_none()
            && let Err(e) = self.shared.save().await
        {
            warn!(id = %self.id, "could not save browser state: {e:#}");
        }
        self.shared.services.delete_browser(self.id).await;
    }

    fn mask(&self, s: &str) -> String {
        let mut out = s.to_string();
        for v in self.secrets.lock().unwrap().iter().filter(|v| v.len() >= 3) {
            out = out.replace(v.as_str(), MASK);
        }
        out
    }

    fn masked(&self, mut v: PageView) -> PageView {
        v.url = self.mask(&v.url);
        v.title = self.mask(&v.title);
        v.text = self.mask(&v.text);
        for e in &mut v.elements {
            e.name = self.mask(&e.name);
            e.value = e.value.as_deref().map(|x| self.mask(x));
        }
        v
    }

    pub async fn act(&self, action: Action) -> Result<PageView> {
        let _busy = self.agent_lock().await?;
        let cdp = &self.shared.cdp;
        if !matches!(action, Action::Snapshot) {
            self.verification.lock().unwrap().take();
        }
        match action {
            Action::Navigate { url } => {
                let url = url.trim();
                let parsed = reqwest::Url::parse(url).context("not a valid URL")?;
                if !matches!(parsed.scheme(), "http" | "https") {
                    bail!("only http and https pages can be opened");
                }
                self.navigate(url).await?;
            }
            Action::Click { r#ref } => {
                let (x, y) = self.locate(r#ref).await?;
                for kind in ["mouseMoved", "mousePressed", "mouseReleased"] {
                    cdp.call(
                        "Input.dispatchMouseEvent",
                        json!({"type": kind, "x": x, "y": y, "button": "left", "clickCount": 1}),
                    )
                    .await?;
                }
                self.settle().await;
            }
            Action::Type { r#ref, text, submit } => {
                cdp.eval(LOGIN_JS).await?;
                let kind = self
                    .on_element(
                        r#ref,
                        "el.focus(); if ('value' in el) { el.select && el.select(); } \
                         return (el.type || '').toLowerCase() === 'password' || el.hasAttribute('data-agent-filled') || el.dataset.agentLogin === 'otp' || el.autocomplete === 'one-time-code' \
                         ? 'secret' : 'ok';",
                    )
                    .await?;
                if kind == "secret" {
                    bail!("this is a password field or verification code; use browser_login");
                }
                // Replace what is there.
                self.on_element(r#ref, "if ('value' in el) { el.value = ''; el.dispatchEvent(new Event('input', {bubbles: true})); } return 'ok';").await?;
                cdp.call("Input.insertText", json!({"text": text})).await?;
                if submit {
                    self.key("Enter").await?;
                }
                self.settle().await;
            }
            Action::Press { key } => {
                self.key(&key).await?;
                self.settle().await;
            }
            Action::Scroll { down } => {
                let dy = if down { "0.8" } else { "-0.8" };
                cdp.eval(&format!("window.scrollBy(0, window.innerHeight * {dy})")).await?;
                tokio::time::sleep(Duration::from_millis(300)).await;
            }
            Action::Back => {
                cdp.eval("history.back()").await.ok();
                self.settle().await;
            }
            Action::Snapshot => {}
        }
        let view = self.view().await?;
        if let Err(e) = self.shared.save().await {
            warn!(id = %self.id, "could not save browser state: {e:#}");
        }
        Ok(self.masked(view))
    }

    async fn navigate(&self, url: &str) -> Result<()> {
        let cdp = &self.shared.cdp;
        // Load the site's saved state first, so local storage is in place
        // for the page's own scripts.
        if let Some(site) = host_of(url).and_then(|h| site_of(&h)) {
            self.shared.ensure_loaded(site).await;
            self.shared.flush_scripts().await;
        }
        let mut events = cdp.events();
        let r = cdp.call("Page.navigate", json!({"url": url})).await?;
        if let Some(err) = r.get("errorText").and_then(Value::as_str) {
            bail!("could not open {url}: {err}");
        }
        let _ = tokio::time::timeout(Duration::from_secs(20), async {
            while let Ok(ev) = events.recv().await {
                if ev.get("method").and_then(Value::as_str) == Some("Page.loadEventFired") {
                    break;
                }
            }
        })
        .await;
        tokio::time::sleep(Duration::from_millis(300)).await;
        Ok(())
    }

    /// Waits for a navigation or page update an action may have started.
    async fn settle(&self) {
        tokio::time::sleep(Duration::from_millis(400)).await;
        let deadline = Instant::now() + Duration::from_secs(15);
        while Instant::now() < deadline {
            match self.shared.cdp.eval("document.readyState").await {
                Ok(Value::String(s)) if s == "complete" => break,
                _ => tokio::time::sleep(Duration::from_millis(200)).await,
            }
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }

    async fn key(&self, key: &str) -> Result<()> {
        let (code, vk, text) = match key {
            "Enter" => ("Enter", 13, Some("\r")),
            "Tab" => ("Tab", 9, None),
            "Escape" => ("Escape", 27, None),
            "Backspace" => ("Backspace", 8, None),
            "ArrowDown" => ("ArrowDown", 40, None),
            "ArrowUp" => ("ArrowUp", 38, None),
            "ArrowLeft" => ("ArrowLeft", 37, None),
            "ArrowRight" => ("ArrowRight", 39, None),
            "PageDown" => ("PageDown", 34, None),
            "PageUp" => ("PageUp", 33, None),
            "Space" | " " => ("Space", 32, Some(" ")),
            other => bail!(
                "unsupported key {other}; use Enter, Tab, Escape, Backspace, Space, arrows or PageUp/PageDown"
            ),
        };
        let key = if code == "Space" { " " } else { code };
        let mut down = json!({"type": "keyDown", "key": key, "code": code, "windowsVirtualKeyCode": vk});
        if let Some(t) = text {
            down["text"] = json!(t);
        }
        self.shared.cdp.call("Input.dispatchKeyEvent", down).await?;
        self.shared
            .cdp
            .call(
                "Input.dispatchKeyEvent",
                json!({"type": "keyUp", "key": key, "code": code, "windowsVirtualKeyCode": vk}),
            )
            .await?;
        Ok(())
    }

    /// Runs `body` with `el` bound to the element of `ref`; returns its
    /// string result.
    async fn on_element(&self, r: u32, body: &str) -> Result<String> {
        let v = self
            .shared
            .cdp
            .eval(&format!(
                "(() => {{ const el = document.querySelector('[data-agent-ref=\"{r}\"]'); \
                 if (!el) return '__missing'; {body} }})()"
            ))
            .await?;
        match v.as_str() {
            Some("__missing") => bail!("element {r} is gone; take a new snapshot"),
            Some(s) => Ok(s.to_string()),
            None => Ok(v.to_string()),
        }
    }

    async fn locate(&self, r: u32) -> Result<(f64, f64)> {
        let v = self
            .on_element(
                r,
                "el.scrollIntoView({block: 'center', inline: 'center'}); const b = el.getBoundingClientRect(); \
                 return JSON.stringify([b.left + b.width / 2, b.top + b.height / 2]);",
            )
            .await?;
        let xy: (f64, f64) = serde_json::from_str(&v).context("could not locate the element")?;
        Ok(xy)
    }

    async fn view(&self) -> Result<PageView> {
        let mut last = anyhow!("the page did not respond");
        for _ in 0..5 {
            match self.shared.cdp.eval(PAGE_JS).await {
                Ok(v) => {
                    let view: PageView = serde_json::from_value(v).context("could not read the page")?;
                    self.shared.remember_storage(&view.url).await;
                    return Ok(view);
                }
                // A navigation replaced the document while reading.
                Err(e) => {
                    last = e;
                    tokio::time::sleep(Duration::from_millis(400)).await;
                }
            }
        }
        Err(last)
    }

    pub async fn screenshot(&self) -> Result<Screenshot> {
        let _busy = self.agent_lock().await?;
        let cdp = &self.shared.cdp;
        // Hide what is in password and vault-filled fields while capturing.
        cdp.eval(
            "(() => { const s = document.createElement('style'); s.id = '__agent_mask'; \
             s.textContent = 'input[type=password], [data-agent-filled] { color: transparent !important; \
             text-shadow: none !important; -webkit-text-fill-color: transparent !important; }'; \
             document.documentElement.appendChild(s); })()",
        )
        .await
        .ok();
        let r = cdp.call("Page.captureScreenshot", json!({"format": "jpeg", "quality": 70})).await;
        cdp.eval("document.getElementById('__agent_mask')?.remove()").await.ok();
        let jpeg = r?.get("data").and_then(Value::as_str).context("no screenshot")?.to_string();
        Ok(Screenshot { jpeg_base64: jpeg })
    }

    pub async fn login_form(&self) -> Result<LoginForm> {
        let _busy = self.agent_lock().await?;
        let v = self.view().await?;
        let marked = self.shared.cdp.eval(LOGIN_JS).await?;
        let present = ["username", "password", "otp"].iter().any(|k| marked[*k] == true);
        Ok(LoginForm {
            origin: origin_of(&v.url).unwrap_or_default(),
            present,
            needs_code: marked["otp"] == true,
        })
    }

    /// Fills the sign-in form from the vault and submits it, step by step
    /// (username, then password, then a one-time code).
    pub async fn login(&self, secret: Uuid, mut sealed_code: Option<Vec<u8>>) -> Result<PageView> {
        let _busy = self.agent_lock().await?;
        let cdp = &self.shared.cdp;
        let mut pending = self.verification.lock().unwrap().take();
        let mut values: Option<(String, FillValues)> = None;
        let mut steps: Vec<String> = Vec::new();
        for _step in 0..4 {
            let marked = cdp.eval(LOGIN_JS).await?;
            let has = |k: &str| marked.get(k).and_then(Value::as_bool).unwrap_or(false);
            if sealed_code.is_some() && !has("otp") {
                bail!("the verification page changed; start sign-in again");
            }
            if !has("username") && !has("password") && !has("otp") {
                break;
            }
            let url = cdp.eval("location.href").await?.as_str().unwrap_or_default().to_string();
            let origin = origin_of(&url).context("this page cannot be signed in to")?;
            // The values are asked for the page's own origin; the vault
            // refuses a secret of another origin.
            if values.as_ref().is_none_or(|(o, _)| *o != origin) {
                let v = self.shared.services.fill_values(secret, &origin).await?;
                let mut s = self.secrets.lock().unwrap();
                if let Some(x) = &v.password {
                    s.push(x.clone());
                }
                values = Some((origin, v));
            }
            let v = &values.as_ref().unwrap().1;
            let mut marker = String::new();
            let mut otp = None;
            if has("otp") {
                let Some(ciphertext) = sealed_code.take() else {
                    let key = crypto_box::SecretKey::generate(&mut crypto_box::aead::OsRng);
                    let marker = Uuid::new_v4();
                    cdp.eval(&format!(r#"document.querySelector('[data-agent-login="otp"]').dataset.agentChallenge = '{marker}'"#)).await?;
                    let mut view = self.view().await?;
                    view.filled = steps;
                    view.verification_key = Some(*key.public_key().as_bytes());
                    *self.verification.lock().unwrap() =
                        Some(Verification { key, secret, url, marker, issued: Instant::now() });
                    return Ok(self.masked(view));
                };
                let p = pending
                    .take()
                    .filter(|p| {
                        p.secret == secret && p.url == url && p.issued.elapsed() < Duration::from_secs(180)
                    })
                    .context("verification expired; restart sign-in")?;
                let bytes =
                    p.key.unseal(&ciphertext).map_err(|_| anyhow!("invalid verification response"))?;
                if !(4..=12).contains(&bytes.len()) || !bytes.iter().all(u8::is_ascii_alphanumeric) {
                    bail!("invalid verification code format");
                }
                let code = String::from_utf8(bytes).map_err(|_| anyhow!("invalid code"))?;
                self.secrets.lock().unwrap().push(code.clone());
                marker = format!("[data-agent-challenge='{}']", p.marker);
                otp = Some(code);
            }
            let mut step = Vec::new();
            for (kind, value) in [
                ("username", v.username.as_deref()),
                ("password", v.password.as_deref()),
                ("otp", otp.as_deref()),
            ] {
                if !has(kind) {
                    continue;
                }
                let value = value.with_context(|| format!("the stored sign-in has no {kind}"))?;
                let marker = if kind == "otp" { marker.as_str() } else { "" };
                let script = format!(
                    r#"(() => {{
                    if (location.origin !== {} || location.href !== {}) return false;
                    const el = document.querySelector(`[data-agent-login="{kind}"]{marker}`);
                    if (!el) return false;
                    el.focus(); el.value = ''; el.setAttribute('data-agent-filled', '');
                    return document.activeElement === el;
                }})()"#,
                    json!(values.as_ref().unwrap().0),
                    json!(url)
                );
                if cdp.eval(&script).await? != true {
                    bail!("sign-in form changed; start again");
                }
                cdp.call("Input.insertText", json!({"text": value})).await?;
                step.push(kind);
            }
            steps.push(step.join(" + "));
            if has("submit") {
                cdp.eval("document.querySelector('[data-agent-login=\"submit\"]').click()").await?;
            } else {
                self.key("Enter").await?;
            }
            self.settle().await;
            tokio::time::sleep(Duration::from_millis(500)).await;
        }
        if steps.is_empty() {
            bail!("no sign-in form found on this page");
        }
        let mut view = self.view().await?;
        view.filled = steps;
        if let Err(e) = self.shared.save().await {
            warn!(id = %self.id, "could not save browser state: {e:#}");
        }
        Ok(self.masked(view))
    }
}

// This key never leaves this browser and is consumed before any submission.
struct Verification {
    key: crypto_box::SecretKey,
    secret: Uuid,
    url: String,
    marker: Uuid,
    issued: Instant,
}

impl Shared {
    async fn on_request(&self, p: Value) {
        let id = p["requestId"].as_str().unwrap_or_default().to_string();
        let url = p.pointer("/request/url").and_then(Value::as_str).unwrap_or_default();
        if let Some(scope) = &self.preset {
            if scope.fulfill(self, &p).await.is_err() {
                let _ = self
                    .cdp
                    .call("Fetch.failRequest", json!({"requestId":id,"errorReason":"BlockedByClient"}))
                    .await;
            }
            return;
        }
        if let Some(site) = host_of(url).and_then(|h| site_of(&h)) {
            self.ensure_loaded(site).await;
        }
        if let Err(e) = self.cdp.call("Fetch.continueRequest", json!({"requestId": id})).await {
            debug!("continue request: {e:#}");
        }
        self.flush_scripts().await;
    }

    async fn ensure_loaded(&self, site: String) {
        if self.preset.is_some() {
            return;
        }
        let cell = self.loaded.lock().await.entry(site.clone()).or_default().clone();
        cell.get_or_init(|| self.load(site)).await;
    }

    async fn flush_scripts(&self) {
        let scripts = std::mem::take(&mut *self.scripts.lock().await);
        for src in scripts {
            if let Err(e) =
                self.cdp.call("Page.addScriptToEvaluateOnNewDocument", json!({"source": src})).await
            {
                warn!("could not add the storage restore script: {e:#}");
            }
        }
    }

    /// Puts a site's saved state into the browser before its first request.
    async fn load(&self, site: String) {
        let state = match self.services.state(&site).await {
            Ok(s) => s,
            Err(e) => {
                warn!(%site, "could not load saved state: {e:#}");
                return;
            }
        };
        if let Ok(j) = serde_json::to_string(&state) {
            self.saved.lock().await.insert(site.clone(), j);
        }
        if !state.cookies.is_empty() {
            let cookies: Vec<Value> = state.cookies.iter().map(cookie_param).collect();
            if let Err(e) = self.cdp.call("Network.setCookies", json!({"cookies": cookies})).await {
                warn!(%site, "could not restore cookies: {e:#}");
            }
        }
        if !state.local_storage.is_empty() {
            self.storage.lock().await.extend(state.local_storage.clone());
            // Written once per origin per session, before the page's scripts.
            let data = serde_json::to_string(&state.local_storage).unwrap_or_default();
            let src = format!(
                "(() => {{ const d = {data}[location.origin]; if (!d) return; try {{ \
                 if (sessionStorage.getItem('__agent_restored')) return; \
                 for (const [k, v] of Object.entries(d)) if (localStorage.getItem(k) === null) localStorage.setItem(k, v); \
                 sessionStorage.setItem('__agent_restored', '1'); }} catch (e) {{}} }})()"
            );
            self.scripts.lock().await.push(src);
        }
    }

    /// Reads the current page's local storage into the per-origin cache.
    async fn remember_storage(&self, url: &str) {
        let Some(origin) = origin_of(url) else { return };
        let Ok(v) = self
            .cdp
            .eval("(() => { try { return Object.entries(localStorage); } catch (e) { return null; } })()")
            .await
        else {
            return;
        };
        let Some(entries) = v.as_array() else { return };
        let map: BTreeMap<String, String> = entries
            .iter()
            .filter_map(|e| Some((e.get(0)?.as_str()?.to_string(), e.get(1)?.as_str()?.to_string())))
            .collect();
        self.storage.lock().await.insert(origin, map);
    }

    /// Saves every site whose state changed.
    async fn save(&self) -> Result<()> {
        if self.preset.is_some() {
            return Ok(());
        }
        let cookies = self.cdp.call("Storage.getCookies", json!({})).await?;
        let mut by_site: HashMap<String, BrowserState> = HashMap::new();
        for c in cookies.get("cookies").and_then(Value::as_array).into_iter().flatten() {
            // Session cookies are kept too: the browser is short-lived, the
            // sign-in should not be.
            if let Some(site) = c.get("domain").and_then(Value::as_str).and_then(site_of) {
                by_site.entry(site).or_default().cookies.push(c.clone());
            }
        }
        for (origin, items) in self.storage.lock().await.iter().filter(|(_, i)| !i.is_empty()) {
            if let Some(site) = host_of(origin).and_then(|h| site_of(&h)) {
                by_site.entry(site).or_default().local_storage.insert(origin.clone(), items.clone());
            }
        }
        let touched: HashSet<String> = self.loaded.lock().await.keys().cloned().collect();
        let mut saved = self.saved.lock().await;
        for site in touched {
            let state = by_site.remove(&site).unwrap_or_default();
            let j = serde_json::to_string(&state)?;
            if saved.get(&site) == Some(&j) {
                continue;
            }
            self.services.save_state(&site, &state).await?;
            saved.insert(site, j);
        }
        Ok(())
    }
}

/// `Network.Cookie` -> `Network.CookieParam`.
fn cookie_param(c: &Value) -> Value {
    let mut p = json!({});
    for k in [
        "name",
        "value",
        "domain",
        "path",
        "secure",
        "httpOnly",
        "sameSite",
        "priority",
        "sameParty",
        "sourceScheme",
        "partitionKey",
    ] {
        if let Some(v) = c.get(k) {
            p[k] = v.clone();
        }
    }
    if let Some(exp) = c.get("expires").and_then(Value::as_f64).filter(|e| *e > 0.0) {
        p["expires"] = json!(exp);
    }
    p
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sites() {
        assert_eq!(site_of("www.github.com").as_deref(), Some("github.com"));
        assert_eq!(site_of(".github.com").as_deref(), Some("github.com"));
        assert_eq!(site_of("a.b.example.co.uk").as_deref(), Some("example.co.uk"));
        assert_eq!(site_of("localhost").as_deref(), Some("localhost"));
        assert_eq!(site_of("10.0.0.1").as_deref(), Some("10.0.0.1"));
        assert_eq!(site_of("::1"), None);
    }

    #[test]
    fn session_cookies_have_no_expiry() {
        let p =
            cookie_param(&json!({"name": "a", "value": "b", "domain": "x.com", "expires": -1, "size": 2}));
        assert!(p.get("expires").is_none() && p.get("size").is_none());
    }
}
