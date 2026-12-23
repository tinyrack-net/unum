//! One browser session: a private Chromium context, one page, and the sign-in state
//! of every site it touched.

use std::{
    collections::{BTreeMap, HashMap, HashSet},
    path::PathBuf,
    sync::{Arc, Mutex as StdMutex},
    time::{Duration, Instant},
};

use anyhow::{Context, Result, anyhow, bail};
use cdp::{BrowserContext, Cdp};
use serde_json::{Value, json};
use tokio::sync::{Mutex, OnceCell};
use tracing::{debug, warn};
use unum_proto::browser::{
    Action, BrowserState, CodeChallenge, Element, FillRequest, FillValues, LoginField, PageView, Screenshot,
    SiteState,
};
use uuid::Uuid;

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

enum Backend {
    External(String),
    Embedded(PathBuf),
}

pub struct Services {
    backend: Backend,
    vault: vault::BrowserVault,
}
impl Services {
    pub fn new(cdp_url: String, vault: vault::BrowserVault) -> Self {
        Self { backend: Backend::External(cdp_url), vault }
    }
    /// Opt in to a bundled, trusted single-page host fixed by the operator.
    pub fn embedded(executable: PathBuf, vault: vault::BrowserVault) -> Self {
        Self { backend: Backend::Embedded(executable), vault }
    }
    async fn open_page(
        &self,
        offline: bool,
    ) -> Result<(BrowserContext, Cdp, Option<tokio::task::JoinHandle<()>>)> {
        match &self.backend {
            Backend::External(url) => {
                let (context, page) = if offline {
                    BrowserContext::open_offline(url).await?
                } else {
                    BrowserContext::open(url).await?
                };
                Ok((context, page, None))
            }
            Backend::Embedded(executable) => {
                let (context, page, reaper) = embedded::spawn(executable, offline)?;
                Ok((context, page, Some(reaper)))
            }
        }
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

mod document;
mod embedded;
mod pod_capture;
mod stream;
mod viewer;
pub use viewer::HANDOFF_IDLE;

/// Shared by AX and detached DOM. Never recycle a number inside a session,
/// even if Chromium reuses backend ids after navigation.
#[derive(Default)]
struct ElementRegistry {
    loader: String,
    last: u32,
    by_node: HashMap<u64, u32>,
    by_ref: HashMap<u32, u64>,
}
impl ElementRegistry {
    fn document(&mut self, loader: String) {
        if self.loader != loader {
            self.loader = loader;
            self.by_ref.clear();
            self.by_node.clear();
        }
    }
    fn register(&mut self, node: u64) -> Result<u32> {
        if let Some(&r) = self.by_node.get(&node) {
            return Ok(r);
        }
        self.last = self.last.checked_add(1).context("element numbers exhausted; reopen browser")?;
        self.by_node.insert(node, self.last);
        self.by_ref.insert(self.last, node);
        Ok(self.last)
    }
}

pub struct Session {
    reaper: Mutex<Option<tokio::task::JoinHandle<()>>>,
    viewer: Mutex<Option<viewer::Lease>>,
    private_documents: StdMutex<HashSet<String>>,
    refs: StdMutex<ElementRegistry>,
    verification: StdMutex<Option<Verification>>,
    pub id: Uuid,
    shared: Arc<Shared>,
    /// Values typed from the vault; masked in everything returned.
    secrets: StdMutex<Vec<String>>,
    used: StdMutex<Instant>,
    /// Serializes actions and permanently revokes stale handles on close.
    busy: Mutex<()>,
    closed: tokio::sync::watch::Sender<bool>,
}

impl Session {
    pub async fn open(services: Arc<Services>) -> Result<Self> {
        let (context, cdp, reaper) = services.open_page(false).await?;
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
            reaper: Mutex::new(reaper),
            id,
            shared,
            secrets: StdMutex::default(),
            private_documents: StdMutex::default(),
            refs: StdMutex::default(),
            verification: StdMutex::default(),
            used: StdMutex::new(Instant::now()),
            busy: Mutex::default(),
            closed: tokio::sync::watch::Sender::new(false),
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
        self.finish(true).await;
    }

    /// Revoke the session without flushing any state during a browser reset.
    pub async fn discard(&self) {
        self.finish(false).await;
    }

    /// Wake requests waiting for user input even if the session is already closed.
    pub async fn wait_closed(&self) {
        let _ = self.closed.subscribe().wait_for(|closed| *closed).await;
    }

    async fn finish(&self, save: bool) {
        let _busy = self.busy.lock().await;
        if self.closed.send_replace(true) {
            return;
        }
        if save
            && self.viewer.lock().await.is_none()
            && let Err(e) = self.shared.save().await
        {
            warn!(id = %self.id, "could not save browser state: {e:#}");
        }
        if let Err(e) = self.shared.context.dispose().await {
            warn!(id = %self.id, "could not dispose browser context: {e:#}");
        }
        if let Some(reaper) = self.reaper.lock().await.take()
            && !matches!(tokio::time::timeout(Duration::from_secs(10), reaper).await, Ok(Ok(())))
        {
            warn!(id = %self.id, "embedded browser cleanup did not complete in time");
        }
    }

    fn mask(&self, s: &str) -> String {
        let mut out = s.to_string();
        for v in self.secrets.lock().unwrap().iter().filter(|v| !v.is_empty()) {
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
                self.focus(self.node(r#ref).await?, "plain", None).await?;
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
        self.result().await
    }

    async fn result(&self) -> Result<PageView> {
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

    async fn node(&self, r: u32) -> Result<u64> {
        let loader = self.frame_value("loaderId").await?;
        let mut refs = self.refs.lock().unwrap();
        refs.document(loader);
        refs.by_ref.get(&r).copied().context("unknown or stale element; read the page again")
    }
    // Backend IDs stay bound to the original node even if the page replaces it.
    async fn on_node(&self, node: u64, body: &str) -> Result<Value> {
        let cdp = &self.shared.cdp;
        let object = cdp.call("DOM.resolveNode", json!({"backendNodeId":node})).await?;
        let id = object["object"]["objectId"].as_str().context("element gone")?;
        let result=cdp.call("Runtime.callFunctionOn",json!({"objectId":id,"functionDeclaration":format!("function(){{ {body} }}"),"returnByValue":true})).await;
        let _ = cdp.call("Runtime.releaseObject", json!({"objectId":id})).await;
        result?.pointer("/result/value").cloned().context("element unavailable; refresh the page view")
    }
    async fn locate(&self, r: u32) -> Result<(f64, f64)> {
        let xy = self.on_node(self.node(r).await?, r#"
            if (!this.isConnected || this.ownerDocument !== document || this.matches(':disabled') ||
                this.closest('[inert],[aria-disabled=true]')) return null;
            this.scrollIntoView({block:'center',inline:'center'});
            const b=this.getBoundingClientRect();
            const x=b.left+b.width/2, y=b.top+b.height/2;
            if (!b.width || !b.height || !this.checkVisibility({opacityProperty:true,visibilityProperty:true})) return null;
            const hit=this.getRootNode().elementFromPoint(x,y);
            return hit && this.contains(hit) ? [x,y] : null;
        "#).await?;
        anyhow::ensure!(!xy.is_null(), "element detached, disabled or obscured; read the page again");
        Ok(serde_json::from_value(xy)?)
    }
    async fn view(&self) -> Result<PageView> {
        let loader = self.frame_value("loaderId").await?;
        let tree = self.shared.cdp.call("Accessibility.getFullAXTree", json!({})).await?;
        let nodes = tree["nodes"].as_array().context("no accessibility tree")?;
        let url = self.frame_value("url").await?;
        self.shared.remember_storage(&url).await;
        anyhow::ensure!(loader == self.frame_value("loaderId").await?, "document changed during capture");
        let mut refs = self.refs.lock().unwrap();
        refs.document(loader);
        let mut elements = vec![];
        let mut lines = vec![];
        let mut hidden = HashSet::new();
        for n in nodes {
            let role = n["role"]["value"].as_str().unwrap_or_default();
            let prop = |key: &str| {
                n["properties"]
                    .as_array()
                    .is_some_and(|ps| ps.iter().any(|p| p["name"] == key && p["value"]["value"] != false))
            };
            // Never return field values, including editable descendants.
            let private = hidden.contains(n["nodeId"].as_str().unwrap_or_default());
            if private || prop("editable") || matches!(role, "textbox" | "searchbox" | "spinbutton") {
                hidden.extend(n["childIds"].as_array().into_iter().flatten().filter_map(Value::as_str));
            }
            if private || n["ignored"] == true {
                continue;
            }
            let name = n["name"]["value"].as_str().unwrap_or_default();
            if role == "StaticText" {
                lines.push(name);
                continue;
            }
            if role == "RootWebArea"
                || prop("disabled")
                || !(prop("focusable")
                    || prop("editable")
                    || matches!(
                        role,
                        "link" | "button" | "menuitem" | "option" | "tab" | "checkbox" | "radio" | "switch"
                    ))
            {
                continue;
            }
            let Some(node) = n["backendDOMNodeId"].as_u64() else { continue };
            elements.push(Element { r#ref: refs.register(node)?, role: role.into(), name: name.to_owned() });
        }
        let title = nodes.first().and_then(|n| n["name"]["value"].as_str()).unwrap_or_default().to_owned();
        Ok(PageView { url, title, elements, text: lines.join("\n") })
    }

    pub async fn screenshot(&self) -> Result<Screenshot> {
        let _busy = self.agent_lock().await?;
        let cdp = &self.shared.cdp;
        // CSS masking misses custom widgets and shadow roots. Don't capture
        // a document that has received private input, even after a SPA update.
        let loader = self.frame_value("loaderId").await?;
        anyhow::ensure!(
            !self.private_documents.lock().unwrap().contains(&loader),
            "screenshot unavailable on a document with private input"
        );
        let r = cdp.call("Page.captureScreenshot", json!({"format": "jpeg", "quality": 70})).await;
        let jpeg = r?.get("data").and_then(Value::as_str).context("no screenshot")?.to_string();
        Ok(Screenshot { jpeg_base64: jpeg })
    }

    async fn frame_value(&self, key: &str) -> Result<String> {
        let tree = self.shared.cdp.call("Page.getFrameTree", json!({})).await?;
        Ok(tree["frameTree"]["frame"][key].as_str().context("missing document")?.to_owned())
    }

    pub async fn origin(&self) -> Result<String> {
        origin_of(&self.frame_value("url").await?).context("open a website first")
    }

    async fn mark_private(&self) -> Result<()> {
        let loader = self.frame_value("loaderId").await?;
        self.private_documents.lock().unwrap().insert(loader);
        Ok(())
    }

    async fn focus(&self, node: u64, kind: &str, url: Option<&str>) -> Result<()> {
        let script = format!(
            r#"
            const kind={}, url={};
            const valid=()=>this.isConnected && this.ownerDocument===document && window===top &&
              (!url || location.href===url) && !this.disabled && !this.readOnly && this.checkVisibility();
            const password=this.matches('input[type=password]');
            const code=this.matches('[autocomplete~=one-time-code]');
            if(!valid() || !(this.isContentEditable || this.matches('textarea') ||
               (this.matches('input') && ['text','tel','email','number','password','search','url'].includes(this.type)))) return false;
            if(kind==='plain' && (code || this.hasAttribute('data-unum-filled'))) return false;
            if(kind==='password' ? !password || code : password || (kind==='username' && code)) return false;
            if(kind==='check') return true;
            this.focus();
            if(this.isContentEditable) getSelection().selectAllChildren(this);
            else this.select();
            if(kind!=='plain') this.setAttribute('data-unum-filled','');
            return valid() && this.getRootNode().activeElement===this && (kind!=='password'||this.type==='password');
        "#,
            json!(kind),
            json!(url)
        );
        if self.on_node(node, &script).await? != true {
            bail!(
                "invalid password or code field; check the target and use the appropriate secure input tool"
            )
        }
        Ok(())
    }

    pub async fn fill_secret(&self, r: u32, secret: Uuid, field: LoginField) -> Result<PageView> {
        let _busy = self.agent_lock().await?;
        self.verification.lock().unwrap().take();
        let node = self.node(r).await?;
        let url = self.frame_value("url").await?;
        let origin = origin_of(&url).context("open a website first")?;
        let v = self.shared.services.fill_values(secret, &origin).await?;
        let (kind, value) = match field {
            LoginField::Username => ("username", v.username),
            LoginField::Password => ("password", v.password),
        };
        self.mark_private().await?;
        self.focus(node, kind, Some(&url)).await?;
        let value = value.context("missing credential field")?;
        self.secrets.lock().unwrap().push(value.clone());
        self.shared.cdp.call("Input.insertText", json!({"text":value})).await?;
        self.settle().await;
        self.result().await
    }

    pub async fn code_challenge(&self, refs: &[u32]) -> Result<CodeChallenge> {
        let _busy = self.agent_lock().await?;
        anyhow::ensure!(matches!(refs.len(), 1 | 4..=12), "select one field or one per character");
        let url = self.frame_value("url").await?;
        let origin = origin_of(&url).context("open a website first")?;
        let mut nodes = vec![];
        for &r in refs {
            let node = self.node(r).await?;
            anyhow::ensure!(!nodes.contains(&node), "duplicate field");
            self.focus(node, "check", Some(&url)).await?;
            nodes.push(node);
        }
        let key = crypto_box::SecretKey::generate(&mut crypto_box::aead::OsRng);
        let public_key = *key.public_key().as_bytes();
        *self.verification.lock().unwrap() = Some(Verification { key, url, nodes, issued: Instant::now() });
        Ok(CodeChallenge { origin, public_key })
    }

    pub async fn enter_code(&self, sealed: &[u8]) -> Result<PageView> {
        let _busy = self.agent_lock().await?;
        let p = self
            .verification
            .lock()
            .unwrap()
            .take()
            .filter(|p| p.issued.elapsed() < Duration::from_secs(180))
            .context("code expired")?;
        let bytes = p.key.unseal(sealed).map_err(|_| anyhow!("invalid verification response"))?;
        anyhow::ensure!(
            (4..=12).contains(&bytes.len())
                && bytes.iter().all(u8::is_ascii_alphanumeric)
                && (p.nodes.len() == 1 || bytes.len() == p.nodes.len()),
            "invalid code length or format"
        );
        let code = String::from_utf8(bytes)?;
        self.secrets.lock().unwrap().push(code.clone());
        self.mark_private().await?;
        let width = code.len() / p.nodes.len();
        for (i, node) in p.nodes.into_iter().enumerate() {
            self.focus(node, "code", Some(&p.url)).await?;
            self.shared.cdp.call("Input.insertText", json!({"text":&code[i*width..(i+1)*width]})).await?;
        }
        self.settle().await;
        self.result().await
    }
}

struct Verification {
    key: crypto_box::SecretKey,
    url: String,
    nodes: Vec<u64>,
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
            if let Err(e) = self
                .cdp
                .call(
                    "Page.addScriptToEvaluateOnNewDocument",
                    json!({"source": src, "worldName": "unum-storage"}),
                )
                .await
            {
                warn!("could not add the storage restore script: {e:#}");
            }
        }
    }

    /// Puts a site's saved state into the browser before its first request.
    async fn load(&self, site: String) {
        let mut state = match self.services.state(&site).await {
            Ok(s) => s,
            Err(e) => {
                warn!(%site, "could not load saved state: {e:#}");
                return;
            }
        };
        if let Ok(j) = serde_json::to_string(&state) {
            self.saved.lock().await.insert(site.clone(), j);
        }
        // The Vault groups records by site, not by origin. Never restore a
        // foreign record or turn an opaque partition into a regular cookie.
        state.cookies.retain(|c| cookie_site(c).as_ref() == Some(&site));
        state.local_storage.retain(|origin, _| {
            origin_of(origin).as_ref() == Some(origin)
                && host_of(origin).and_then(|h| site_of(&h)).as_ref() == Some(&site)
        });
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
                "(() => {{ if (window !== top) return; const d = {data}[location.origin]; if (!d) return; try {{ \
                 if (sessionStorage.getItem('__unum_restored')) return; \
                 for (const [k, v] of Object.entries(d)) if (localStorage.getItem(k) === null) localStorage.setItem(k, v); \
                 sessionStorage.setItem('__unum_restored', '1'); }} catch (e) {{}} }})()"
            );
            self.scripts.lock().await.push(src);
        }
    }

    /// Bind the read to the browser-reported origin. Evaluating localStorage
    /// in the current page after a redirect could save B's data as A's.
    async fn remember_storage(&self, url: &str) {
        let Some(origin) = origin_of(url) else { return };
        let Ok(v) = self
            .cdp
            .call(
                "DOMStorage.getDOMStorageItems",
                json!({"storageId":{"securityOrigin":origin,"isLocalStorage":true}}),
            )
            .await
        else {
            return;
        };
        let Some(entries) = v["entries"].as_array() else { return };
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
        for c in cookies["cookies"].as_array().context("invalid browser cookie response")? {
            // Session cookies are kept too: the browser is short-lived, the
            // sign-in should not be.
            if let Some(site) = cookie_site(c) {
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

fn cookie_site(c: &Value) -> Option<String> {
    if c["partitionKeyOpaque"] == true {
        return None;
    }
    site_of(c["domain"].as_str()?)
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
    // Never widen a host-only cookie to a domain cookie on round-trip.
    if let Some(host) = c["domain"].as_str().filter(|d| !d.starts_with('.')) {
        let scheme = if c["secure"] == true || c["sourceScheme"] == "Secure" { "https" } else { "http" };
        p.as_object_mut().unwrap().remove("domain");
        p["url"] = json!(format!("{scheme}://{host}/"));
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
    fn cookie_scope_is_not_widened() {
        let host = cookie_param(&json!({"domain":"a.example.org", "secure":true}));
        assert_eq!(host["url"], "https://a.example.org/");
        assert!(host.get("domain").is_none());
        let domain = cookie_param(&json!({"domain":".example.org"}));
        assert_eq!(domain["domain"], ".example.org");
        assert!(cookie_site(&json!({"domain":"a.example.org", "partitionKeyOpaque":true})).is_none());
    }

    #[test]
    fn session_cookies_have_no_expiry() {
        let p =
            cookie_param(&json!({"name": "a", "value": "b", "domain": "x.com", "expires": -1, "size": 2}));
        assert!(p.get("expires").is_none() && p.get("size").is_none());
    }
}
