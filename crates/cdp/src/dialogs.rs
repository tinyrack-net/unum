//! Track modals on the page reader itself, in wire order before command
//! completions. The lossy general event queue must never carry private input.
use super::*;
use tokio::sync::watch;

#[derive(Default)]
pub struct DialogState {
    enabled: bool,
    revoked: bool,
    frame: String,
    pub url: String,
    pub loader: String,
    pub revision: u64,
    pub kind: String,
    pub origin: String,
    pub message: String,
    pub pending: bool,
    claimed: bool,
    pub main_frame: bool,
}

#[derive(Clone)]
pub struct Dialogs(watch::Sender<DialogState>);
impl Default for Dialogs {
    fn default() -> Self {
        Self(watch::Sender::new(DialogState::default()))
    }
}

#[derive(Clone)]
pub(super) struct Guard {
    dialogs: Dialogs,
    revision: u64,
    answer: bool,
}
impl Guard {
    pub(super) fn interrupted(&self, state: &DialogState) -> bool {
        self.revision != state.revision || (!self.answer && state.pending) || !state.enabled
    }
    pub(super) fn current(&self) -> bool {
        let state = self.dialogs.0.borrow();
        !self.interrupted(&state) && (!self.answer || state.pending)
    }
}
impl Dialogs {
    pub fn subscribe(&self) -> watch::Receiver<DialogState> {
        self.0.subscribe()
    }
    pub fn read(&self) -> watch::Ref<'_, DialogState> {
        self.0.borrow()
    }
    pub fn revoke(&self) {
        self.0.send_modify(|state| {
            state.enabled = false;
            state.revoked = true;
            state.close();
        });
    }
    pub(super) fn guard(&self, method: &str, answer: Option<u64>) -> Result<Option<Guard>> {
        if let Some(revision) = answer {
            // One consumption even on cancellation or transport failure.
            let mut claimed = false;
            self.0.send_if_modified(|s| {
                if s.enabled && s.pending && !s.claimed && revision == s.revision {
                    s.claimed = true;
                    claimed = true;
                }
                false
            });
            anyhow::ensure!(claimed, "stale browser dialog");
            return Ok(Some(Guard { dialogs: self.clone(), revision, answer: true }));
        }
        let s = self.read();
        anyhow::ensure!(!s.revoked, "browser closed");
        if !s.enabled
            || method.starts_with("Fetch.")
            || matches!(method, "Page.screencastFrameAck" | "Runtime.releaseObject")
        {
            return Ok(None);
        }
        anyhow::ensure!(!s.pending && method != "Page.handleJavaScriptDialog", "browser dialog pending");
        Ok(Some(Guard { dialogs: self.clone(), revision: s.revision, answer: false }))
    }
    pub(super) fn update(&self, event: &Value) -> bool {
        let method = event["method"].as_str().unwrap_or_default();
        let private = matches!(method, "Page.javascriptDialogOpening" | "Page.javascriptDialogClosed");
        if event.get("sessionId").is_some()
            || !private
                && !matches!(
                    method,
                    "Page.frameNavigated" | "Page.navigatedWithinDocument" | "Page.frameDetached"
                )
        {
            return private;
        }
        let p = &event["params"];
        self.0.send_if_modified(|s| {
            if !s.enabled {
                return false;
            }
            match method {
                "Page.frameNavigated" if p["frame"]["parentId"].is_null() => {
                    let f = &p["frame"];
                    s.frame = string(&f["id"]);
                    s.loader = string(&f["loaderId"]);
                    s.url = string(&f["url"]) + &string(&f["urlFragment"]);
                    s.close()
                }
                "Page.navigatedWithinDocument" if p["frameId"] == s.frame => {
                    s.url = string(&p["url"]);
                    s.close()
                }
                "Page.frameDetached" if p["frameId"] == s.frame => {
                    s.loader.clear();
                    s.url.clear();
                    s.close()
                }
                "Page.javascriptDialogOpening" => {
                    let kind = p["type"].as_str().unwrap_or_default();
                    if !matches!(kind, "alert" | "confirm" | "prompt" | "beforeunload") {
                        return s.close();
                    }
                    s.revision += 1;
                    s.pending = true;
                    s.claimed = false;
                    s.kind = kind.to_owned();
                    s.origin = reqwest::Url::parse(p["url"].as_str().unwrap_or_default())
                        .ok()
                        .filter(|u| matches!(u.scheme(), "http" | "https"))
                        .map(|u| u.origin().ascii_serialization())
                        .unwrap_or_default();
                    s.main_frame = p["frameId"].is_null() || p["frameId"] == s.frame;
                    s.message = p["message"].as_str().unwrap_or_default().chars().take(8192).collect();
                    true
                }
                "Page.javascriptDialogClosed" => s.close(),
                _ => false,
            }
        });
        private
    }
}
fn string(v: &Value) -> String {
    v.as_str().unwrap_or_default().to_owned()
}
impl DialogState {
    fn close(&mut self) -> bool {
        self.message.clear();
        std::mem::take(&mut self.pending)
    }
}
impl Cdp {
    /// Install on a dedicated fresh tab before enabling Page.
    pub fn track_dialogs(&self) -> Dialogs {
        self.dialogs.0.send_modify(|s| s.enabled = true);
        self.dialogs.clone()
    }
    pub async fn answer_dialog(&self, revision: u64, accept: bool, text: Option<&str>) -> Result<()> {
        let mut params = json!({"accept":accept});
        if let Some(text) = text {
            params["promptText"] = json!(text);
        }
        let mut events = self.dialogs.subscribe();
        tokio::time::timeout(Duration::from_secs(3), async {
            self.send(None, "Page.handleJavaScriptDialog", params, TIMEOUT, Some(revision)).await?;
            events.wait_for(|s| !s.pending || s.revision != revision).await?;
            Ok::<_, anyhow::Error>(())
        })
        .await
        .map_err(|_| anyhow!("browser dialog response uncertain"))?
        .map_err(|_| anyhow!("browser dialog response failed"))
    }
}
