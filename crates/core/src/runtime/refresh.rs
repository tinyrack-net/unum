//! A capsule fetching its own fresh data. The declared tool runs through the chat
//! path on an unsaved conversation. Background execution never promotes
//! Ask to Allow. The digest pins dependencies; it is not a separate permission.
use super::{
    database::{Overtaken, Snapshot},
    pods::Changed,
    project::{self, Review},
    *,
};
use crate::{UserScope, chat::Conversation, llm::LlmClient};
use std::{
    collections::{BTreeSet, HashMap},
    sync::{
        Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use tokio::sync::watch;
use unum_proto::pods::{BlockerRule, PodSource, PodSummary, RefreshRequest, RefreshState, RefreshStatus};
use uuid::Uuid;

/// Stable reasons that may be shown to the owner.
#[derive(Debug)]
pub(crate) struct Blocked(pub &'static str);
impl std::fmt::Display for Blocked {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.0)
    }
}
impl std::error::Error for Blocked {}

#[derive(Debug)]
pub(crate) struct NotGranted;
impl std::fmt::Display for NotGranted {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("refresh not granted")
    }
}
impl std::error::Error for NotGranted {}

const DIALOG: &str = "A website dialog interrupted the refresh. Run the tool from chat.";
const OUTSIDE: &str = "The page is outside the sites approved for this refresh.";

/// Browser tools by what they do. A new tool is refused until it is classified:
/// credentials, codes, transfers and handing over control need the owner.
#[derive(Debug, PartialEq)]
enum BrowserUse {
    /// May navigate. Page, destination and landing page must be approved.
    Act,
    /// Returns page content. The page it ends on must be approved.
    Read,
    Close,
}
fn browser_use(name: &str) -> Option<BrowserUse> {
    Some(match name {
        "browser_open" | "browser_popup" | "browser_click" | "browser_select" | "browser_type"
        | "browser_press" | "browser_back" | "browser_resolve" => BrowserUse::Act,
        "browser_blockers" | "browser_snapshot" | "browser_wait" | "browser_scroll" => BrowserUse::Read,
        "browser_close" => BrowserUse::Close,
        _ => return None,
    })
}

fn empty_args() -> Value {
    json!({})
}
fn default_interval() -> u32 {
    60
}

#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct Declaration {
    tool: String,
    #[serde(default = "empty_args")]
    args: Value,
    #[serde(default = "default_interval")]
    min_interval_seconds: u32,
    #[serde(default)]
    browser: Option<BrowserScope>,
}
#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct BrowserScope {
    /// A manifest alias, never a host profile name or ID.
    profile: String,
    #[serde(skip)]
    bound: Option<Uuid>,
    origins: Vec<String>,
    #[serde(default)]
    blockers: Vec<BlockerRule>,
}

impl BrowserScope {
    fn validate_blockers(&self) -> Result<()> {
        ensure!(self.blockers.len() <= 16, "expected at most 16 browser blocker rules");
        let exact = |value: &Option<String>, limit| {
            value.as_deref().is_some_and(|s| !s.is_empty() && s.trim() == s && s.len() <= limit)
        };
        for (i, rule) in self.blockers.iter().enumerate() {
            ensure!(
                !self.blockers[..i].iter().any(|other| other.kind == rule.kind
                    && other.message == rule.message
                    && other.button == rule.button),
                "duplicate browser blocker rule"
            );
            match rule.kind.as_str() {
                "modal" => ensure!(
                    exact(&rule.message, 2048)
                        && exact(&rule.button, 256)
                        && rule.action == "dismiss"
                        && rule.on_resolved.as_deref() == Some("report_error")
                        && rule.timeout_ms.is_none(),
                    "modal requires exact message and button, dismiss and onResolved: report_error"
                ),
                "loading" => ensure!(
                    rule.action == "wait"
                        && matches!(rule.timeout_ms, Some(1..=30_000))
                        && rule.message.is_none()
                        && rule.button.is_none()
                        && rule.on_resolved.is_none(),
                    "loading requires wait and timeoutMs in 1..30000"
                ),
                _ => bail!("unknown browser blocker type"),
            }
        }
        Ok(())
    }
}

fn exact_origin(origin: &str) -> bool {
    reqwest::Url::parse(origin).is_ok_and(|url| {
        // Unit tests serve their synthetic sites from loopback.
        let local = cfg!(test) && url.host_str() == Some("127.0.0.1");
        // The URL parser accepts wildcards as host names.
        let host = url.host_str().is_some_and(|h| {
            h.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b':' | b'[' | b']'))
        });
        host && (url.scheme() == "https" || local) && url.origin().ascii_serialization() == origin
    })
}

/// Everything that can be checked from the capsule's own source.
pub(super) fn declaration(files: &BTreeMap<String, String>) -> Result<Option<Declaration>> {
    let Some(source) = files.get("capsule.json") else { return Ok(None) };
    let mut root: Value = serde_json::from_str(source).context("invalid capsule.json")?;
    let Some(value) = root.get_mut("refresh").map(Value::take) else { return Ok(None) };
    let d: Declaration = serde_json::from_value(value)?;
    let tool = project::manifest(files)?.remove(&d.tool).context("refresh tool is not declared")?;
    let tool = project::definition(files, &d.tool, tool)?;
    jsonschema::validator_for(&tool.input_schema)?
        .validate(&d.args)
        .map_err(|e| anyhow::anyhow!("invalid refresh args: {e}"))?;
    ensure!(d.min_interval_seconds <= 86400, "minIntervalSeconds must be 0..86400");
    if let Some(browser) = &d.browser {
        browser.validate_blockers()?;
        ensure!(
            root["permissions"]["profiles"]
                .as_array()
                .is_some_and(|a| a.iter().any(|v| v.as_str() == Some(browser.profile.as_str()))),
            "refresh.browser.profile must be a declared profile alias"
        );
        ensure!((1..=8).contains(&browser.origins.len()), "expected 1-8 browser origins");
        ensure!(
            browser.origins.iter().all(|o| exact_origin(o)),
            "browser origins must be exact https origins such as https://www.example.com"
        );
        ensure!(
            browser.origins.iter().collect::<BTreeSet<_>>().len() == browser.origins.len(),
            "duplicate browser origin"
        );
    }
    let own = Script {
        read: tool.read,
        write: tool.write,
        fetch: tool.fetch,
        calls: tool.calls,
        ..Default::default()
    };
    d.reach(std::slice::from_ref(&own))?;
    Ok(Some(d))
}

impl Declaration {
    fn bind(&mut self, access: &unum_proto::pods::CapsuleAccess) {
        if let Some(b) = &mut self.browser {
            b.bound = access.profiles.get(&b.profile).and_then(Option::as_deref).and_then(|v| v.parse().ok());
        }
    }

    fn blockers(&self) -> &[BlockerRule] {
        self.browser.as_ref().map_or(&[], |b| b.blockers.as_slice())
    }

    fn allows(&self, name: &str) -> bool {
        callable(name) && (name != "browser_resolve" || self.blockers().iter().any(|r| r.kind == "modal"))
    }

    /// Refuse access an unattended run can never have.
    fn reach(&self, scripts: &[Script]) -> Result<()> {
        for s in scripts {
            ensure!(s.read.is_empty() && s.write.is_empty(), "a refresh has no chat files to read or write");
            for name in &s.calls {
                ensure!(self.allows(name), "not available to a refresh: {name}");
                ensure!(
                    self.browser.is_some() || !crate::browser::is_browser_tool(name),
                    "refresh.browser is required for {name}"
                );
            }
        }
        Ok(())
    }

    pub(super) fn request(&self, scripts: &[Script]) -> RefreshRequest {
        let mut fetch: Vec<Grant> = vec![];
        for grant in scripts.iter().flat_map(|s| &s.fetch) {
            if !fetch.contains(grant) {
                fetch.push(grant.clone());
            }
        }
        RefreshRequest {
            tool: self.tool.clone(),
            calls: scripts
                .iter()
                .flat_map(|s| s.calls.iter().cloned())
                .collect::<BTreeSet<_>>()
                .into_iter()
                .collect(),
            fetch,
            profile: self.browser.as_ref().and_then(|b| b.bound),
            profile_name: None,
            origins: self.browser.as_ref().map(|b| b.origins.clone()).unwrap_or_default(),
            blockers: self.blockers().to_vec(),
            min_interval_seconds: self.min_interval_seconds,
        }
    }

    // The source digest already covers the manifest. Bind the parsed values too,
    // so a change in how they are read cannot widen an old consent.
    fn digest(&self, review: &Review) -> String {
        let browser = self.browser.as_ref().map(|b| (&b.profile, &b.origins));
        // Preserve the digest of existing, non-opted-in refreshes.
        let mut scope = json!(["refresh", review.digest, self.tool, self.args, browser]);
        if !self.blockers().is_empty() {
            scope.as_array_mut().unwrap().push(json!(self.blockers()));
        }
        script_digest(&scope)
    }
}

fn callable(name: &str) -> bool {
    if crate::browser::is_browser_tool(name) {
        return browser_use(name).is_some();
    }
    !matches!(name, "ask_user" | "request_credential")
}

// Unattended execution needs standing Run consent. The shared runtime checks
// the executing capsule's live access for each operation, including nested calls.
fn refresh_allowed(p: &policy::Policy, id: &str) -> bool {
    policy::capsule_decision(p, "run", Some(id), Decision::Ask) == Decision::Auto
}

/// Scope of one unattended run, resolved against the current source.
pub(crate) struct Approval {
    id: String,
    revision: i64,
    /// Pinned for this execution, including the nested sources.
    digest: String,
    /// Digest and pins of the tool, verified again when it starts.
    reviewed: String,
    declared: Declaration,
    // A fresh conversation owns every tab. Keep even closed/replaced tabs
    // until the final check: an alert can disappear between two calls.
    blocker_aware: bool,
    pending: Mutex<BTreeSet<Uuid>>,
    interrupted: AtomicBool,
    tabs: Mutex<Vec<Arc<browser_hub::Session>>>,
    writes: Mutex<BTreeMap<String, Pending>>,
}

struct Pending {
    stamp: String,
    state: BTreeMap<String, Value>,
    image: Option<String>,
    changed_keys: bool,
}

impl Approval {
    pub(crate) fn blocker_aware(&self) -> bool {
        self.blocker_aware
    }

    pub(crate) fn set_pending_blockers(&self, session_id: Uuid, blocked: bool) {
        let mut pending = self.pending.lock().unwrap();
        if blocked {
            pending.insert(session_id);
        } else {
            pending.remove(&session_id);
        }
    }

    pub(crate) fn blocker_rules(&self) -> &[BlockerRule] {
        self.declared.blockers()
    }

    /// A handled DOM interruption still invalidates this entire run, including
    /// nested writes. A JS catch or a subsequently clear page cannot reset it.
    pub(crate) fn blocker_interrupted(&self) {
        self.interrupted.store(true, Ordering::Release);
    }

    pub(crate) fn watch(&self, tab: &Arc<browser_hub::Session>) {
        let mut tabs = self.tabs.lock().unwrap();
        if !tabs.iter().any(|t| Arc::ptr_eq(t, tab)) {
            tabs.push(tab.clone());
        }
    }

    pub(crate) fn check_dialogs(&self) -> Result<()> {
        ensure!(
            !self.interrupted.load(Ordering::Acquire)
                && self.tabs.lock().unwrap().iter().all(|t| t.dialog_revision() == 0 && t.dialog().is_none()),
            Blocked(DIALOG)
        );
        Ok(())
    }

    // A nested tool can finish before another tab opens a dialog. Stage all
    // writes of browser refreshes together, without holding SQL locks over JS.
    pub(super) fn overlay(&self, name: &str, snapshot: &mut Snapshot) -> Result<()> {
        if let Some(w) = self.writes.lock().unwrap().get(name) {
            ensure!(w.stamp == snapshot.generation, Overtaken);
            snapshot.storage.clone_from(&w.state);
            if let Some(image) = &w.image {
                snapshot.db_image.clone_from(image);
            }
        }
        Ok(())
    }

    pub(super) fn stage(
        &self,
        name: &str,
        stamp: &str,
        state: &BTreeMap<String, Value>,
        image: Option<&str>,
        changed_keys: bool,
    ) -> Result<()> {
        self.check_dialogs()?;
        let mut writes = self.writes.lock().unwrap();
        let w = writes.entry(name.into()).or_insert_with(|| Pending {
            stamp: stamp.into(),
            state: Default::default(),
            image: None,
            changed_keys: false,
        });
        ensure!(w.stamp == stamp, Overtaken);
        ensure!(
            serde_json::to_vec(state)?.len() <= 1024 * 1024 && image.is_none_or(|i| i.len() <= 349528),
            "storage too large"
        );
        w.state.clone_from(state);
        if let Some(image) = image {
            w.image = Some(image.into());
        }
        w.changed_keys |= changed_keys;
        Ok(())
    }

    pub(super) fn browser_run(&self) -> bool {
        self.declared.browser.is_some()
    }

    // Pending blockers do not prevent an explicit wait/resolve. Only a clear
    // observation on the same session can retire one, never closing the tab.
    async fn check_blockers(&self) -> Result<()> {
        if !self.blocker_aware() {
            return Ok(());
        }
        let tabs = self.tabs.lock().unwrap().clone();
        for tab in tabs {
            if !tab.disconnected() {
                let blocked = match tab.blockers().await {
                    Ok(layers) => layers.iter().any(|layer| layer.blocking),
                    Err(_) => true,
                };
                self.set_pending_blockers(tab.id, blocked);
            }
        }
        if !self.pending.lock().unwrap().is_empty() {
            self.blocker_interrupted();
        }
        self.check_dialogs()
    }

    async fn commit(&self, turn: &Turn<'_>) -> Result<()> {
        self.check_dialogs()?;
        self.check_blockers().await?;
        // Stop all page activity before checking revisions for the last time.
        // No newly opened tab can race this: the outer worker is finished.
        let (browsers, tabs) = (turn.browsers.in_background(), turn.conv.id);
        tokio::spawn(async move { browsers.close(tabs).await }).await?;
        self.check_dialogs()?;
        self.check(turn).await?;
        let writes = std::mem::take(&mut *self.writes.lock().unwrap());
        let mut tx = turn.runtime.db.pool.begin().await?;
        let mut changed = false;
        for (name, w) in writes {
            turn.runtime.write_capsule(&mut tx, &name, &w.stamp, &w.state, w.image.as_deref()).await?;
            changed |= w.changed_keys;
        }
        self.check_dialogs()?;
        tx.commit().await?;
        if changed {
            turn.runtime.changed();
        }
        Ok(())
    }

    /// Before every call: the same consent for the same source, on an active account.
    pub(crate) async fn check(&self, turn: &Turn<'_>) -> Result<()> {
        self.check_dialogs()?;
        let r = turn.runtime;
        ensure!(
            turn.server.is_active()
                && r.refresh_approval(&self.id, self.revision).await.is_ok_and(|a| a.digest == self.digest),
            Blocked("The refresh permission changed.")
        );
        Ok(())
    }

    pub(crate) fn tool(&self, name: &str) -> Result<()> {
        self.check_dialogs()?;
        ensure!(self.declared.allows(name), Blocked("The refresh tried to use a tool it cannot have."));
        Ok(())
    }

    /// The current page, a control's destination and a new address all pass here.
    pub(crate) fn page(&self, profile: Option<Uuid>, url: &reqwest::Url) -> Result<()> {
        let origin = url.origin().ascii_serialization();
        let approved = self
            .declared
            .browser
            .as_ref()
            .is_some_and(|b| profile.is_some() && b.bound == profile && b.origins.contains(&origin));
        ensure!(approved, Blocked(OUTSIDE));
        Ok(())
    }

    pub(crate) fn uses_profile(&self, profile: Uuid) -> bool {
        self.declared.browser.as_ref().is_some_and(|b| b.bound == Some(profile))
    }

    /// `LOGIN_REQUIRED`, optionally followed by a space and an https URL.
    fn login(&self, error: &str) -> Option<Option<String>> {
        let line = error.lines().next()?;
        // JavaScript prints an error as "Name: message".
        let line = match line.split_once(": ") {
            Some((name, rest)) if name.ends_with("Error") && !name.contains(' ') => rest,
            _ => line,
        };
        let rest = line.strip_prefix("LOGIN_REQUIRED")?;
        if rest.chars().next().is_some_and(|c| c.is_alphanumeric() || c == '_') {
            return None;
        }
        let url =
            rest.strip_prefix(' ').and_then(|r| r.split_whitespace().next()).filter(|u| u.len() <= 2048);
        Some(url.and_then(|raw| {
            let url = reqwest::Url::parse(raw).ok()?;
            let approved =
                self.declared.browser.as_ref()?.origins.contains(&url.origin().ascii_serialization());
            (approved && url.username().is_empty() && url.password().is_none()).then(|| url.to_string())
        }))
    }
}

impl Resources {
    /// Name of the declared profile. A deleted profile, or one of another account,
    /// is an error: nothing may be granted or run for it.
    async fn refresh_profile(&self, d: &Declaration) -> Result<Option<String>> {
        let Some(browser) = &d.browser else { return Ok(None) };
        let profiles = self.profiles.as_ref().context("no browser profiles")?.profiles().await?;
        let profile = profiles
            .get(&browser.bound.context("browser profile not linked")?)
            .context("unknown browser profile ID in refresh.browser")?;
        Ok(Some(profile.name.clone()))
    }

    /// The declaration with everything it reaches, or None without one.
    pub(super) async fn refresh_review(&self, s: &Snapshot) -> Result<Option<(Declaration, Review)>> {
        let Some(d) = declaration(&s.files)? else { return Ok(None) };
        let script = s.script(Some(&d.tool), &d.args, false)?;
        let review = self.review(s, Some(&d.tool), script).await?;
        d.reach(&review.scripts)?;
        Ok(Some((d, review)))
    }

    /// Also covers capsules the tool calls, which source validation cannot see.
    pub(super) async fn check_refresh(&self, source: &PodSource) -> Result<()> {
        let draft = Snapshot {
            files: source.files.clone(),
            epoch: String::new(),
            storage: Default::default(),
            generation: String::new(),
            revision: source.revision,
            db_image: String::new(),
            has_view: true,
        };
        self.validate_refresh(&draft).await.context("invalid refresh in capsule.json")
    }

    pub(super) async fn validate_refresh(&self, s: &Snapshot) -> Result<()> {
        self.refresh_review(s).await?;
        Ok(())
    }

    /// The digest a new consent stores.
    pub(super) async fn refresh_digest(&self, id: &str, revision: i64) -> Result<String> {
        let s = self.snapshot(id).await?;
        ensure!(s.revision == revision, Changed);
        let (mut declared, review) = self.refresh_review(&s).await?.context("no refresh declared")?;
        let access = super::access::load_db(&self.db, id).await?;
        declared.bind(&access);
        self.refresh_profile(&declared).await?;
        Ok(script_digest(&json!([declared.digest(&review), access.revision])))
    }

    pub(super) async fn resolve_refresh(&self, summary: PodSummary) -> Result<PodSummary> {
        self.resolve_access(summary, &self.db.policy().await?).await
    }
    async fn resolve_access(&self, mut summary: PodSummary, p: &policy::Policy) -> Result<PodSummary> {
        pods::resolve_access(p, &mut summary);
        if summary.refresh_request.is_none() {
            summary.refresh = false;
            return Ok(summary);
        }
        // Removed since the listing, or a declaration that can never run.
        let resolved = match self.snapshot(&summary.id).await {
            Ok(s) if s.revision == summary.revision => match self.refresh_review(&s).await {
                Ok(Some((mut d, review))) => {
                    d.bind(&super::access::load_db(&self.db, &summary.id).await?);
                    let mut request = d.request(&review.scripts);
                    // Without its profile it is still shown, but never granted.
                    let profile = self.refresh_profile(&d).await;
                    let granted = s.has_view && profile.is_ok() && refresh_allowed(p, &summary.id);
                    request.profile_name = profile.ok().flatten();
                    Some((granted, request))
                }
                _ => None,
            },
            _ => None,
        };
        (summary.refresh, summary.refresh_request) = match resolved {
            Some((granted, request)) => (granted, Some(request)),
            None => (false, None),
        };
        Ok(summary)
    }

    pub(super) async fn resolve_refreshes(&self, items: Vec<PodSummary>) -> Result<Vec<PodSummary>> {
        let mut resolved = Vec::with_capacity(items.len());
        let p = self.db.policy().await?;
        for item in items {
            resolved.push(self.resolve_access(item, &p).await?);
        }
        Ok(resolved)
    }

    /// The valid consent for exactly this revision.
    pub(crate) async fn refresh_approval(&self, id: &str, revision: i64) -> Result<Approval> {
        let s = self.snapshot(id).await.map_err(|_| Changed)?;
        ensure!(s.revision == revision, Changed);
        ensure!(s.has_view, NotGranted);
        let Ok(Some((mut declared, review))) = self.refresh_review(&s).await else { bail!(NotGranted) };
        let access = super::access::load_db(&self.db, id).await?;
        declared.bind(&access);
        let digest = script_digest(&json!([declared.digest(&review), access.revision]));
        ensure!(
            refresh_allowed(&self.db.policy().await?, id) && self.refresh_profile(&declared).await.is_ok(),
            NotGranted
        );
        Ok(Approval {
            id: id.into(),
            revision,
            digest,
            blocker_aware: !declared.blockers().is_empty()
                || review
                    .scripts
                    .iter()
                    .flat_map(|s| &s.calls)
                    .any(|name| matches!(name.as_str(), "browser_blockers" | "browser_resolve")),
            reviewed: review.digest,
            declared,
            pending: Default::default(),
            interrupted: Default::default(),
            tabs: Default::default(),
            writes: Default::default(),
        })
    }

    /// Resolves when the revision, policy, dependency set or profile changes.
    pub(crate) async fn refresh_revoked(&self, id: &str, revision: i64) {
        let mut changes = self.refreshes.changes.subscribe();
        let Ok(initial) = self.refresh_approval(id, revision).await else { return };
        while self.refresh_approval(id, revision).await.is_ok_and(|a| a.digest == initial.digest) {
            if changes.changed().await.is_err() {
                return;
            }
        }
    }
}

struct Job {
    run: Uuid,
    digest: String,
    revision: i64,
    started_at: i64,
    cancel: watch::Sender<bool>,
    done: watch::Sender<bool>,
}
impl Job {
    async fn finished(&self, limit: Duration) -> bool {
        tokio::time::timeout(limit, self.done.subscribe().wait_for(|done| *done)).await.is_ok()
    }
}

type Key = (Uuid, String);

/// Running refreshes of all accounts. Finished ones are in the database.
pub(super) struct Refreshes {
    running: Mutex<HashMap<Key, Arc<Job>>>,
    /// Serializes the decision to start, never a run.
    starting: tokio::sync::Mutex<()>,
    changes: watch::Sender<()>,
}
impl Default for Refreshes {
    fn default() -> Self {
        Self { running: Default::default(), starting: Default::default(), changes: watch::Sender::new(()) }
    }
}
impl Refreshes {
    pub(super) fn recheck(&self) {
        self.changes.send_replace(());
    }
    fn get(&self, key: &Key) -> Option<Arc<Job>> {
        self.running.lock().unwrap().get(key).cloned()
    }
}

/// Frees the slot even if the run panics, after its result was stored.
struct Occupied {
    refreshes: Arc<Refreshes>,
    key: Key,
    job: Arc<Job>,
}
impl Drop for Occupied {
    fn drop(&mut self) {
        self.refreshes.running.lock().unwrap().remove(&self.key);
        self.job.done.send_replace(true);
    }
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

struct Finished {
    digest: String,
    status: RefreshStatus,
}

struct Outcome {
    state: RefreshState,
    message: Option<&'static str>,
    login_url: Option<String>,
}
impl Outcome {
    fn new(state: RefreshState, message: &'static str) -> Self {
        Self { state, message: Some(message), login_url: None }
    }
}

const STOP_WAIT: Duration = Duration::from_secs(10);
const TAB_WAIT: Duration = Duration::from_secs(60);

pub(crate) async fn start(
    app: &Arc<UserScope>,
    id: &str,
    revision: i64,
    force: bool,
) -> Result<RefreshStatus> {
    let r = &app.runtime;
    let key = (app.owner, id.to_owned());
    loop {
        let approval = r.refresh_approval(id, revision).await?;
        let old = {
            let _starting = r.refreshes.starting.lock().await;
            match r.refreshes.get(&key) {
                Some(job)
                    if job.digest == approval.digest && job.revision == revision && !*job.cancel.borrow() =>
                {
                    return r.refresh_running(id, &job).await;
                }
                Some(job) => job,
                None => {
                    // A finishing run stores its result before it frees the slot.
                    let last = r.refresh_finished(id).await?;
                    let interval = i64::from(approval.declared.min_interval_seconds) * 1000;
                    if !force
                        && let Some(last) = last
                        && last.digest == approval.digest
                        && last.status.finished_at.is_some_and(|at| (0..interval).contains(&(now_ms() - at)))
                    {
                        return Ok(last.status);
                    }
                    ensure!(app.is_active(), NotGranted);
                    let job = Arc::new(Job {
                        run: Uuid::new_v4(),
                        digest: approval.digest.clone(),
                        revision,
                        started_at: now_ms(),
                        cancel: watch::Sender::new(false),
                        done: watch::Sender::new(false),
                    });
                    r.refreshes.running.lock().unwrap().insert(key.clone(), job.clone());
                    let slot = Occupied { refreshes: r.refreshes.clone(), key, job: job.clone() };
                    tokio::spawn(drive(app.clone(), approval, slot));
                    return r.refresh_running(id, &job).await;
                }
            }
        };
        // Superseded by an edit or cancelled: let it close its tabs first.
        if !old.finished(STOP_WAIT).await {
            return r.refresh_running(id, &old).await;
        }
    }
}

pub(crate) async fn status(app: &UserScope, id: &str, revision: i64) -> Result<RefreshStatus> {
    let r = &app.runtime;
    let approval = r.refresh_approval(id, revision).await?;
    if let Some(job) = r.refreshes.get(&(app.owner, id.to_owned())).filter(|j| j.digest == approval.digest) {
        return r.refresh_running(id, &job).await;
    }
    let generation = r.refresh_generation(id).await?;
    Ok(match r.refresh_finished(id).await? {
        Some(last) if last.digest == approval.digest => last.status,
        // A result of earlier source says nothing about this one.
        last => RefreshStatus {
            state: RefreshState::Idle,
            run: None,
            started_at: None,
            finished_at: None,
            last_success_at: last.and_then(|l| l.status.last_success_at),
            generation,
            message: None,
            login_url: None,
        },
    })
}

pub(crate) async fn cancel(app: &UserScope, id: &str, revision: i64) -> Result<()> {
    let r = &app.runtime;
    r.refresh_approval(id, revision).await?;
    if let Some(job) = r.refreshes.get(&(app.owner, id.to_owned())) {
        job.cancel.send_replace(true);
        job.finished(STOP_WAIT).await;
    }
    Ok(())
}

async fn drive(app: Arc<UserScope>, approval: Approval, slot: Occupied) {
    let conv = app.conversations.unattended_draft();
    let outcome = attempt(&app, &approval, &slot.job, &conv).await;
    conv.stop();
    // Detached, so the tabs also close when the browser answers slowly.
    let (browsers, tabs) = (app.browsers.in_background(), conv.id);
    let closing = tokio::spawn(async move { browsers.close(tabs).await });
    let _ = tokio::time::timeout(TAB_WAIT, closing).await;
    // A failed call or timeout may still have left a tab running until cleanup.
    let outcome = if approval.check_dialogs().is_err()
        || (outcome.state == RefreshState::Failed && !approval.pending.lock().unwrap().is_empty())
    {
        Outcome::new(RefreshState::NeedsAttention, DIALOG)
    } else {
        outcome
    };
    tracing::info!(capsule = %approval.id, state = ?outcome.state, "capsule refresh finished");
    // Fails harmlessly when the capsule was deleted meanwhile.
    if let Err(e) = app.runtime.store_refresh(&approval, &slot.job, &outcome).await {
        tracing::debug!("capsule refresh result not stored: {e:#}");
    }
}

async fn attempt(app: &Arc<UserScope>, approval: &Approval, job: &Job, conv: &Conversation) -> Outcome {
    let cancelled = || Outcome::new(RefreshState::Cancelled, "The refresh was stopped.");
    let attention = || {
        Outcome::new(
            RefreshState::NeedsAttention,
            "Your permissions ask before a step of this refresh. Run it from a chat to answer.",
        )
    };
    let mut cancel = job.cancel.subscribe();
    let mut active = app.active.subscribe();
    let mut stop = conv.stop_signal();
    if !*active.borrow() {
        return cancelled();
    }
    let result = tokio::select! {
        biased;
        _ = cancel.wait_for(|c| *c) => return cancelled(),
        // Any change: an account can be disabled and enabled again quickly.
        _ = active.changed() => return cancelled(),
        _ = app.runtime.refresh_revoked(&approval.id, approval.revision) => return cancelled(),
        // Only a request nobody can answer stops this conversation.
        _ = crate::agent::stopped(&mut stop) => return attention(),
        // The exchange enforces the shared deadline. This only covers its setup.
        result = tokio::time::timeout(limits::WALL + Duration::from_secs(60), execute(app, approval, conv)) => result,
    };
    match result {
        _ if conv.needs_attention() => attention(),
        Ok(Ok(_)) => Outcome { state: RefreshState::Succeeded, message: None, login_url: None },
        Ok(Err(_)) if app.runtime.refresh_approval(&approval.id, approval.revision).await.is_err() => {
            cancelled()
        }
        Ok(Err(e)) => explain(approval, &e),
        Err(_) => Outcome::new(RefreshState::Failed, TIMED_OUT),
    }
}

async fn execute(app: &Arc<UserScope>, approval: &Approval, conv: &Conversation) -> Result<String> {
    let deps = crate::api::turn_deps(app, conv, LlmClient::unconfigured(), None).await?;
    let turn = Turn { refresh: Some(approval), ..deps.turn(conv) };
    let d = &approval.declared;
    let output = crate::agent::scheduled(
        &turn,
        &approval.id,
        Some(d.tool.clone()),
        d.args.clone(),
        &approval.reviewed,
    )
    .await?;
    if approval.browser_run() {
        approval.commit(&turn).await?;
    }
    Ok(output)
}

const TIMED_OUT: &str = "The refresh took too long and was stopped.";

/// Tool errors can quote pages, arguments or services. Only fixed text leaves here.
fn explain(approval: &Approval, error: &anyhow::Error) -> Outcome {
    let text = error.to_string();
    if let Some(login_url) = approval.login(&text) {
        return Outcome {
            state: RefreshState::LoginRequired,
            message: Some("Sign in to the website again."),
            login_url,
        };
    }
    let message = if let Some(blocked) = error.downcast_ref::<Blocked>() {
        blocked.0
    } else if error.is::<Overtaken>() {
        "The capsule's data changed during the refresh. The new data was kept and the result was not saved."
    } else if text.starts_with("live execution timed out") {
        TIMED_OUT
    } else if text.starts_with("runtime busy") {
        "Unum is busy with other programs. Try again later."
    } else if text.starts_with("TOOL_NOT_FOUND")
        || text.starts_with("policy denies")
        || text.starts_with("the user's policy does not allow")
    {
        "A tool this refresh needs is unavailable or blocked by your permissions."
    } else {
        "The refresh failed. Run its tool from a chat to see details."
    };
    Outcome::new(RefreshState::Failed, message)
}

impl Resources {
    async fn refresh_generation(&self, id: &str) -> Result<i64> {
        sqlx::query_scalar("SELECT generation FROM capsule_projects WHERE owner_id=$1 AND id=$2")
            .bind(self.db.owner.to_string())
            .bind(id)
            .fetch_optional(&self.db.pool)
            .await?
            .context(Changed)
    }

    async fn refresh_running(&self, id: &str, job: &Job) -> Result<RefreshStatus> {
        let last = self.refresh_finished(id).await?;
        Ok(RefreshStatus {
            state: RefreshState::Running,
            run: Some(job.run.to_string()),
            started_at: Some(job.started_at),
            finished_at: None,
            last_success_at: last.and_then(|l| l.status.last_success_at),
            generation: self.refresh_generation(id).await?,
            message: None,
            login_url: None,
        })
    }

    async fn refresh_finished(&self, id: &str) -> Result<Option<Finished>> {
        use sqlx::Row;
        let row = sqlx::query(
            "SELECT r.run,r.digest,r.state,r.started_at,r.finished_at,r.last_success_at,r.message,r.login_url,p.generation \
             FROM capsule_refreshes r JOIN capsule_projects p ON p.owner_id=r.owner_id AND p.id=r.id \
             WHERE r.owner_id=$1 AND r.id=$2",
        )
        .bind(self.db.owner.to_string())
        .bind(id)
        .fetch_optional(&self.db.pool)
        .await?;
        let Some(row) = row else { return Ok(None) };
        Ok(Some(Finished {
            digest: row.try_get("digest")?,
            status: RefreshStatus {
                state: serde_json::from_value(json!(row.try_get::<String, _>("state")?))?,
                run: Some(row.try_get("run")?),
                started_at: Some(row.try_get("started_at")?),
                finished_at: Some(row.try_get("finished_at")?),
                last_success_at: row.try_get("last_success_at")?,
                generation: row.try_get("generation")?,
                message: row.try_get("message")?,
                login_url: row.try_get("login_url")?,
            },
        }))
    }

    async fn store_refresh(&self, approval: &Approval, job: &Job, outcome: &Outcome) -> Result<()> {
        let finished = now_ms();
        let success = (outcome.state == RefreshState::Succeeded).then_some(finished);
        debug_assert_eq!(approval.revision, job.revision);
        sqlx::query(
            "INSERT INTO capsule_refreshes(owner_id,id,run,digest,state,started_at,finished_at,last_success_at,message,login_url) \
             VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10) ON CONFLICT(owner_id,id) DO UPDATE SET \
             run=excluded.run,digest=excluded.digest,state=excluded.state,started_at=excluded.started_at, \
             finished_at=excluded.finished_at,message=excluded.message,login_url=excluded.login_url, \
             last_success_at=COALESCE(excluded.last_success_at,capsule_refreshes.last_success_at)",
        )
        .bind(self.db.owner.to_string())
        .bind(&approval.id)
        .bind(job.run.to_string())
        .bind(&job.digest)
        .bind(serde_json::to_value(outcome.state)?.as_str().context("state")?)
        .bind(job.started_at)
        .bind(finished)
        .bind(success)
        .bind(outcome.message)
        .bind(outcome.login_url.as_deref())
        .execute(&self.db.pool)
        .await?;
        Ok(())
    }
}

#[cfg(test)]
mod tests;
