//! Browser tools. Named profile and tab per conversation, opened on first use and
//! closed by browser-hub when idle (its sign-in state is kept in the vault, so
//! a new browser picks up where the old one left off).
//!
//! The agent sees pages as text with numbered elements. Sign-ins are filled
//! from the vault by browser-hub; the agent picks or asks for a credential
//! and never sees its values.

use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Weak},
    time::Duration,
};

use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::sync::Mutex;
use unum_proto::{
    browser::{Action, LoginField, PageView},
    client::{CredentialField, RequestKind},
    runtime::{ResourcePolicy, RuntimeFault},
    vault::{SecretInfo, SecretKind},
};
use uuid::Uuid;

use crate::{
    Vault,
    agent::Turn,
    chat::{Answer, Conversation},
    llm::{FunctionSpec, ToolSpec},
};

use browser_hub::{HANDOFF_IDLE, Services, Session, WAIT_DEFAULT, WaitFor};
mod backend;
mod blockers;
pub(crate) mod bounded;
mod closing;
mod dialog;
pub(crate) use dialog::Interrupted;
mod workspace;
use backend::Backend;
pub(crate) use backend::Mode;
use workspace::{Slot, confirm};

/// Only a user cancellation or a stopped turn should abort subsequent tools.
#[derive(Debug)]
pub struct HandoffCancelled;

impl std::fmt::Display for HandoffCancelled {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("browser handoff cancelled; stop and do not retry")
    }
}

impl std::error::Error for HandoffCancelled {}

fn handoff_result(answer: Result<Option<Answer>, tokio::time::error::Elapsed>, stopped: bool) -> Result<()> {
    match answer {
        Ok(Some(Answer::Done)) => Ok(()),
        Ok(Some(Answer::Dismissed | Answer::Denied)) => Err(HandoffCancelled.into()),
        Ok(None) if stopped => Err(HandoffCancelled.into()),
        Err(_) => bail!("browser handoff expired"),
        _ => bail!("browser handoff ended without returning control"),
    }
}

// Dropping the ask future also dismisses its card on connected clients.
async fn ask_while_open(session: &Session, ask: impl Future<Output = Option<Answer>>) -> Option<Answer> {
    tokio::select! {
        biased;
        _ = session.wait_closed() => None,
        answer = ask => answer,
    }
}

#[derive(Default)]
struct Sessions {
    suspended: HashSet<Uuid>,
    direct: Vec<(Uuid, Weak<Session>)>,
    active: HashMap<Slot, Arc<Session>>,
    // Keep detached writers visible to reset until the last close finishes.
    live: Vec<(Uuid, Option<Uuid>, Weak<Session>)>,
    // At most one open under the reset barrier. A fast suspend + resume
    // must invalidate an in-flight open without retaining owner generations.
    opening: Option<Uuid>,
}

#[derive(Clone)]
pub struct Browsers {
    /// None until `select`; there is no fallback profile.
    profile: Option<Uuid>,
    /// Shown to the user in place of the ID.
    profile_name: String,
    tab: String,
    owner: Uuid,
    backend: Option<Arc<Backend>>,
    vault: ::vault::BrowserVault,
    sessions: Arc<std::sync::Mutex<Sessions>>,
    barrier: Arc<Mutex<()>>,
    closings: closing::Closings,
    /// A background run must not replace sign-ins saved while it was running.
    background: bool,
}
impl Browsers {
    fn new(backend: Option<Backend>, vault: ::vault::BrowserVault, idle: Duration) -> Self {
        let this = Self {
            owner: crate::PRIMARY,
            profile: None,
            profile_name: String::new(),
            tab: "main".into(),
            backend: backend.map(Arc::new),
            vault,
            sessions: Default::default(),
            barrier: Default::default(),
            closings: Default::default(),
            background: false,
        };
        if this.configured() {
            let sessions = this.sessions.clone();
            let barrier = this.barrier.clone();
            let closings = this.closings.clone();
            tokio::spawn(async move {
                loop {
                    tokio::time::sleep(Duration::from_secs(30)).await;
                    let _guard = barrier.lock().await;
                    let stale: Vec<_> = sessions
                        .lock()
                        .unwrap()
                        .active
                        .extract_if(|_, s| s.idle_for() > idle || s.disconnected())
                        .map(|(slot, s)| (closings.begin(slot.0, slot.2), s))
                        .collect();
                    for (closing, s) in stale {
                        closing.finish(&s).await;
                    }
                    sessions.lock().unwrap().live.retain(|(_, _, s)| s.strong_count() > 0);
                }
            });
        }
        this
    }
    pub(crate) fn scoped(&self, owner: Uuid) -> Self {
        // A selected profile belongs to its owner.
        let (vault, profile) = (self.vault.scoped(owner), None);
        Self { owner, vault, profile, profile_name: String::new(), ..self.clone() }
    }
    fn services(&self) -> Option<Services> {
        // Offline renderers use no profile and cannot reach site data.
        let vault = self.profile.map_or_else(|| self.vault.clone(), |id| self.vault.profile(id));
        let services = match self.backend.as_deref()? {
            Backend::Cdp(url) => Services::new(url.clone(), vault),
        };
        Some(services.yielding(self.background))
    }
    fn detach(&self, sessions: &mut Sessions) -> Vec<Arc<Session>> {
        if sessions.opening == Some(self.owner) {
            sessions.opening = None;
        }
        let live = sessions
            .live
            .iter()
            .filter(|(owner, _, _)| *owner == self.owner)
            .filter_map(|(_, _, s)| s.upgrade())
            .collect();
        sessions.active.retain(|key, _| key.0 != self.owner);
        live
    }
    pub(crate) fn suspend(&self) {
        let mut sessions = self.sessions.lock().unwrap();
        sessions.suspended.insert(self.owner);
        for session in self.detach(&mut sessions) {
            tokio::spawn(async move { session.discard().await });
        }
    }
    pub(crate) fn resume(&self) {
        self.sessions.lock().unwrap().suspended.remove(&self.owner);
    }
    pub(crate) fn capture_service(&self) -> Result<Services> {
        anyhow::ensure!(!self.sessions.lock().unwrap().suspended.contains(&self.owner), "Account disabled");
        self.services().context("Capsule capture needs an isolated renderer")
    }
    pub fn configured(&self) -> bool {
        self.backend.is_some()
    }
    async fn existing(&self, conv: Uuid) -> Result<Arc<Session>> {
        let sessions = self.sessions.lock().unwrap();
        anyhow::ensure!(!sessions.suspended.contains(&self.owner), "Account disabled");
        sessions.active.get(&self.key(conv)).filter(|s| !s.disconnected()).cloned().context("browser closed")
    }
    async fn session(&self, conv: Uuid, tab_limit: u64) -> Result<(Arc<Session>, bool)> {
        let _barrier = self.barrier.lock().await;
        let map = self.vault.profiles().await?;
        let known = self.profile.is_some_and(|id| map.contains_key(&id));
        let key = self.key(conv);
        let services = self.services().context("browser not configured")?;
        let sibling = {
            let mut sessions = self.sessions.lock().unwrap();
            anyhow::ensure!(!sessions.suspended.contains(&self.owner), "Account disabled");
            if let Some(s) = sessions.active.get(&key)
                && !s.disconnected()
            {
                return Ok((s.clone(), false));
            }
            let open = sessions
                .active
                .iter()
                .filter(|(k, s)| k.0 == self.owner && k.1 == conv && !s.disconnected())
                .count() as u64;
            if open >= tab_limit {
                return Err(RuntimeFault {
                    code: "BROWSER_TAB_LIMIT".into(),
                    actual: Some(open + 1),
                    limit: Some(tab_limit),
                    unit: Some("count".into()),
                }
                .into());
            }
            anyhow::ensure!(known, "unknown profile");
            sessions.opening = Some(self.owner);
            sessions
                .active
                .iter()
                .find(|(slot, tab)| {
                    slot.0 == self.owner && slot.1 == conv && slot.2 == self.profile && !tab.disconnected()
                })
                .map(|(_, tab)| tab.clone())
        };
        let opened = tokio::time::timeout(Duration::from_secs(120), async {
            match sibling {
                Some(tab) => Box::pin(tab.sibling()).await,
                None => Box::pin(Session::open(Arc::new(services))).await,
            }
        })
        .await;
        let mut sessions = self.sessions.lock().unwrap();
        let valid = sessions.opening.take() == Some(self.owner);
        let session = Arc::new(opened??);
        if !valid {
            tokio::spawn(async move { session.discard().await });
            bail!("Account disabled");
        }
        sessions.live.retain(|(_, _, s)| s.strong_count() > 0);
        sessions.live.push((self.owner, self.profile, Arc::downgrade(&session)));
        let old = sessions.active.insert(key, session.clone());
        let replaced = old.is_some();
        if let Some(old) = old {
            tokio::spawn(async move {
                old.discard().await;
            });
        }
        Ok((session, replaced))
    }
    pub(crate) async fn outline(&self, turn: &Turn<'_>) -> Result<String> {
        self.watch_dialog(turn, "browser_snapshot", self.project_page(turn, true, false)).await
    }
    pub(crate) async fn document(&self, turn: &Turn<'_>, scopes: bool) -> Result<String> {
        self.watch_dialog(turn, "browser_snapshot", self.project_page(turn, false, scopes)).await
    }
    async fn project_page(&self, turn: &Turn<'_>, outline: bool, scopes: bool) -> Result<String> {
        let session = self.existing(turn.conv.id).await?;
        let page = session.target(None).await?;
        self.access(turn, page.url()).await?;
        let rows = if scopes {
            let policy = turn.current_policy().await?;
            let tree =
                session.scoped_documents(page.url(), |url| self.scope_access(turn, &policy, url)).await?;
            anyhow::ensure!(
                turn.current_policy().await? == policy,
                "Permissions changed; read the page again"
            );
            tree
        } else {
            session.document().await?
        };
        session.validate_page(&page).await?;
        if outline {
            blockers::snapshot(&session, &page, render_outline(&rows)?).await
        } else {
            Ok(rows.to_string())
        }
    }
    async fn help(&self, turn: &Turn<'_>) -> Result<String> {
        let conv = turn.conv;
        let session = self.existing(conv.id).await.context("open a website first")?;
        let revision = session.dialog_revision();
        let had_dialog = session.dialog().is_some();
        let h = session.handoff().await?;
        let result = self.run_handoff(turn, &session, h, revision, had_dialog).await;
        if result.is_err() {
            // The idle reaper may already have removed or replaced this session.
            let key = self.key(conv.id);
            let removed = {
                let mut sessions = self.sessions.lock().unwrap();
                if sessions.active.get(&key).is_some_and(|s| Arc::ptr_eq(s, &session)) {
                    sessions.active.remove(&key)
                } else {
                    None
                }
            };
            if removed.is_some() {
                // Finish disposal even if the turn is stopped during close.
                let closing = self.closing(self.profile);
                let _ = tokio::spawn(async move { closing.finish(&session).await }).await;
            }
        }
        result
    }

    async fn run_handoff(
        &self,
        turn: &Turn<'_>,
        session: &Arc<Session>,
        h: unum_proto::browser::Handoff,
        revision: u64,
        had_dialog: bool,
    ) -> Result<String> {
        let conv = turn.conv;
        let request =
            RequestKind::BrowserHelp { conversation: conv.id, origin: h.origin, public_key: h.public_key };
        // Expires after inactivity, not while the user is still working.
        let ask = ask_while_open(session, conv.ask(request));
        tokio::pin!(ask);
        let answer = loop {
            let left = HANDOFF_IDLE.saturating_sub(session.idle_for());
            match tokio::time::timeout(left, &mut ask).await {
                Err(_) if session.idle_for() < HANDOFF_IDLE => continue,
                answer => break answer,
            }
        };
        // Dropping ask on timeout cancels just this request, not other pending requests.
        handoff_result(answer, *conv.stop_signal().borrow())?;
        // Never reinterpret losing the original session as success.
        let current = self.existing(conv.id).await?;
        anyhow::ensure!(Arc::ptr_eq(session, &current), "browser closed");
        if had_dialog || revision != session.dialog_revision() || session.dialog().is_some() {
            // watch_dialog reports the resolution (or a replacement dialog).
            // Do not read the page just because a private prompt was answered.
            self.access(turn, &session.agent_url().await?).await?;
            return Ok("Control returned. Verify the outcome; do not retry the action.".into());
        }
        let page = session.target(None).await?;
        self.access(turn, page.url()).await?;
        let v = session.perform(Action::Snapshot, None, page).await?;
        Ok(format!("Control returned. Verify the outcome before continuing.\n{}", render(&v, false)))
    }

    pub async fn reset(&self) -> Result<(), ::vault::ApiError> {
        // Block new opens until every old writer has stopped and Vault is reset.
        let _barrier = self.barrier.lock().await;
        let live = self.detach(&mut self.sessions.lock().unwrap());
        futures::future::join_all(live.iter().map(|s| s.discard())).await;
        self.sessions.lock().unwrap().live.retain(|(owner, _, _)| *owner != self.owner);
        self.vault.reset().await
    }

    pub async fn close(&self, conv: Uuid) {
        let _guard = self.barrier.lock().await;
        let closed: Vec<_> = self
            .sessions
            .lock()
            .unwrap()
            .active
            .extract_if(|k, _| k.0 == self.owner && k.1 == conv)
            .map(|(k, s)| (self.closing(k.2), s))
            .collect();
        for (closing, s) in closed {
            closing.finish(&s).await;
        }
    }
    async fn close_tab(&self, conv: Uuid) -> Result<()> {
        let guard = self.barrier.clone().lock_owned().await;
        let current = self.existing(conv).await?;
        let sessions = self.sessions.clone();
        let closing = self.closing(self.profile);
        // Once revoked, finish the final save and removal even on turn cancellation.
        tokio::spawn(async move {
            let _guard = guard;
            let saved = current.close_by_agent().await;
            closing.done(!matches!(saved, Ok(false)));
            saved?;
            sessions.lock().unwrap().active.retain(|_, s| s.id != current.id);
            Ok(())
        })
        .await?
    }
}

fn spec(name: &'static str, description: &'static str, parameters: Value) -> ToolSpec {
    ToolSpec {
        kind: "function",
        function: FunctionSpec { name: name.into(), description: description.into(), parameters },
    }
}

pub fn specs() -> Vec<ToolSpec> {
    specs_for_wait(ResourcePolicy::default().browser_wait_seconds)
}

fn wait_bounds_ms(seconds: u64) -> (u64, u64) {
    let limit = seconds.saturating_mul(1000);
    (limit, limit.min(WAIT_DEFAULT.as_millis() as u64))
}

pub(crate) fn specs_for_wait(seconds: u64) -> Vec<ToolSpec> {
    let (limit, default) = wait_bounds_ms(seconds);
    let r = json!({"type": "integer", "description": "Element number from the page view or browser.document() element.ref"});
    let mut tools = vec![
        spec(
            "browser_popup",
            "Open the next queued window.open or target=_blank link in a new named tab, subject to the user's permissions. Pass tab for the source and destination for the new tab.",
            json!({"type":"object","properties":{"destination":{"type":"string"}},"required":["destination"]}),
        ),
        spec(
            "browser_upload",
            "Attach a published Files id to a file input, subject to the user's permissions (32 MiB maximum).",
            json!({"type":"object","properties":{"ref":r,"id":{"type":"string"}},"required":["ref","id"]}),
        ),
        spec(
            "browser_download",
            "Publish a same-origin HTTP(S) link to Files using the current tab’s sign-in, subject to the user's permissions (32 MiB maximum; redirects blocked).",
            json!({"type":"object","properties":{"ref":r},"required":["ref"]}),
        ),
        spec(
            "browser_tabs",
            "List open tabs, and profiles with the user's notes on when to use them. Address a tab by passing profile and tab on each call. Open a new tab with browser_open and a new tab name.",
            json!({"type":"object","properties":{}}),
        ),
        spec(
            "browser_open",
            "Open an HTTP(S) page (named tabs per profile; sign-ins remembered). Returns text with numbered controls. Use only trusted sites: page loads and scripts can have side effects. Cross-origin document redirects may be blocked.",
            json!({"type": "object", "properties": {"url": {"type": "string"}}, "required": ["url"]}),
        ),
        spec(
            "browser_dialog",
            "Check a pending JavaScript dialog (status by default; id, kind and untrusted origin only). Accept or dismiss one matching id under the effective policy (one-time confirmation when set to Ask). No text; use browser_request_help for prompt input. Never retry interrupted actions or assume success.",
            json!({"type":"object","additionalProperties":false,"properties":{
                "id":{"type":"string","format":"uuid"},
                "action":{"type":"string","enum":["status","accept","dismiss"]}
            },"anyOf":[{"properties":{"action":{"const":"status"}}},{"required":["id"]}]}),
        ),
        spec(
            "browser_blockers",
            "Inspect untrusted blockers (modals, overlays, banners, loading indicators) and state (blocked or ready) with available button refs. JavaScript dialogs have metadata only; answer only via browser_dialog.",
            json!({"type":"object","properties":{},"additionalProperties":false}),
        ),
        spec(
            "browser_resolve",
            "Click one listed DOM button by current blocker id and action ref, subject to click permissions. Never guess, solve challenges, answer JavaScript dialogs or replay interrupted actions.",
            json!({"type":"object","additionalProperties":false,"properties":{
                "id":{"type":"string","format":"uuid"},"ref":{"type":"integer","minimum":0,"maximum":u32::MAX}
            },"required":["id","ref"]}),
        ),
        spec(
            "browser_click",
            "Click a live element by ref from the page or detached DOM.",
            json!({"type": "object", "properties": {"ref": r}, "required": ["ref"]}),
        ),
        spec(
            "browser_type",
            "Type text into a field (replacing its content), optionally pressing Enter. Never type secrets.",
            json!({"type": "object", "properties": {
                "ref": r, "text": {"type": "string"}, "submit": {"type": "boolean"}
            }, "required": ["ref", "text"]}),
        ),
        spec(
            "browser_press",
            "Press a key: Enter, Tab, Escape, Backspace, Space, ArrowUp/Down/Left/Right, PageUp, PageDown.",
            json!({"type": "object", "properties": {"key": {"type": "string"}}, "required": ["key"]}),
        ),
        spec(
            "browser_select",
            "Choose an option of a native <select> by its visible label or option value, replacing the current selection. ref is the select element, not an option. Page change handlers run and may load a new page.",
            json!({"type": "object", "properties": {
                "ref": r, "value": {"type": "string", "description": "Exact label (whitespace is normalized) or value attribute of one enabled option"}
            }, "required": ["ref", "value"]}),
        ),
        spec(
            "browser_wait",
            "Wait for text present, gone absent or clear:true (no blockers). All supplied conditions must hold together. No interaction. Case-sensitive; whitespace is normalized; field values and select options are not page text. The result starts with \"Matched: true\" or, after the timeout, \"Matched: false\".",
            json!({"type": "object", "properties": {
                "text": {"type": "string", "minLength": 1, "description": "Text that must be on the page"},
                "gone": {"type": "string", "minLength": 1, "description": "Text that must no longer be on the page"},
                "clear": {"type":"boolean","const":true},
                "timeout_ms": {"type": "integer", "minimum": 0, "maximum": limit, "default": default}
            }, "anyOf": [{"required": ["text"]}, {"required": ["gone"]}, {"required": ["clear"]}]}),
        ),
        spec(
            "browser_scroll",
            "Scroll the page down or up.",
            json!({"type": "object", "properties": {"down": {"type": "boolean"}}, "required": ["down"]}),
        ),
        spec("browser_back", "Go back to the previous page.", json!({"type": "object", "properties": {}})),
        spec(
            "browser_snapshot",
            "Read browser page structure, controls, visible text and any untrusted DOM blockers (id, action refs for browser_resolve). A dialog interruption returns metadata instead; do not repeat the action. Default: numbered controls and text. Use format dom for missing controls or ambiguous labels; inspect parent relationships and use the same ref for real actions.",
            json!({"type": "object", "properties": {"format":{"type":"string","enum":["text","dom"]}}}),
        ),
        spec(
            "browser_screenshot",
            "Show a screenshot to the user. model:true also shares a non-private page image with the model, subject to the user's permissions.",
            json!({"type": "object", "properties": {"model":{"type":"boolean"}}}),
        ),
        spec(
            "browser_fill_secret",
            "Fill one selected field from a saved sign-in without submitting. Omit secret to select or save a login for this origin. Reuse the returned ID on the next field. Passwords require a password input.",
            json!({"type":"object","properties":{"ref":r,"field":{"type":"string","enum":["username","password"]},"secret":{"type":"string"},"name":{"type":"string","description":"Short service name"}},"required":["ref","field"]}),
        ),
        spec(
            "browser_enter_code",
            "Request a one-time code privately, then fill without submitting. List the field number or each separate digit box in order. Never pass the code itself.",
            json!({"type":"object","properties":{"refs":{"type":"array","items":r,"minItems":1,"maxItems":12,"uniqueItems":true}},"required":["refs"]}),
        ),
        spec(
            "browser_request_help",
            "Pause and let the user operate the current website themselves, for steps you cannot do (a passkey or security key on their device, a CAPTCHA) or when they want direct control. Say in the chat what they should do there before calling it.",
            json!({"type": "object", "properties": {}}),
        ),
        spec(
            "browser_close",
            "Close your browser. Sign-ins stay saved for next time.",
            json!({"type": "object", "properties": {}}),
        ),
    ];
    for t in tools.iter_mut().filter(|t| t.function.name != "browser_tabs") {
        let schema = &mut t.function.parameters;
        schema["properties"]["profile"] = json!({"type":"string","description":"Browser profile ID, not its name; browser_tabs lists them"});
        schema["properties"]["tab"] =
            json!({"type":"string","description":"Tab name (letters, digits, - or _); defaults to main"});
        match schema["required"].as_array_mut() {
            Some(required) => required.push("profile".into()),
            None => schema["required"] = json!(["profile"]),
        }
    }
    tools
}

pub fn is_browser_tool(name: &str) -> bool {
    name.starts_with("browser_")
}

// Parent ref rather than indentation keeps the output linear even on deep pages.
fn render_outline(rows: &Value) -> Result<String> {
    use std::fmt::Write;
    let rows = rows.as_array().context("invalid document")?;
    let mut out =
        String::from("DOM: [ref] tag, parent ref, attributes. Quoted text belongs to its parent.\n");
    for row in rows {
        let parent = row[0].as_u64().and_then(|i| rows.get(i as usize)).and_then(|r| r[3].as_u64());
        if row[1] == "#text" {
            writeln!(out, "parent={} text={}", parent.context("missing text parent")?, row[2])?;
            continue;
        }
        if let Some(id) = row[3].as_u64() {
            write!(out, "[{id}] ")?;
        }
        out.push_str(row[1].as_str().context("invalid tag")?);
        if let Some(id) = parent {
            write!(out, " parent={id}")?;
        }
        if let Some(attrs) = row.get(4) {
            write!(out, " {attrs}")?;
        }
        out.push('\n');
    }
    Ok(out)
}

/// Text for the model.
fn render(v: &PageView, reopened: bool) -> String {
    let mut out = String::new();
    if reopened {
        out.push_str("(The previous browser had closed; this is a new one. Saved sign-ins are kept.)\n");
    }
    out.push_str(&format!("URL: {}\nTitle: {}\n", v.url, v.title));
    out.push_str("\nElements (numbers in brackets are ref):\n");
    for e in &v.elements {
        out.push_str(&format!("[{}] {} \"{}\"", e.r#ref, e.role, e.name));
        for (i, label) in e.selected.iter().enumerate() {
            out.push_str(if i == 0 { " selected: " } else { ", " });
            out.push_str(&json!(label).to_string());
        }
        out.push('\n');
    }
    out.push_str("\nText:\n");
    out.push_str(&v.text);
    out
}

/// Permissions for browser effects that are not tools of their own.
pub(crate) const SHARE: &str = "browser_share";
pub(crate) const SITE: &str = "browser_site";
pub(crate) const ACTION_URL: &str = "browser_action_url";
pub(crate) const LINK: &str = "browser_link";
pub(crate) const PERMISSIONS: [(&str, &str); 4] = [
    (SHARE, "Share a page screenshot with the model."),
    (SITE, "Access a web origin for one task in one browser profile."),
    (ACTION_URL, "Open an explicit URL once with browser_open."),
    (LINK, "Use a Vault login in a browser profile for the first time."),
];

/// Tools that always reach `confirm` under their own name. Its card names the
/// page and control, so the generic one would only ask the same thing twice.
pub(crate) fn confirms(name: &str) -> bool {
    matches!(
        name,
        "browser_click"
            | "browser_resolve"
            | "browser_dialog"
            | "browser_select"
            | "browser_type"
            | "browser_press"
            | "browser_back"
            | "browser_popup"
            | "browser_upload"
            | "browser_download"
    )
}

pub(crate) async fn call(turn: &Turn<'_>, name: &str, args: &Value) -> Result<String> {
    let (browsers, conv) = (turn.browsers, turn.conv);
    if !browsers.configured() {
        bail!("no browser service is configured on this server");
    }
    if name == "browser_tabs" {
        let map = browsers.vault.profiles().await?;
        let bound = if turn.capsule.is_some() {
            Some(args["profile"].as_str().context("bound profile required")?.parse::<Uuid>()?)
        } else {
            None
        };
        let profiles: Vec<_> = workspace::by_name(&map)
            .into_iter()
            .filter(|(id, _)| bound.is_none_or(|target| target == **id))
            .map(|(id, p)| json!({"id":id,"name":p.name,"description":p.description}))
            .collect();
        let mut tabs = browsers.tabs(conv.id).await;
        tabs.retain(|tab| bound.is_none_or(|target| target == tab.profile));
        for tab in &mut tabs {
            tab.blocked_origin = None;
        }
        return Ok(json!({"profiles":profiles,"tabs":tabs}).to_string());
    }
    let mut browsers = browsers.select(args).await?;
    if turn.refresh.is_some() {
        browsers = browsers.in_background();
    }
    let browsers = &browsers;
    if browsers.background && name == "browser_open" && browsers.existing(conv.id).await.is_err() {
        browsers.sign_ins_saved().await?;
    }
    if name == "browser_dialog" {
        return browsers.dialog(turn, args).await;
    }
    if name == "browser_blockers" {
        return browsers.blocker_status(turn, args).await;
    }
    browsers.watch_dialog(turn, name, perform(browsers, turn, name, args)).await
}

async fn perform(browsers: &Browsers, turn: &Turn<'_>, name: &str, args: &Value) -> Result<String> {
    let conv = turn.conv;
    // Handoff itself gives the owner control, never the agent. run_handoff
    // checks the returning page before reading it, including after an error.
    if !matches!(name, "browser_open" | "browser_close" | "browser_request_help") {
        let active = browsers.existing(conv.id).await?;
        browsers.access(turn, &active.agent_url().await?).await?;
    }
    if name == "browser_popup" {
        let dest = browsers.select(&json!({"profile":browsers.profile,"tab":args["destination"]})).await?;
        anyhow::ensure!(dest.existing(conv.id).await.is_err(), "destination already open");
        let source = browsers.existing(conv.id).await?;
        let page = source.target(None).await?;
        browsers.access(turn, page.url()).await?;
        let url = source.popup().await?;
        dest.access(turn, &url).await?;
        let origin = reqwest::Url::parse(&url)?.origin().ascii_serialization();
        confirm(
            turn,
            name,
            name,
            format!("Open popup at {origin}?"),
            json!({"profile":dest.profile_name,"origin":origin,"tab":dest.tab,"source":page.origin()?,"source_tab":browsers.tab,"scope":"once"}),
        )
        .await?;
        source.validate_page(&page).await?;
        anyhow::ensure!(dest.existing(conv.id).await.is_err(), "destination already open");
        let (session, _) = dest.session(conv.id, turn.runtime.control.policy().browser_tabs).await?;
        if let Some(approval) = turn.refresh {
            approval.watch(&session);
        }
        let blank = session.target(None).await?;
        anyhow::ensure!(blank.url() == "about:blank", "destination already open");
        source.validate_page(&page).await?;
        let result = session.open_approved(url, blank).await;
        dest.check_dialog(turn, &session, 0, None).await?;
        return Ok(render(&result?, false));
    }
    let r = || serde_json::from_value::<u32>(args["ref"].clone()).context("ref is required");
    let action = match name {
        "browser_open" => Action::Navigate {
            url: args.get("url").and_then(Value::as_str).context("url is required")?.to_string(),
        },
        "browser_click" | "browser_resolve" => Action::Click { r#ref: r()? },
        "browser_type" => Action::Type {
            r#ref: r()?,
            text: args.get("text").and_then(Value::as_str).context("text is required")?.to_string(),
            submit: args.get("submit").and_then(Value::as_bool).unwrap_or(false),
        },
        "browser_press" => Action::Press {
            key: args.get("key").and_then(Value::as_str).context("key is required")?.to_string(),
        },
        "browser_select" => Action::Select {
            r#ref: r()?,
            value: args.get("value").and_then(Value::as_str).context("value is required")?.to_string(),
        },
        "browser_wait" => return wait(browsers, turn, args).await,
        "browser_scroll" => {
            Action::Scroll { down: args.get("down").and_then(Value::as_bool).unwrap_or(true) }
        }
        "browser_back" => Action::Back,
        "browser_snapshot" => Action::Snapshot,
        "browser_screenshot" => {
            let session = browsers.existing(conv.id).await?;
            let page = session.target(None).await?;
            browsers.access(turn, page.url()).await?;
            let shot = session.screenshot().await?;
            session.validate_page(&page).await?;
            conv.show_image("image/jpeg", &shot.jpeg_base64).await;
            return Ok("The screenshot is shown to the user.".into());
        }
        "browser_close" => {
            browsers.close_tab(conv.id).await?;
            return Ok("Closed the browser.".into());
        }
        "browser_request_help" => return browsers.help(turn).await,
        // Registration lookup and the interactive challenge are specific to sign-in;
        // don't reserve their async state on every browser dispatch.
        "browser_fill_secret" => return Box::pin(fill_secret(browsers, turn, args)).await,
        "browser_enter_code" => {
            let refs: Vec<u32> = serde_json::from_value(args["refs"].clone())?;
            let session = browsers.existing(conv.id).await?;
            let challenge = session.code_challenge(&refs).await?;
            let request =
                RequestKind::Verification { origin: challenge.origin, public_key: challenge.public_key };
            let answer =
                tokio::time::timeout(Duration::from_secs(180), ask_while_open(&session, conv.ask(request)))
                    .await;
            let code = match answer {
                Ok(Some(Answer::Verification(code))) => code,
                Err(_) => {
                    bail!("code request expired")
                }
                _ => return Ok("Code declined. Stop signing in.".into()),
            };
            return Ok(render(&session.enter_code(&code).await?, false));
        }
        other => bail!("unknown tool {other}"),
    };
    let (view, reopened) = if let Action::Navigate { url } = &action {
        let previous = match browsers.existing(conv.id).await {
            Ok(s) => Some(s.target(None).await?),
            Err(_) => None,
        };
        browsers.authorize_url(turn, url, true).await?;
        let (session, replaced) =
            browsers.session(conv.id, turn.runtime.control.policy().browser_tabs).await?;
        if let Some(approval) = turn.refresh {
            approval.watch(&session);
        }
        let fresh = previous.is_none();
        let source = match previous {
            Some(p) => p,
            None => {
                let blank = session.target(None).await?;
                anyhow::ensure!(blank.url() == "about:blank", "tab changed");
                blank
            }
        };
        let result = session.open_approved(url.clone(), source).await;
        if fresh {
            browsers.check_dialog(turn, &session, 0, None).await?;
        }
        (result?, replaced)
    } else {
        let session = browsers.existing(conv.id).await?;
        let reference = match action {
            Action::Click { r#ref } | Action::Type { r#ref, .. } | Action::Select { r#ref, .. } => {
                Some(r#ref)
            }
            _ => None,
        };
        let target = match &action {
            Action::Click { r#ref } if name == "browser_resolve" => {
                session.blocker_target(blockers::resolve_id(args)?, *r#ref).await
            }
            Action::Press { .. } => session.keyboard_target().await,
            Action::Type { r#ref, .. } => session.edit_target(*r#ref).await,
            Action::Select { r#ref, value } => session.select_target(*r#ref, value).await,
            _ => session.target(reference).await,
        };
        let target = browsers.explain_obscured(turn, &session, name, target).await?;
        let origin = target.origin()?;
        browsers.access(turn, target.url()).await?;
        if matches!(action, Action::Type { .. }) {
            anyhow::ensure!(target.plain_input(), "invalid password or code field; use secure input");
        }
        if let Some(url) = target.destination() {
            browsers.access(turn, url).await?;
        }
        if requires_execution_approval(&action) {
            let destination = target
                .destination()
                .map(reqwest::Url::parse)
                .transpose()?
                .map(|u| u.origin().ascii_serialization());
            let mut control = target.description();
            if let Action::Press { key } = &action {
                control = format!("{key} · {control}");
            }
            if let Action::Type { submit: true, .. } = &action {
                control = format!("{control} + Enter");
            }
            if let Some(dest) = &destination {
                control.push_str(&format!(" → {dest}"));
            }
            let mut details = json!({
                "profile":browsers.profile_name,"tab":browsers.tab,"origin":origin,
                "destination":destination,"control":control,"ref":reference,
                "key":args["key"],"submit":args["submit"],"scope":"once"
            });
            if name == "browser_resolve" {
                details["id"] = json!(blockers::resolve_id(args)?);
            }
            confirm(turn, name, name, format!("Confirm one action on {origin}"), details).await?;
        }
        anyhow::ensure!(browsers.existing(conv.id).await?.id == session.id, "tab changed");
        if matches!(action, Action::Snapshot) {
            let page = session.target(None).await?;
            anyhow::ensure!(target == page, "page changed");
            let view = session.perform(action, reference, target).await?;
            return blockers::snapshot(&session, &page, render(&view, false)).await;
        }
        let target = if let Some(approval) = turn.refresh.filter(|a| a.blocker_aware()) {
            if name == "browser_resolve" {
                // The live id/ref binds the approved layer. Invalidate staged
                // writes before dispatch, even if this future is cancelled.
                approval.blocker_interrupted();
                let _ = session.perform(action, reference, target).await;
                bail!("browser resolution interrupted refresh; do not retry");
            }
            target.require_clear()
        } else {
            target
        };
        let result = session.perform(action, reference, target).await;
        (browsers.explain_obscured(turn, &session, name, result).await?, false)
    };
    Ok(render(&view, reopened))
}

// Any link, key or input can have delegated listeners. Never infer a safe
// activation from a label, URL, missing onclick attribute or submit=false.
fn requires_execution_approval(action: &Action) -> bool {
    matches!(
        action,
        Action::Click { .. }
            | Action::Select { .. }
            | Action::Type { .. }
            | Action::Press { .. }
            | Action::Back
    )
}

/// Reads like a snapshot. Stopping the turn drops the wait.
async fn wait(browsers: &Browsers, turn: &Turn<'_>, args: &Value) -> Result<String> {
    let (wanted, timeout) = wait_arguments(args, turn.runtime.control.policy().browser_wait_seconds)?;
    let session = browsers.existing(turn.conv.id).await?;
    let page = session.target(None).await?;
    browsers.access(turn, page.url()).await?;
    let clear = args["clear"] == true;
    let timeout = if clear { bounded::clear_timeout(turn, timeout)? } else { timeout };
    let (view, matched) = session.wait(page, wanted, timeout).await?;
    if clear
        && !matched
        && let Some(approval) = turn.refresh.filter(|a| a.blocker_aware())
    {
        approval.blocker_interrupted();
        approval.check_dialogs()?;
    }
    Ok(render_wait(&view, matched))
}

fn wait_arguments(args: &Value, seconds: u64) -> Result<(WaitFor, Duration)> {
    #[derive(Deserialize)]
    struct A {
        text: Option<String>,
        gone: Option<String>,
        #[serde(default)]
        clear: bool,
        timeout_ms: Option<u64>,
    }
    let a: A = serde_json::from_value(args.clone()).context("invalid arguments")?;
    let (limit, default) = wait_bounds_ms(seconds);
    let ms = a.timeout_ms.unwrap_or(default);
    if ms > limit {
        return Err(RuntimeFault {
            code: "BROWSER_WAIT_LIMIT".into(),
            actual: Some(ms),
            limit: Some(limit),
            unit: Some("ms".into()),
        }
        .into());
    }
    let wanted = WaitFor::with_clear(a.text.as_deref(), a.gone.as_deref(), a.clear)?;
    Ok((wanted, Duration::from_millis(ms)))
}

/// The first line is ours; page text cannot precede it.
fn render_wait(v: &PageView, matched: bool) -> String {
    format!("Matched: {matched}\n{}", render(v, false))
}

// A display hint must never make a credential eligible for filling, even by explicit ID.
async fn registered_login(vault: &Vault, info: &SecretInfo, origin: &str) -> Result<bool> {
    Ok(info.kind == SecretKind::Login
        && !origin.is_empty()
        && vault.browser_logins().browser_login_origin(info.id).await?.as_deref() == Some(origin))
}

async fn registered_logins(vault: &Vault, origin: &str) -> Result<Vec<SecretInfo>> {
    let mut stored = Vec::new();
    for info in vault.list().await? {
        if registered_login(vault, &info, origin).await? {
            stored.push(info);
        }
    }
    // Suggestions can order eligible accounts, never include or exclude one.
    stored.sort_by_key(|s| s.origins.iter().position(|hint| hint == origin).unwrap_or(usize::MAX));
    Ok(stored)
}

async fn fill_secret(browsers: &Browsers, turn: &Turn<'_>, args: &Value) -> Result<String> {
    let (vault, conv) = (turn.vault, turn.conv);
    #[derive(Deserialize)]
    struct A {
        secret: Option<Uuid>,
        name: Option<String>,
        r#ref: u32,
        field: LoginField,
    }
    let a: A = serde_json::from_value(args.clone()).context("invalid arguments")?;
    let session = browsers.existing(conv.id).await?;
    let target = session.target(Some(a.r#ref)).await?;
    browsers.access(turn, target.url()).await?;
    let origin = target.origin()?;
    let secret = match a.secret {
        Some(id) => id,
        None => {
            let mut stored = registered_logins(vault, &origin).await?;
            let map = browsers.vault.profiles().await?;
            if let Some(links) = browsers.profile.and_then(|id| map.get(&id)).map(|p| &p.logins)
                && stored.iter().any(|s| links.contains(&s.id))
            {
                stored.retain(|s| links.contains(&s.id));
            }
            match stored.as_slice() {
                [one] => one.id,
                [] => {
                    let host = origin.strip_prefix("https://").unwrap_or(&origin).to_string();
                    let request = RequestKind::Credential {
                        name: a.name.unwrap_or(host),
                        origins: vec![origin.clone()],
                        fields: vec![
                            CredentialField {
                                name: "username".into(),
                                label: "Username or email".into(),
                                secret: false,
                                optional: false,
                            },
                            CredentialField {
                                name: "password".into(),
                                label: "Password".into(),
                                secret: true,
                                optional: false,
                            },
                        ],
                        sign_in: true,
                        secret_kind: SecretKind::Login,
                    };
                    match ask_while_open(&session, conv.ask_sign_in(request, origin.clone())).await {
                        Some(Answer::Stored(id)) => id,
                        Some(_) => return Ok("The user declined to sign in.".into()),
                        None => bail!("cancelled"),
                    }
                }
                many => {
                    let q = RequestKind::AccountChoice {
                        origin: origin.clone(),
                        accounts: many.iter().map(|s| s.name.clone()).collect(),
                    };
                    match ask_while_open(&session, conv.ask(q)).await {
                        Some(Answer::Chosen(i)) if i < many.len() => many[i].id,
                        Some(_) => return Ok("The user did not choose a sign-in.".into()),
                        None => bail!("cancelled"),
                    }
                }
            }
        }
    };
    browsers.link(turn, &session, secret, &origin).await?;
    anyhow::ensure!(session.target(Some(a.r#ref)).await? == target, "login target changed");
    let view = session.fill_secret(a.r#ref, secret, a.field).await?;
    Ok(format!("Filled from secret {secret}.\n{}", render(&view, false)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use unum_proto::browser::Element;

    #[tokio::test]
    async fn hints_rank_registered_logins_without_authorizing_fill() -> Result<()> {
        use unum_proto::vault::PutSecret;
        let dir = tempfile::tempdir()?;
        let (vault, _) = Vault::open(dir.path().into(), None, None).await?;
        let page = "https://login.example";
        let other = "https://other.example";
        let login = |name: &str, origins: &[&str]| PutSecret {
            name: name.into(),
            kind: SecretKind::Login,
            origins: origins.iter().map(|s| s.to_string()).collect(),
            fields: [("username".into(), "fixture".into())].into(),
        };
        vault.create(&login("generic", &[page])).await?;
        vault.browser_logins().create_login(&login("cross-site", &[page]), other).await?;
        vault.browser_logins().create_login(&login("unranked", &[]), page).await?;
        vault.browser_logins().create_login(&login("secondary", &[other, page]), page).await?;
        vault.browser_logins().create_login(&login("primary", &[page, other]), page).await?;
        let stored = registered_logins(&vault, page).await?;
        assert_eq!(
            stored.iter().map(|s| s.name.as_str()).collect::<Vec<_>>(),
            ["primary", "secondary", "unranked"]
        );
        Ok(())
    }

    #[tokio::test]
    async fn reset_clears_persisted_state_without_cdp() -> Result<()> {
        use unum_proto::browser::{BrowserState, SiteState};
        let dir = tempfile::tempdir()?;
        let (_, vault) = Vault::open(dir.path().into(), None, None).await?;
        let browsers = Browsers::new(None, vault.clone(), Duration::ZERO);
        let site = "example.org";
        let new =
            |name: &str| unum_proto::browser::NewProfile { name: name.into(), description: String::new() };
        // Nothing is stored without a profile.
        assert!(vault.get_state(site).await.is_err());
        let first_id = *vault.profiles().await?.keys().next().unwrap();
        let first = vault.profile(first_id);
        first
            .put_state(SiteState {
                site: site.into(),
                state: BrowserState { cookies: vec![json!({"name":"test"})], ..Default::default() },
            })
            .await?;
        assert_eq!(first.get_state(site).await?.cookies.len(), 1);
        let work_id = browsers.add_profile(new("Work")).await?.id;
        assert!(browsers.add_profile(new("Work")).await.is_err());
        let work = vault.profile(work_id);
        assert!(work.get_state(site).await?.cookies.is_empty());
        work.put_state(SiteState {
            site: site.into(),
            state: BrowserState {
                cookies: vec![json!(2)],
                local_storage: std::collections::BTreeMap::from([(
                    "https://example.org".into(),
                    std::collections::BTreeMap::from([("key".into(), "value".into())]),
                )]),
            },
        })
        .await?;
        assert_eq!(first.get_state(site).await?.cookies[0]["name"], "test");
        assert!(first.get_state(site).await?.local_storage.is_empty());
        assert_eq!(vault.profile(work_id).get_state(site).await?.cookies[0], 2);
        let mut index = vault.profiles().await?;
        let link = Uuid::new_v4();
        index.get_mut(&work_id).unwrap().logins.push(link);
        vault.save_profiles(&index).await?;
        assert_eq!(vault.profiles().await?[&work_id].logins, vec![link]);
        assert!(vault.profiles().await?[&first_id].logins.is_empty());
        let other = browsers.scoped(Uuid::new_v4());
        let theirs = other.vault.profile(first_id);
        assert!(theirs.get_state(site).await?.cookies.is_empty());
        theirs
            .put_state(SiteState {
                site: site.into(),
                state: BrowserState { cookies: vec![json!({"name":"other"})], ..Default::default() },
            })
            .await?;
        browsers.reset().await?;
        assert_eq!(theirs.get_state(site).await?.cookies[0]["name"], "other");
        assert_eq!(vault.profiles().await?[&work_id].logins, vec![link]);
        assert!(work.get_state(site).await?.cookies.is_empty());
        assert!(first.get_state(site).await?.cookies.is_empty());
        browsers.remove_profile(work_id).await?;
        let again = browsers.add_profile(new("Work")).await?.id;
        assert_ne!(again, work_id, "a reused name is a different profile");
        assert!(vault.profiles().await?[&again].logins.is_empty());
        browsers.reset().await?;
        Ok(())
    }

    #[tokio::test]
    async fn reset_disposes_active_and_detached_sessions_before_reopening() -> Result<()> {
        use axum::{
            Json, Router,
            extract::ws::{Message, WebSocketUpgrade},
            routing::{any, get},
        };
        use tokio::sync::Semaphore;

        // Pause the mock Chromium at each disposal so the race is deterministic.
        let disposing = Arc::new(Semaphore::new(0));
        let resume = Arc::new(Semaphore::new(0));
        let (started, release) = (disposing.clone(), resume.clone());
        let cdp = Router::new()
            .route(
                "/json/version",
                get(|| async {
                    Json(json!({"webSocketDebuggerUrl":"ws://localhost/devtools/browser/test"}))
                }),
            )
            .route(
                "/devtools/{*path}",
                any(move |ws: WebSocketUpgrade| async move {
                    ws.on_upgrade(move |mut socket| async move {
                        while let Some(Ok(Message::Text(msg))) = socket.recv().await {
                            let req: Value = serde_json::from_str(&msg).unwrap();
                            let result = match req["method"].as_str().unwrap() {
                                "Target.createBrowserContext" => json!({"browserContextId":"ctx"}),
                                "Target.createTarget" => json!({"targetId":"page"}),
                                "Page.getFrameTree" => json!({"frameTree":{"frame":{"id":"page"}}}),
                                "Target.getTargetInfo" => {
                                    json!({"targetInfo":{"targetId":"page","browserContextId":"ctx"}})
                                }
                                "Target.disposeBrowserContext" => {
                                    started.add_permits(1);
                                    release.acquire().await.unwrap().forget();
                                    json!({})
                                }
                                _ => json!({}),
                            };
                            let reply = json!({"id":req["id"],"result":result});
                            if socket.send(Message::Text(reply.to_string().into())).await.is_err() {
                                break;
                            }
                        }
                    })
                }),
            );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let url = format!("http://{}", listener.local_addr()?);
        let server = tokio::spawn(async move { axum::serve(listener, cdp).await.unwrap() });
        let dir = tempfile::tempdir()?;
        let (_, vault) = Vault::open(dir.path().into(), None, None).await?;
        let browsers = Browsers::new(Some(Backend::Cdp(url)), vault, Duration::from_secs(600));
        assert!(browsers.session(Uuid::new_v4(), 1).await.is_err(), "no profile selected");
        let first = *browsers.vault.profiles().await?.keys().next().unwrap();
        let browsers = browsers.select(&json!({"profile":first})).await?;
        let id = Uuid::new_v4();
        let (old, _) = browsers.session(id, 3).await?;
        let sibling = browsers.scoped(Uuid::new_v4());
        assert!(sibling.select(&json!({"profile":first})).await.is_err(), "another owner's profile");
        let theirs = *sibling.vault.profiles().await?.keys().next().unwrap();
        let sibling = sibling.select(&json!({"profile":theirs})).await?;
        assert!(sibling.existing(id).await.is_err());
        let (independent, _) = sibling.session(id, 1).await?;
        assert_ne!(old.id, independent.id);
        let other_tab = browsers.select(&json!({"profile":first,"tab":"second"})).await?;
        let Err(error) = other_tab.session(id, 1).await else { panic!("second tab should be denied") };
        assert_eq!(
            error.downcast_ref::<RuntimeFault>(),
            Some(&RuntimeFault {
                code: "BROWSER_TAB_LIMIT".into(),
                actual: Some(2),
                limit: Some(1),
                unit: Some("count".into()),
            })
        );
        assert_eq!(browsers.session(id, 1).await?.0.id, old.id);
        let (second, _) = other_tab.session(id, 2).await?;
        assert_ne!(old.id, second.id);
        let work = unum_proto::browser::NewProfile { name: "Work".into(), description: String::new() };
        let work_id = browsers.add_profile(work).await?.id;
        let work = browsers.select(&json!({"profile":work_id})).await?;
        assert!(work.session(id, 2).await.is_err(), "profiles share the conversation limit");
        let (work_tab, _) = work.session(id, 3).await?;
        let viewer = browsers.direct(work_id).await?;
        // Labels change under open tabs; their data still belongs to the ID.
        let edit = unum_proto::browser::UpdateProfile {
            name: "Company work".into(),
            description: "Team sites".into(),
            previous_name: "Work".into(),
            previous_description: String::new(),
        };
        browsers.update_profile(work_id, &edit).await?;
        assert_eq!(work.existing(id).await?.id, work_tab.id);
        assert!(!work_tab.disconnected() && !viewer.disconnected());
        let tabs = browsers.tabs(id).await;
        let tab = tabs.iter().find(|t| t.id == work_tab.id).unwrap();
        assert_eq!((tab.profile, tab.profile_name.as_str()), (work_id, "Company work"));
        resume.add_permits(2);
        browsers.reset_profile(work_id, false).await?;
        tokio::time::timeout(Duration::from_secs(5), disposing.acquire_many(2)).await??.forget();
        assert!(work_tab.disconnected() && viewer.disconnected());
        assert!(work.existing(id).await.is_err());
        assert_eq!(other_tab.existing(id).await?.id, second.id);
        assert_eq!(browsers.existing(id).await?.id, old.id);
        assert_eq!(sibling.existing(id).await?.id, independent.id);
        // With a single context, closing the first tab cannot enter disposal.
        tokio::time::timeout(Duration::from_secs(2), other_tab.close_tab(id)).await??;
        assert_eq!(browsers.existing(id).await?.id, old.id);
        assert!(second.disconnected());
        // Same window as the idle reaper between extraction and close.
        browsers.sessions.lock().unwrap().active.remove(&browsers.key(id));
        let (current, _) = browsers.session(id, 3).await?;
        let other = browsers.clone();
        let reset = tokio::spawn(async move { other.reset().await });
        tokio::time::timeout(Duration::from_secs(5), disposing.acquire_many(2)).await??.forget();
        let opening = browsers.session(id, 3);
        tokio::pin!(opening);
        assert!(futures::poll!(&mut opening).is_pending());
        assert!(browsers.barrier.try_lock().is_err());
        resume.add_permits(2);
        reset.await??;
        tokio::time::timeout(Duration::from_secs(1), old.wait_closed()).await?;
        assert!(current.act(Action::Snapshot).await.is_err());
        let (fresh, replaced) = opening.await?;
        assert!(!replaced);
        assert_ne!(fresh.id, old.id);
        assert_ne!(fresh.id, current.id);

        // Suspension must detach the old context even if resume wins the
        // race against the asynchronous disposal task.
        browsers.suspend();
        browsers.resume();
        let (replacement, _) = browsers.session(id, 3).await?;
        assert_ne!(replacement.id, fresh.id);
        tokio::time::timeout(Duration::from_secs(5), disposing.acquire()).await??.forget();
        resume.add_permits(1);
        assert_eq!(browsers.existing(id).await?.id, replacement.id);
        browsers.suspend();
        assert!(browsers.session(id, 3).await.is_err());
        resume.add_permits(1);
        tokio::time::timeout(Duration::from_secs(5), replacement.wait_closed()).await?;
        assert_eq!(sibling.existing(id).await?.id, independent.id);
        resume.add_permits(1);
        sibling.close(id).await;
        server.abort();
        Ok(())
    }

    #[test]
    fn handoff_only_stops_on_cancellation() {
        for answer in [Some(Answer::Dismissed), Some(Answer::Denied)] {
            assert!(handoff_result(Ok(answer), false).unwrap_err().is::<HandoffCancelled>());
        }
        assert!(handoff_result(Ok(None), true).unwrap_err().is::<HandoffCancelled>());
        for answer in [None, Some(Answer::ConnectionFailed)] {
            assert!(!handoff_result(Ok(answer), false).unwrap_err().is::<HandoffCancelled>());
        }
        handoff_result(Ok(Some(Answer::Done)), false).unwrap();
    }

    #[tokio::test]
    async fn expired_handoff_is_a_tool_error() {
        let answer = tokio::time::timeout(Duration::ZERO, std::future::pending()).await;
        let error = handoff_result(answer, false).unwrap_err();
        assert!(!error.is::<HandoffCancelled>());
        assert!(error.to_string().contains("expired"));
    }

    #[test]
    fn outline_uses_live_parent_numbers_and_escapes_text() -> Result<()> {
        let page = render_outline(
            &json!([[-1,"html",null,99],[0,"body",null,55],[1,"div",null,30,{"class":"pick"}],[2,"#text","Hi\n[1]",null]]),
        )?;
        assert!(page.contains(r#"[30] div parent=55 {"class":"pick"}"#));
        assert!(page.contains(r#"parent=30 text="Hi\n[1]""#));
        Ok(())
    }

    #[test]
    fn executions_require_fresh_approval() {
        for key in ["Enter", "Tab", " ", "Space", "ArrowDown", "Escape", "Backspace"] {
            assert!(requires_execution_approval(&Action::Press { key: key.into() }));
        }
        for submit in [false, true] {
            assert!(requires_execution_approval(&Action::Type { r#ref: 1, text: "test".into(), submit }));
        }
        assert!(requires_execution_approval(&Action::Click { r#ref: 1 }));
        assert!(requires_execution_approval(&Action::Select { r#ref: 1, value: "a".into() }));
        assert!(confirms("browser_click") && confirms("browser_select"));
        assert!(!confirms("browser_snapshot") && !confirms("browser_wait"));
        assert!(!requires_execution_approval(&Action::Snapshot));
    }
    #[test]
    fn renders_elements() {
        let v = PageView {
            url: "https://x.com/".into(),
            title: "X".into(),
            text: "Hello".into(),
            elements: vec![
                Element { r#ref: 1, role: "textbox".into(), name: "Email".into(), selected: vec![] },
                Element { r#ref: 2, role: "button".into(), name: "Go".into(), selected: vec![] },
                Element {
                    r#ref: 3,
                    role: "combobox".into(),
                    name: "".into(),
                    selected: vec!["Line \"2\"".into()],
                },
                Element {
                    r#ref: 4,
                    role: "listbox".into(),
                    name: "Days".into(),
                    selected: vec!["Mon".into(), "Tue".into()],
                },
            ],
        };
        let s = render(&v, false);
        assert!(s.contains("[1] textbox \"Email\""));
        assert!(s.contains("[2] button \"Go\"\n"));
        assert!(s.contains("[3] combobox \"\" selected: \"Line \\\"2\\\"\"\n"));
        assert!(s.contains("[4] listbox \"Days\" selected: \"Mon\", \"Tue\"\n"));
        assert_eq!(render_wait(&v, false), format!("Matched: false\n{s}"));
        assert!(render_wait(&v, true).starts_with("Matched: true\nURL: https://x.com/\n"));
    }

    #[test]
    fn wait_policy_matches_schema_and_reports_requested_milliseconds() {
        for (seconds, default) in [(1, 1000), (30, 10000), (600, 10000)] {
            let spec =
                specs_for_wait(seconds).into_iter().find(|s| s.function.name == "browser_wait").unwrap();
            let schema = &spec.function.parameters["properties"]["timeout_ms"];
            let limit = seconds * 1000;
            assert_eq!(schema["maximum"], limit);
            assert_eq!(schema["default"], default);
            assert_eq!(
                wait_arguments(&json!({"text":"a"}), seconds).unwrap().1,
                Duration::from_millis(default)
            );
            assert_eq!(
                wait_arguments(&json!({"gone":"a","timeout_ms":limit}), seconds).unwrap().1,
                Duration::from_secs(seconds)
            );
            let error = wait_arguments(&json!({"text":"a","timeout_ms":limit + 1}), seconds).err().unwrap();
            assert_eq!(
                error.downcast_ref::<RuntimeFault>(),
                Some(&RuntimeFault {
                    code: "BROWSER_WAIT_LIMIT".into(),
                    actual: Some(limit + 1),
                    limit: Some(limit),
                    unit: Some("ms".into()),
                })
            );
        }
    }

    #[test]
    fn wait_is_bounded_and_needs_a_condition() {
        assert!(wait_arguments(&json!({"clear":true,"timeout_ms":0}), 30).is_ok());
        assert!(wait_arguments(&json!({"clear":true,"text":"ready","gone":"loading"}), 30).is_ok());
        for args in [
            json!({}),
            json!({"clear":false}),
            json!({"clear":"true"}),
            json!({"clear":true,"gone":" "}),
            json!({"text":" "}),
            json!({"text":1}),
            json!({"text":"a","timeout_ms":30001}),
            json!({"text":"a","timeout_ms":-1}),
        ] {
            assert!(wait_arguments(&args, 30).is_err(), "{args}");
        }
    }
}
