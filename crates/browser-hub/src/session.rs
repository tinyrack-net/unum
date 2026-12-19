//! One browser session: a private Chromium context, one page, and the sign-in state
//! of every site it touched.

use std::{
    collections::{BTreeMap, HashMap, HashSet},
    sync::{Arc, Mutex as StdMutex},
    time::{Duration, Instant},
};

use anyhow::{Context, Result, anyhow, bail};
use cdp::{BrowserContext, Cdp};
use serde_json::{Value, json};
use tokio::sync::{Mutex, OnceCell};
use tracing::{debug, warn};
use unum_proto::browser::{
    Action, BrowserState, CodeChallenge, EnterCode, FillRequest, FillValues, LoginFields, LoginForm,
    PageView, Screenshot, SiteState,
};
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

pub struct Services {
    cdp_url: String,
    vault: vault::BrowserVault,
}
impl Services {
    pub fn new(cdp_url: String, vault: vault::BrowserVault) -> Self {
        Self { cdp_url, vault }
    }
    async fn state(&self, site: &str) -> Result<BrowserState> {
        Ok(self.vault.get_state(site).await?)
    }
    async fn save_state(&self, site: &str, state: &BrowserState) -> Result<()> {
        Ok(self.vault.put_state(SiteState { site: site.into(), state: state.clone() }).await?)
    }
    async fn fill_values(&self, secret: Uuid, origin: &str) -> Result<FillValues> {
        Ok(self.vault.fill(FillRequest { secret, origin: origin.into() }).await?)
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
    services: Arc<Services>,
    cdp: Cdp,
    context: BrowserContext,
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
        let (context, cdp) = BrowserContext::open(&services.cdp_url).await?;
        let shared = Arc::new(Shared {
            services,
            cdp: cdp.clone(),
            context,
            loaded: Mutex::default(),
            saved: Mutex::default(),
            storage: Mutex::default(),
            scripts: Mutex::default(),
        });
        // Every request waits until the saved state of its site is loaded.
        let mut events = cdp.events();
        let handler = Arc::downgrade(&shared);
        tokio::spawn(async move {
            loop {
                match events.recv().await {
                    Ok(ev) if ev.get("method").and_then(Value::as_str) == Some("Fetch.requestPaused") => {
                        let Some(h) = handler.upgrade() else { break };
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
        cdp.call("Fetch.enable", json!({"patterns": [{"urlPattern": "*", "requestStage": "Request"}]}))
            .await?;
        let id = Uuid::new_v4();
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

    pub fn disconnected(&self) -> bool {
        self.shared.cdp.disconnected()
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
        if let Err(e) = self.shared.context.dispose().await {
            warn!(id = %self.id, "could not dispose browser context: {e:#}");
        }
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
                let kind = self
                    .on_element(
                        r#ref,
                        "el.focus(); if ('value' in el) { el.select && el.select(); } \
                         return (el.type || '').toLowerCase() === 'password' || el.hasAttribute('data-unum-filled') || 'unumChallenge' in el.dataset || (el.autocomplete || '').includes('one-time-code') \
                         ? 'secret' : 'ok';",
                    )
                    .await?;
                if kind == "secret" {
                    bail!("this is a password or code field; use browser_login or browser_enter_code");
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
                "(() => {{ const el = document.querySelector('[data-unum-ref=\"{r}\"]'); \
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
            "(() => { const s = document.createElement('style'); s.id = '__unum_mask'; \
             s.textContent = 'input[type=password], [data-unum-filled] { color: transparent !important; \
             text-shadow: none !important; -webkit-text-fill-color: transparent !important; }'; \
             document.documentElement.appendChild(s); })()",
        )
        .await
        .ok();
        let r = cdp.call("Page.captureScreenshot", json!({"format": "jpeg", "quality": 70})).await;
        cdp.eval("document.getElementById('__unum_mask')?.remove()").await.ok();
        let jpeg = r?.get("data").and_then(Value::as_str).context("no screenshot")?.to_string();
        Ok(Screenshot { jpeg_base64: jpeg })
    }

    /// Marks the sign-in fields of the current step (see login.js).
    async fn mark_login(&self, fields: LoginFields) -> Result<(bool, bool)> {
        let script = format!("({LOGIN_JS})({})", serde_json::to_string(&fields)?);
        let found = self.shared.cdp.eval(&script).await?;
        if let Some(e) = found.get("error").and_then(Value::as_str) {
            bail!("{e}");
        }
        let has = |k: &str| found.get(k).and_then(Value::as_bool).unwrap_or(false);
        Ok((has("username"), has("password")))
    }

    pub async fn login_form(&self, fields: LoginFields) -> Result<LoginForm> {
        let _busy = self.agent_lock().await?;
        // Not a new view: that would renumber the elements the caller named.
        let url = self.shared.cdp.eval("location.href").await?;
        let (username, password) = self.mark_login(fields).await?;
        Ok(LoginForm {
            origin: url.as_str().and_then(origin_of).unwrap_or_default(),
            present: username || password,
        })
    }

    /// Fills the current sign-in step (username, password or both) from the
    /// vault and submits it. One step per call: the agent reads the next
    /// page and decides what comes next.
    pub async fn login(&self, secret: Uuid, fields: LoginFields) -> Result<PageView> {
        let _busy = self.agent_lock().await?;
        self.verification.lock().unwrap().take();
        let cdp = &self.shared.cdp;
        let (has_username, has_password) = self.mark_login(fields).await?;
        if !has_username && !has_password {
            bail!("no sign-in field found on this page; name the fields by element number");
        }
        let url = cdp.eval("location.href").await?.as_str().unwrap_or_default().to_string();
        let origin = origin_of(&url).context("this page cannot be signed in to")?;
        // The values are asked for the page's own origin; the vault refuses
        // a secret of another origin.
        let v = self.shared.services.fill_values(secret, &origin).await?;
        if let Some(x) = &v.password {
            self.secrets.lock().unwrap().push(x.clone());
        }
        let mut step = Vec::new();
        let mut last = "";
        for (kind, value, present) in [
            ("username", v.username.as_deref(), has_username),
            ("password", v.password.as_deref(), has_password),
        ] {
            if !present {
                continue;
            }
            let value = value.with_context(|| format!("the stored sign-in has no {kind}"))?;
            let script = format!(
                r#"(() => {{
                if (location.origin !== {} || location.href !== {}) return false;
                const el = document.querySelector('[data-unum-login="{kind}"]');
                if (!el) return false;
                el.focus(); el.value = ''; el.setAttribute('data-unum-filled', '');
                return document.activeElement === el;
            }})()"#,
                json!(origin),
                json!(url)
            );
            if cdp.eval(&script).await? != true {
                bail!("sign-in form changed; read the page and try again");
            }
            cdp.call("Input.insertText", json!({"text": value})).await?;
            step.push(kind);
            last = kind;
        }
        self.submit(&format!(r#"[data-unum-login="{last}"]"#)).await?;
        let mut view = self.view().await?;
        view.filled = step.into_iter().map(str::to_owned).collect();
        if let Err(e) = self.shared.save().await {
            warn!(id = %self.id, "could not save browser state: {e:#}");
        }
        Ok(self.masked(view))
    }

    /// Submits the form of `selector` the way the page expects: its own
    /// submit handling (`requestSubmit`), else Enter in the field.
    async fn submit(&self, selector: &str) -> Result<()> {
        let submitted = self
            .shared
            .cdp
            .eval(&format!(
                r#"(() => {{
                const el = document.querySelector({sel});
                if (!el || !el.form) return false;
                const button = el.form.querySelector('button[type=submit], input[type=submit], button:not([type])');
                el.form.requestSubmit(button || undefined);
                return true;
            }})()"#,
                sel = json!(selector)
            ))
            .await?;
        if submitted != true {
            self.key("Enter").await?;
        }
        self.settle().await;
        Ok(())
    }

    /// Prepares a one-time code for the field `r` of the current page. The
    /// field must be a text field; the code is bound to it, to the page and
    /// to a key that never leaves this browser.
    pub async fn code_challenge(&self, r: u32) -> Result<CodeChallenge> {
        let _busy = self.agent_lock().await?;
        let cdp = &self.shared.cdp;
        let marker = Uuid::new_v4();
        let ok = self
            .on_element(
                r,
                &format!(
                    "const t = (el.type || 'text').toLowerCase(); \
                     if (el.tagName !== 'INPUT' || !['text', 'tel', 'number', 'password', ''].includes(t) || el.disabled || el.readOnly) return 'no'; \
                     el.dataset.unumChallenge = '{marker}'; return 'ok';"
                ),
            )
            .await?;
        if ok != "ok" {
            bail!("element {r} is not a text field for a code");
        }
        let url = cdp.eval("location.href").await?.as_str().unwrap_or_default().to_string();
        let origin = origin_of(&url).context("this page cannot take a code")?;
        let key = crypto_box::SecretKey::generate(&mut crypto_box::aead::OsRng);
        let public_key = *key.public_key().as_bytes();
        *self.verification.lock().unwrap() = Some(Verification { key, url, marker, issued: Instant::now() });
        Ok(CodeChallenge { origin, public_key })
    }

    /// Types the sealed code into the challenged field, if the page is still
    /// the one it was asked for. The code is masked in everything returned.
    pub async fn enter_code(&self, req: EnterCode) -> Result<PageView> {
        let _busy = self.agent_lock().await?;
        let cdp = &self.shared.cdp;
        let p = self
            .verification
            .lock()
            .unwrap()
            .take()
            .filter(|p| p.issued.elapsed() < Duration::from_secs(180))
            .context("the code request expired; ask again")?;
        let bytes = p.key.unseal(&req.sealed_code).map_err(|_| anyhow!("invalid verification response"))?;
        if !(4..=12).contains(&bytes.len()) || !bytes.iter().all(u8::is_ascii_alphanumeric) {
            bail!("invalid verification code format");
        }
        let code = String::from_utf8(bytes).map_err(|_| anyhow!("invalid code"))?;
        self.secrets.lock().unwrap().push(code.clone());
        let selector = format!("[data-unum-challenge='{}']", p.marker);
        let script = format!(
            r#"(() => {{
            if (location.href !== {url}) return false;
            const el = document.querySelector({sel});
            if (!el) return false;
            el.focus(); el.value = ''; el.setAttribute('data-unum-filled', '');
            return document.activeElement === el;
        }})()"#,
            url = json!(p.url),
            sel = json!(selector)
        );
        if cdp.eval(&script).await? != true {
            bail!("the page changed before the code arrived; read it and ask again");
        }
        cdp.call("Input.insertText", json!({"text": code})).await?;
        if req.submit {
            self.submit(&selector).await?;
        } else {
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
        let view = self.view().await?;
        if let Err(e) = self.shared.save().await {
            warn!(id = %self.id, "could not save browser state: {e:#}");
        }
        Ok(self.masked(view))
    }
}

// This key never leaves this browser and is consumed before any submission.
struct Verification {
    key: crypto_box::SecretKey,
    url: String,
    marker: Uuid,
    issued: Instant,
}

impl Shared {
    async fn on_request(&self, p: Value) {
        let id = p["requestId"].as_str().unwrap_or_default().to_string();
        let url = p.pointer("/request/url").and_then(Value::as_str).unwrap_or_default();
        if let Some(site) = host_of(url).and_then(|h| site_of(&h)) {
            self.ensure_loaded(site).await;
        }
        if let Err(e) = self.cdp.call("Fetch.continueRequest", json!({"requestId": id})).await {
            debug!("continue request: {e:#}");
        }
        self.flush_scripts().await;
    }

    async fn ensure_loaded(&self, site: String) {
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
                 if (sessionStorage.getItem('__unum_restored')) return; \
                 for (const [k, v] of Object.entries(d)) if (localStorage.getItem(k) === null) localStorage.setItem(k, v); \
                 sessionStorage.setItem('__unum_restored', '1'); }} catch (e) {{}} }})()"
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
        let cookies = self.context.cookies().await?;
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
