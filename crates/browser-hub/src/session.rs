//! One independent page in a disposable conversation/profile context.

use std::{
    collections::{BTreeMap, HashMap, HashSet},
    path::PathBuf,
    sync::{Arc, Mutex as StdMutex},
    time::{Duration, Instant},
};

use anyhow::{Context, Result, anyhow, bail};
use cdp::{BrowserContext, Cdp};
use serde_json::{Value, json};
use tokio::sync::Mutex;
use tracing::{debug, warn};
use unum_proto::browser::{
    Action, BrowserState, CodeChallenge, Element, FillRequest, FillValues, LoginField, PageView, Screenshot,
    SiteState,
};
use uuid::Uuid;

mod operations;
pub use operations::{Obscured, Target};
const MASK: &str = "••••";

/// Page-provided suggestions only. Never open a popup or follow a URL automatically.
const POPUPS_JS: &str = r#"(() => {
 const queue=[];
 function offer(u){try{const url=new URL(u,location.href);if(queue.length<4&&url.href.length<=2048&&['https:','http:'].includes(url.protocol)&&!url.password&&!url.username)queue.push(url.href);}catch{}}
 Object.defineProperty(window,'open',{value:u=>{if(u)offer(u);return null;}});
 const external=t=>t&&!['_self','_top','_parent'].includes(t.toLowerCase());
 const base=()=>document.querySelector('base[target]')?.target;
 window.addEventListener('click',e=>{const a=e.composedPath().find(el=>el?.matches?.('a[href],area[href]'));if(a&&external(a.target||base())){e.preventDefault();offer(a.href);}},true);
 window.addEventListener('submit',e=>{if(external(e.submitter?.formTarget||e.target.target||base()))e.preventDefault();},true);
 Object.defineProperty(window,'__unumNextPopup',{value:()=>queue.shift()||null});
})()"#;

enum Backend {
    External(String),
    Embedded(PathBuf),
}

pub struct Services {
    backend: Backend,
    vault: vault::BrowserVault,
    yields: bool,
}
impl Services {
    /// Never replace a site's state that another session saved after this one read it.
    pub fn yielding(mut self, yields: bool) -> Self {
        self.yields = yields;
        self
    }
    pub fn new(cdp_url: String, vault: vault::BrowserVault) -> Self {
        Self { backend: Backend::External(cdp_url), vault, yields: false }
    }
    /// Opt in to a bundled, trusted host fixed by the operator.
    pub fn embedded(executable: PathBuf, vault: vault::BrowserVault) -> Self {
        Self { backend: Backend::Embedded(executable), vault, yields: false }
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
                let (context, page, reaper, _) = embedded::spawn(executable, offline)?;
                Ok((context, page, Some(reaper)))
            }
        }
    }
    async fn state(&self, site: &str) -> Result<BrowserState> {
        Ok(self.vault.get_state(site).await?)
    }
    /// Only what belongs to the site, as restored into a page and compared on save.
    async fn own_state(&self, site: &str) -> Result<BrowserState> {
        let mut state = self.state(site).await?;
        state.cookies.retain(|c| cookie_site(c).as_deref() == Some(site));
        state.local_storage.retain(|o, _| {
            origin_of(o).as_ref() == Some(o) && host_of(o).and_then(|h| site_of(&h)).as_deref() == Some(site)
        });
        Ok(state)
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

/// One disposable cookie jar and storage partition. The private control page
/// never renders site content; each user tab gets its own independent target.
struct Profile {
    services: Arc<Services>,
    context: BrowserContext,
    control: Cdp,
    targets: Targets,
    reaper: Mutex<Option<tokio::task::JoinHandle<()>>>,
    tabs: Mutex<Vec<std::sync::Weak<Shared>>>,
    secrets: Arc<StdMutex<Vec<String>>>,
    state: Mutex<Partition>,
}

#[derive(Default)]
struct Partition {
    saved: HashMap<String, String>,
    storage: BTreeMap<String, BTreeMap<String, String>>,
    visited: HashSet<String>,
}

enum Targets {
    Socket(std::net::SocketAddr),
    Pipe(embedded::Channels),
}

enum Page {
    Embedded(BrowserContext),
    External(Cdp, String),
}
impl Page {
    async fn close(self) -> Result<()> {
        match self {
            Self::Embedded(pipe) => pipe.dispose().await?,
            Self::External(root, id) => {
                root.call("Target.closeTarget", json!({"targetId":id})).await?;
            }
        }
        Ok(())
    }
}

impl Profile {
    async fn new(services: Arc<Services>) -> Result<Arc<Self>> {
        let (context, control, reaper, targets) = match &services.backend {
            Backend::External(url) => {
                // Pin discovery and every target to one address. Chrome also
                // rejects non-local DNS names in the WebSocket Host header.
                anyhow::ensure!(cdp::valid_endpoint(url), "invalid browser endpoint");
                let url = reqwest::Url::parse(url)?;
                let host = url.host_str().context("missing browser host")?.trim_matches(['[', ']']);
                let port = url.port_or_known_default().context("missing browser port")?;
                let addr = tokio::net::lookup_host((host, port)).await?.next().context("resolve browser")?;
                let (context, control) = BrowserContext::open(&format!("http://{addr}")).await?;
                (context, control, None, Targets::Socket(addr))
            }
            Backend::Embedded(path) => {
                let (context, control, reaper, channels) = embedded::spawn(path, false)?;
                (context, control, Some(reaper), Targets::Pipe(channels))
            }
        };
        let profile = Arc::new(Self {
            context,
            control,
            services,
            targets,
            reaper: Mutex::new(reaper),
            tabs: Default::default(),
            secrets: Default::default(),
            state: Default::default(),
        });
        // DOMStorage requires a live frame with that origin. Commit a blank,
        // intercepted document so even redirects see restored data before JS.
        let root = &profile.control;
        root.call("Page.enable", json!({})).await?;
        root.call("Network.setBypassServiceWorker", json!({"bypass":true})).await?;
        let mut events = root.events();
        let weak = Arc::downgrade(&profile);
        tokio::spawn(async move {
            while let Ok(ev) = events.recv().await {
                if ev["method"] == "Fetch.requestPaused" {
                    let Some(p) = weak.upgrade() else { break };
                    let response = json!({
                        "requestId":ev["params"]["requestId"], "responseCode":200,
                        "responseHeaders":[
                            {"name":"Content-Type","value":"text/html"},
                            {"name":"Cache-Control","value":"no-store"}
                        ],
                        "body":"PGJvZHk+" // <body>
                    });
                    let _ = p.control.call("Fetch.fulfillRequest", response).await;
                }
            }
        });
        root.call("Fetch.enable", json!({})).await?;
        Ok(profile)
    }

    async fn page(&self) -> Result<(Page, Cdp)> {
        let endpoint = match &self.targets {
            Targets::Pipe(channels) => {
                let (pipe, page) = channels.page().await?;
                return Ok((Page::Embedded(pipe), page));
            }
            Targets::Socket(addr) => *addr,
        };
        // A cancelled sibling open must not leak an untracked target into
        // the surviving context. Finish allocation, then close if abandoned.
        let root = self.control.clone();
        let (tx, rx) = tokio::sync::oneshot::channel();
        tokio::spawn(async move {
            let result = Self::socket_page(root, endpoint).await;
            if let Err(Ok((target, _))) = tx.send(result) {
                let _ = target.close().await;
            }
        });
        rx.await?
    }

    async fn socket_page(root: Cdp, endpoint: std::net::SocketAddr) -> Result<(Page, Cdp)> {
        let info = root.call("Target.getTargetInfo", json!({})).await?;
        let context = info["targetInfo"]["browserContextId"].as_str().context("missing browser context")?;
        let created =
            root.call("Target.createTarget", json!({"browserContextId":context,"url":"about:blank"})).await?;
        let id = created["targetId"].as_str().context("missing tab id")?;
        let target = Page::External(root.clone(), id.to_owned());
        let connected = async {
            let page = Cdp::connect(&format!("ws://{endpoint}/devtools/page/{id}")).await?;
            let info = page.call("Target.getTargetInfo", json!({})).await?;
            anyhow::ensure!(
                info["targetInfo"]["targetId"] == id && info["targetInfo"]["browserContextId"] == context,
                "wrong browser target"
            );
            Ok(page)
        }
        .await;
        match connected {
            Ok(page) => Ok((target, page)),
            Err(e) => {
                let _ = target.close().await;
                Err(e)
            }
        }
    }

    async fn remove(&self, id: Uuid) {
        let mut tabs = self.tabs.lock().await;
        tabs.retain(|tab| tab.upgrade().is_some_and(|t| t.id != id));
        if !tabs.is_empty() {
            return;
        }
        if let Err(e) = self.context.dispose().await {
            warn!(%id,"could not dispose browser context: {e:#}");
        }
        if let Some(reaper) = self.reaper.lock().await.take()
            && !matches!(tokio::time::timeout(Duration::from_secs(10), reaper).await, Ok(Ok(())))
        {
            warn!(%id,"embedded browser cleanup did not complete in time");
        }
    }
}

struct Shared {
    dialogs: cdp::Dialogs,
    id: Uuid,
    profile: Arc<Profile>,
    cdp: Cdp,
    page: StdMutex<Option<Page>>,
    // Fail closed on out-of-scope document requests, before restoring site state.
    allowed: StdMutex<operations::Documents>,
    main_frame: String,
    blocked_origin: StdMutex<Option<String>>,
    manual: std::sync::atomic::AtomicBool,
    generation: std::sync::atomic::AtomicU64,
}

mod dialog;
mod document;
mod embedded;
mod file_preview;
pub use file_preview::FileViewport;
mod pod_capture;
mod stream;
mod viewer;
mod wait;
pub use viewer::HANDOFF_IDLE;
pub use wait::{WAIT_DEFAULT, WAIT_MAX, WaitFor};

/// Shared by AX and detached DOM. Never recycle a number inside a session,
/// even if Chromium reuses backend ids after navigation.
#[derive(Default)]
struct ElementRegistry {
    loader: String,
    last: u32,
    by_node: HashMap<u64, u32>,
    by_ref: HashMap<u32, u64>,
    frames: HashMap<u64, document::FrameBinding>,
}
impl ElementRegistry {
    fn document(&mut self, loader: String) {
        if self.loader != loader {
            self.loader = loader;
            self.by_ref.clear();
            self.by_node.clear();
            self.frames.clear();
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
    dialog_key: StdMutex<(u64, Uuid)>,
    viewer: Mutex<Option<viewer::Lease>>,
    observers: StdMutex<Option<stream::Observers>>,
    private_documents: StdMutex<HashSet<String>>,
    refs: StdMutex<ElementRegistry>,
    verification: StdMutex<Option<Verification>>,
    pub id: Uuid,
    shared: Arc<Shared>,
    /// Values typed from the vault; masked in everything returned.
    secrets: Arc<StdMutex<Vec<String>>>,
    history: StdMutex<std::collections::VecDeque<String>>,
    used: StdMutex<Instant>,
    /// Serializes actions and permanently revokes stale handles on close.
    busy: Mutex<()>,
    closed: tokio::sync::watch::Sender<bool>,
}

impl Session {
    pub async fn open(services: Arc<Services>) -> Result<Self> {
        Self::tab(Profile::new(services).await?).await
    }

    pub async fn sibling(&self) -> Result<Self> {
        let _guard = self.busy.lock().await;
        anyhow::ensure!(!self.disconnected(), "browser closed");
        Self::tab(self.shared.profile.clone()).await
    }

    async fn tab(profile: Arc<Profile>) -> Result<Self> {
        let (page, cdp) = profile.page().await?;
        let id = Uuid::new_v4();
        let shared = Arc::new(Shared {
            dialogs: cdp.track_dialogs(),
            id,
            profile: profile.clone(),
            cdp: cdp.clone(),
            page: StdMutex::new(Some(page)),
            allowed: Default::default(),
            main_frame: cdp.call("Page.getFrameTree", json!({})).await?["frameTree"]["frame"]["id"]
                .as_str()
                .context("missing main frame")?
                .to_owned(),
            blocked_origin: Default::default(),
            manual: Default::default(),
            generation: Default::default(),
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
        // Keep document checks and authenticated downloads on the intercepted network path.
        cdp.call("Network.setBypassServiceWorker", json!({"bypass":true})).await?;
        cdp.call("Page.addScriptToEvaluateOnNewDocument", json!({"source": POPUPS_JS})).await?;
        // The viewer streams the tab, not Chromium's native passkey dialog.
        // No authenticators are attached to this disposable browser. Keep the
        // page interactive so the user can choose another sign-in method.
        cdp.call("WebAuthn.enable", json!({"enableUI": false})).await?;
        cdp.call("Fetch.enable", json!({"patterns": [{"urlPattern": "*", "requestStage": "Request"}]}))
            .await?;
        profile.tabs.lock().await.push(Arc::downgrade(&shared));
        Ok(Self {
            id,
            shared,
            secrets: profile.secrets.clone(),
            private_documents: StdMutex::default(),
            refs: StdMutex::default(),
            verification: StdMutex::default(),
            history: Default::default(),
            used: StdMutex::new(Instant::now()),
            busy: Mutex::default(),
            closed: tokio::sync::watch::Sender::new(false),
            dialog_key: Default::default(),
            viewer: Mutex::default(),
            observers: StdMutex::default(),
        })
    }

    pub fn disconnected(&self) -> bool {
        *self.closed.borrow() || self.shared.cdp.disconnected() || self.shared.profile.control.disconnected()
    }

    pub fn idle_for(&self) -> Duration {
        self.used.lock().unwrap().elapsed()
    }

    fn touch(&self) {
        *self.used.lock().unwrap() = Instant::now();
    }

    /// Save the shared state, close this target and dispose on last tab.
    pub async fn close(&self) {
        let _ = self.close_saved().await;
    }

    /// Like `close`, but reports whether the sign-in state reached the vault.
    pub async fn close_saved(&self) -> Result<()> {
        self.finish(true).await
    }

    /// Revoke the session without flushing any state during a browser reset.
    pub async fn discard(&self) {
        let _ = self.finish(false).await;
    }

    /// Wake requests waiting for user input even if the session is already closed.
    pub async fn wait_closed(&self) {
        let _ = self.closed.subscribe().wait_for(|closed| *closed).await;
    }

    async fn finish(&self, save: bool) -> Result<()> {
        let _busy = self.busy.lock().await;
        self.finish_locked(save).await
    }
    /// Whether the sign-in state was saved.
    pub async fn close_by_agent(&self) -> Result<bool> {
        let _guard = self.agent_lock().await?;
        Ok(self.finish_locked(true).await.is_ok())
    }
    async fn finish_locked(&self, save: bool) -> Result<()> {
        if self.closed.send_replace(true) {
            return Ok(());
        }
        self.shared.manual.store(false, std::sync::atomic::Ordering::Release);
        self.shared.dialogs.revoke();
        let mut saved = Ok(());
        self.observers.lock().unwrap().take();
        if save
            && self.viewer.lock().await.as_ref().is_none_or(|lease| lease.direct)
            && let Err(e) = self.shared.save().await
        {
            warn!(id = %self.id, "could not save browser state: {e:#}");
            saved = Err(e);
        }
        self.shared.close().await;
        saved
    }

    fn mask(&self, s: &str) -> String {
        let mut out = s.to_string();
        for v in self.secrets.lock().unwrap().iter().filter(|v| !v.is_empty()) {
            out = out.replace(v.as_str(), MASK);
        }
        out
    }

    fn masked(&self, mut v: PageView) -> PageView {
        v.url = self.mask(v.url.split(['?', '#']).next().unwrap_or_default());
        v.title = self.mask(&v.title);
        v.text = self.mask(&v.text);
        for e in &mut v.elements {
            e.name = self.mask(&e.name);
            for label in &mut e.selected {
                *label = self.mask(label);
            }
        }
        v
    }

    pub async fn agent_url(&self) -> Result<String> {
        let _busy = self.agent_lock().await?;
        self.current_url().await
    }
    async fn current_url(&self) -> Result<String> {
        if let Some(url) = self.pending_url() {
            return Ok(url);
        }
        let url = self.frame_value("url").await;
        self.pending_url().map(Ok).unwrap_or(url)
    }
    pub async fn popup(&self) -> Result<String> {
        let _guard = self.agent_lock().await?;
        let v = self.shared.cdp.eval("window.__unumNextPopup?.() ?? null").await?;
        let url = v.as_str().context("no pending popup")?;
        anyhow::ensure!(url.len() <= 2048 && origin_of(url).is_some(), "invalid popup");
        Ok(url.to_owned())
    }
    pub fn activity(&self) -> Vec<String> {
        self.history.lock().unwrap().iter().cloned().collect()
    }
    pub async fn act(&self, action: Action) -> Result<PageView> {
        let _busy = self.agent_lock().await?;
        let url = match &action {
            Action::Navigate { url } => url.clone(),
            _ => self.frame_value("url").await?,
        };
        let _scope = self.scope(
            [url.as_str()],
            Some(&url),
            matches!(
                action,
                Action::Click { .. }
                    | Action::Select { .. }
                    | Action::Press { .. }
                    | Action::Type { submit: true, .. }
            ),
        )?;
        self.act_locked(action).await
    }
    async fn act_locked(&self, action: Action) -> Result<PageView> {
        let cdp = &self.shared.cdp;
        if !matches!(action, Action::Snapshot) {
            self.verification.lock().unwrap().take();
        }
        let event = match &action {
            Action::Navigate { .. } => "open",
            Action::Click { .. } => "click",
            Action::Type { .. } => "type",
            Action::Press { .. } => "key",
            Action::Select { .. } => "select",
            Action::Scroll { .. } => "scroll",
            Action::Back => "back",
            Action::Snapshot => "read",
        };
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
                let target = self.inspect_control(Some(r#ref), false, true, None).await?;
                self.type_plain(r#ref, &target, &text, submit).await?;
                self.settle().await;
            }
            Action::Press { key } => {
                self.inspect_control(None, true, false, None).await?;
                self.key(&key).await?;
                self.settle().await;
            }
            Action::Select { r#ref, value } => {
                let target = self.inspect_select(r#ref, &value).await?;
                self.activate(&target).await?;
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
        self.record_action(event);
        self.result().await
    }

    fn record_action(&self, event: &str) {
        let mut h = self.history.lock().unwrap();
        if h.len() == 12 {
            h.pop_front();
        }
        h.push_back(event.into());
    }

    async fn result(&self) -> Result<PageView> {
        let view = self.view(true).await?;
        anyhow::ensure!(
            self.shared.allowed.lock().unwrap().permits(&view.url),
            "page changed; access required"
        );
        if let Err(e) = self.shared.save().await {
            warn!(id = %self.id, "could not save browser state: {e:#}");
        }
        Ok(self.masked(view))
    }

    async fn navigate(&self, url: &str) -> Result<()> {
        let cdp = &self.shared.cdp;
        self.shared.profile.load(url, true).await?;
        let revision = self.dialog_revision();
        let mut events = cdp.events();
        let r = cdp.call("Page.navigate", json!({"url": url})).await?;
        if let Some(err) = r.get("errorText").and_then(Value::as_str) {
            bail!("could not open page: {err}");
        }
        let loaded = async {
            while let Ok(ev) = events.recv().await {
                if ev.get("method").and_then(Value::as_str) == Some("Page.loadEventFired") {
                    break;
                }
            }
        };
        tokio::select! {
            _ = self.interrupted(revision) => bail!("browser dialog interrupted navigation"),
            _ = tokio::time::timeout(Duration::from_secs(20), loaded) => {}
        }
        tokio::time::sleep(Duration::from_millis(300)).await;
        Ok(())
    }

    /// Waits for a navigation or page update an action may have started.
    async fn settle(&self) {
        tokio::select! { biased;
            _ = self.interrupted(self.dialog_revision()) => (),
            _ = self.settle_page() => (),
        }
    }
    async fn settle_page(&self) {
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
        let (node, frame) = {
            let mut refs = self.refs.lock().unwrap();
            refs.document(loader);
            let node =
                refs.by_ref.get(&r).copied().context("unknown or stale element; read the page again")?;
            (node, refs.frames.get(&node).cloned())
        };
        if let Some(binding) = frame {
            self.validate_scope_frame(&binding).await?;
        }
        Ok(node)
    }
    // Backend IDs stay bound to the original node even if the page replaces it.
    async fn locate(&self, r: u32) -> Result<(f64, f64)> {
        let xy = self
            .inspect_node(
                self.node(r).await?,
                concat!(include_str!("session/blockers.js"), "\nreturn layers.point(this);"),
            )
            .await?;
        if xy == "obscured" {
            return Err(Obscured.into());
        }
        anyhow::ensure!(!xy.is_null(), "element detached, disabled or obscured; read the page again");
        Ok(serde_json::from_value(xy)?)
    }
    /// `selections` adds the selected options of native selects.
    async fn view(&self, selections: bool) -> Result<PageView> {
        let loader = self.frame_value("loaderId").await?;
        let tree = self.shared.cdp.call("Accessibility.getFullAXTree", json!({})).await?;
        let nodes = tree["nodes"].as_array().context("no accessibility tree")?;
        // The tree cannot tell a native select from an ARIA widget or a text
        // input with suggestions, whose value must stay private.
        let mut selected = HashMap::new();
        if selections
            && nodes.iter().any(|n| matches!(n["role"]["value"].as_str(), Some("combobox" | "listbox")))
        {
            let snapshot =
                self.shared.cdp.call("DOMSnapshot.captureSnapshot", json!({"computedStyles": []})).await?;
            for (i, labels) in document::selections(&snapshot) {
                if let Some(node) = snapshot["documents"][0]["nodes"]["backendNodeId"][i].as_u64() {
                    selected.insert(node, labels);
                }
            }
        }
        let url = self.frame_value("url").await?;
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
                lines.push((n["nodeId"].as_str().unwrap_or_default(), name));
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
            elements.push(Element {
                r#ref: refs.register(node)?,
                role: role.into(),
                name: name.to_owned(),
                selected: selected.remove(&node).unwrap_or_default(),
            });
        }
        let title = nodes.first().and_then(|n| n["name"]["value"].as_str()).unwrap_or_default().to_owned();
        // Chromium lists the tree level by level. Read text as the page does, or a
        // number in its own tag ends up away from its label.
        let order = reading_order(nodes);
        lines.sort_by_key(|(id, _)| order.get(id).copied().unwrap_or(usize::MAX));
        let text = lines.into_iter().map(|(_, name)| name).collect::<Vec<_>>().join("\n");
        Ok(PageView { url, title, elements, text })
    }

    // Passive observation must never extend a session's idle lifetime.
    pub async fn preview(&self) -> Result<Screenshot> {
        let _busy = self.busy.lock().await;
        anyhow::ensure!(!*self.closed.borrow() && self.viewer.lock().await.is_none(), "unavailable");
        self.passive_capture(42).await
    }
    pub async fn screenshot(&self) -> Result<Screenshot> {
        let _busy = self.agent_lock().await?;
        self.capture(70).await
    }
    async fn capture(&self, quality: u32) -> Result<Screenshot> {
        let cdp = &self.shared.cdp;
        // CSS masking misses custom widgets and shadow roots. Don't capture
        // a document that has received private input, even after a SPA update.
        let loader = self.frame_value("loaderId").await?;
        anyhow::ensure!(
            !self.private_documents.lock().unwrap().contains(&loader),
            "screenshot unavailable on a document with private input"
        );
        let r = cdp.call("Page.captureScreenshot", json!({"format": "jpeg", "quality": quality})).await;
        let jpeg = r?.get("data").and_then(Value::as_str).context("no screenshot")?.to_string();
        anyhow::ensure!(loader == self.frame_value("loaderId").await?, "page changed");
        Ok(Screenshot { jpeg_base64: jpeg })
    }

    async fn frame_value(&self, key: &str) -> Result<String> {
        let tree = self.shared.cdp.call("Page.getFrameTree", json!({})).await?;
        Ok(tree["frameTree"]["frame"][key].as_str().context("missing document")?.to_owned())
    }

    pub async fn origin(&self) -> Result<String> {
        origin_of(&self.current_url().await?).context("open a website first")
    }

    async fn mark_private(&self) -> Result<()> {
        let loader = self.frame_value("loaderId").await?;
        self.protect_loader(loader);
        Ok(())
    }
    fn protect_loader(&self, loader: String) {
        self.private_documents.lock().unwrap().insert(loader);
        self.hide_observed_page();
    }

    async fn focus(&self, node: u64, kind: &str, url: Option<&str>) -> Result<()> {
        anyhow::ensure!(kind == "plain" || self.scope_frame(node).is_none(), "main document required");
        let script = format!(
            r#"
            const kind={}, url={};
            const valid=()=>this.isConnected && this.ownerDocument===document && (kind==='plain' || window===top) &&
              (!url || top.location.href===url) && !this.disabled && !this.readOnly && this.checkVisibility();
            const password=this.matches('input[type=password]');
            const code=this.matches('[autocomplete~=one-time-code]') || /otp|one.time.code|verification.code|인증.?번호|認証コード/i.test([this.name,this.id,this.placeholder,this.getAttribute('aria-label')].join(' '));
            if(!valid() || !(this.isContentEditable || this.matches('textarea') ||
               (this.matches('input') && ['text','tel','email','number','password','search','url'].includes(this.type)))) return false;
            if(kind==='plain' && (code || this.hasAttribute('data-unum-filled'))) return false;
            if(kind==='password' ? !password || code : password || (kind==='username' && code)) return false;
            if(kind==='check') return true;
            if(kind==='plain' && !Array.isArray(layers.point(this))) return false;
            this.focus();
            if(this.isContentEditable) getSelection().selectAllChildren(this);
            else this.select();
            if(kind!=='plain') this.setAttribute('data-unum-filled','');
            return valid() && !!layers.scope(this,true) && (kind!=='password'||this.type==='password');
        "#,
            json!(kind),
            json!(url)
        );
        let script = format!("{}\n{script}", include_str!("session/blockers.js"));
        if self.inspect_node(node, &script).await? != true {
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
        anyhow::ensure!(self.scope_frame(node).is_none(), "main document required");
        let url = self.frame_value("url").await?;
        let origin = origin_of(&url).context("open a website first")?;
        let _scope = self.scope([url.as_str()], None, false)?;
        let v = self.shared.profile.services.fill_values(secret, &origin).await?;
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
        let _scope = self.scope([p.url.as_str()], None, false)?;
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

/// Depth-first position of each accessibility node.
fn reading_order(nodes: &[Value]) -> HashMap<&str, usize> {
    let children: HashMap<&str, &Value> =
        nodes.iter().filter_map(|n| Some((n["nodeId"].as_str()?, &n["childIds"]))).collect();
    let mut order = HashMap::new();
    let mut stack: Vec<&str> = nodes.first().and_then(|n| n["nodeId"].as_str()).into_iter().collect();
    while let Some(id) = stack.pop() {
        if order.contains_key(id) {
            continue;
        }
        order.insert(id, order.len());
        let below = children.get(id).and_then(|c| c.as_array());
        stack.extend(below.into_iter().flatten().rev().filter_map(Value::as_str));
    }
    order
}

struct Verification {
    key: crypto_box::SecretKey,
    url: String,
    nodes: Vec<u64>,
    issued: Instant,
}

impl Drop for Shared {
    fn drop(&mut self) {
        if let Some(page) = self.page.get_mut().unwrap().take()
            && let Ok(runtime) = tokio::runtime::Handle::try_current()
        {
            runtime.spawn(async move {
                let _ = page.close().await;
            });
        }
    }
}
impl Shared {
    async fn close(&self) {
        let page = self.page.lock().unwrap().take();
        if let Some(page) = page
            && let Err(e) = page.close().await
        {
            warn!(id=%self.id,"tab close failed: {e:#}");
        }
        self.profile.remove(self.id).await;
    }
    async fn on_request(&self, p: Value) {
        let id = p["requestId"].as_str().unwrap_or_default().to_string();
        let url = p.pointer("/request/url").and_then(Value::as_str).unwrap_or_default();
        let document = p["resourceType"] == "Document";
        let grant = |consume: bool| {
            if self.manual.load(std::sync::atomic::Ordering::Acquire) {
                // Only the owner's web navigation bypasses agent grants, including redirects.
                stream::owner_address(url).ok().map(|_| Uuid::nil())
            } else {
                let mut docs = self.allowed.lock().unwrap();
                if !consume {
                    return Some(docs.id);
                }
                let grant = docs.request(&p, url);
                if p["frameId"] == self.main_frame {
                    // Owner-only hint. Never retain a URL, query, fragment or request body.
                    *self.blocked_origin.lock().unwrap() =
                        if grant.is_none() { operations::web_origin(url).ok() } else { None };
                }
                grant
            }
        };
        let before = document.then(|| grant(true));
        if before == Some(None) {
            let _ = self
                .cdp
                .call("Fetch.failRequest", json!({"requestId":id,"errorReason":"BlockedByClient"}))
                .await;
            return;
        }
        if self.profile.load(url, document).await.is_err() || before != document.then(|| grant(false)) {
            let _ = self.cdp.call("Fetch.failRequest", json!({"requestId":id,"errorReason":"Failed"})).await;
            return;
        }
        if let Err(e) = self.cdp.call("Fetch.continueRequest", json!({"requestId": id})).await {
            debug!("continue request: {e:#}");
        }
    }
    async fn save(&self) -> Result<()> {
        self.profile.save().await
    }
}

impl Profile {
    async fn storage_frame(&self, origin: &str) -> Result<()> {
        let root = &self.control;
        let tree = root.call("Page.getFrameTree", json!({})).await?;
        if tree["frameTree"]["frame"]["url"].as_str().and_then(origin_of).as_deref() == Some(origin) {
            return Ok(());
        }
        let mut events = root.events();
        let result =
            root.call("Page.navigate", json!({"url":format!("{origin}/.unum-{}",Uuid::new_v4())})).await?;
        anyhow::ensure!(result["errorText"].is_null(), "storage navigation failed");
        tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                let ev = events.recv().await?;
                if ev["method"] == "Page.frameNavigated"
                    && ev["params"]["frame"]["loaderId"] == result["loaderId"]
                {
                    anyhow::ensure!(
                        ev["params"]["frame"]["url"].as_str().and_then(origin_of).as_deref() == Some(origin),
                        "storage origin changed"
                    );
                    return Ok::<_, anyhow::Error>(());
                }
            }
        })
        .await??;
        Ok(())
    }

    /// The same lock covers first restore, live reads and Vault writes. Never
    /// queue a per-tab init script: a later tab must not resurrect cleared keys.
    async fn load(&self, url: &str, document: bool) -> Result<()> {
        let Some(site) = host_of(url).and_then(|h| site_of(&h)) else { return Ok(()) };
        let mut p = self.state.lock().await;
        if let std::collections::hash_map::Entry::Vacant(entry) = p.saved.entry(site) {
            let site = entry.key();
            let state = self.services.own_state(site).await?;
            if !state.cookies.is_empty() {
                let cookies: Vec<_> = state.cookies.iter().map(cookie_param).collect();
                self.control.call("Network.setCookies", json!({"cookies":cookies})).await?;
            }
            entry.insert(serde_json::to_string(&state)?);
            p.storage.extend(state.local_storage);
        }
        if document
            && let Some(origin) = origin_of(url)
            && !p.visited.contains(&origin)
        {
            if let Some(items) = p.storage.get(&origin).filter(|i| !i.is_empty()) {
                self.storage_frame(&origin).await?;
                for (key, value) in items {
                    let params = json!({
                        "storageId":{"securityOrigin":origin,"isLocalStorage":true},
                        "key":key,"value":value
                    });
                    self.control.call("DOMStorage.setDOMStorageItem", params).await?;
                }
            }
            p.visited.insert(origin);
        }
        Ok(())
    }

    async fn save(&self) -> Result<()> {
        let mut p = self.state.lock().await;
        if p.saved.is_empty() {
            return Ok(());
        }
        for origin in p.visited.clone() {
            self.storage_frame(&origin).await?;
            let response = self
                .control
                .call(
                    "DOMStorage.getDOMStorageItems",
                    json!({"storageId":{"securityOrigin":origin,"isLocalStorage":true}}),
                )
                .await?;
            let items = response["entries"]
                .as_array()
                .context("invalid local storage response")?
                .iter()
                .filter_map(|e| Some((e[0].as_str()?.to_owned(), e[1].as_str()?.to_owned())))
                .collect();
            p.storage.insert(origin, items);
        }
        let cookies = self.context.cookies().await?;
        let mut by_site: HashMap<String, BrowserState> = HashMap::new();
        for c in cookies["cookies"].as_array().context("invalid browser cookie response")? {
            if let Some(site) = cookie_site(c) {
                by_site.entry(site).or_default().cookies.push(c.clone());
            }
        }
        for (origin, items) in p.storage.iter().filter(|(_, items)| !items.is_empty()) {
            if let Some(site) = host_of(origin).and_then(|h| site_of(&h)) {
                by_site.entry(site).or_default().local_storage.insert(origin.clone(), items.clone());
            }
        }
        for (site, saved) in &mut p.saved {
            let state = by_site.remove(site).unwrap_or_default();
            let j = serde_json::to_string(&state)?;
            if *saved != j {
                if self.services.yields
                    && serde_json::to_string(&self.services.own_state(site).await?)? != *saved
                {
                    debug!("kept browser state saved by another session");
                    continue;
                }
                self.services.save_state(site, &state).await?;
                *saved = j;
            }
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
