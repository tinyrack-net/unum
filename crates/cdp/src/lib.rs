//! A minimal Chrome DevTools Protocol client: JSON-RPC over WebSocket or private page IPC.
//!
//! Commands get an id and wait for the matching reply. Events are kept in a
//! broadcast channel for callers that wait on them (e.g. page loads). Used by
//! browser-hub to drive pages and by the vault to type a credential into a
//! page without the value passing through anyone else.

use std::{
    collections::HashMap,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

use anyhow::{Context, Result, anyhow, bail};
use futures::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::sync::{broadcast, mpsc, oneshot};
use tokio_tungstenite::tungstenite::Message;

mod dialogs;
mod page_pipe;
use dialogs::Guard;
pub use dialogs::{DialogState, Dialogs};

struct Command {
    id: u64,
    text: String,
    guard: Option<Guard>,
}
impl Command {
    // Cancellation (including stream revocation) drops Waiting. Do not
    // dispatch a queued command after its caller or modal has gone away.
    fn current(&self, pending: &Pending) -> bool {
        self.guard.as_ref().is_none_or(|g| pending.lock().unwrap().contains_key(&self.id) && g.current())
    }
}

struct Request {
    session: Option<String>,
    reply: oneshot::Sender<Result<Value>>,
}
type Pending = Arc<Mutex<HashMap<u64, Request>>>;

// Cancelled calls must release their slots even if the peer never replies.
struct Waiting<'a>(&'a Pending, u64);
impl Drop for Waiting<'_> {
    fn drop(&mut self) {
        self.0.lock().unwrap().remove(&self.1);
    }
}

#[derive(Clone)]
enum Outbound {
    Socket(mpsc::UnboundedSender<Command>),
    Page(mpsc::Sender<Command>, tokio::task::AbortHandle),
}

fn dispatch(pending: &Pending, events: &broadcast::Sender<Value>, dialogs: &Dialogs, mut v: Value) {
    if let Some(id) = v.get("id").and_then(Value::as_u64) {
        let mut pending = pending.lock().unwrap();
        if let Some(request) = pending.get(&id)
            && request.session.as_deref() == v.get("sessionId").and_then(Value::as_str)
        {
            let tx = pending.remove(&id).unwrap().reply;
            drop(pending);
            let result = match v.get("error") {
                Some(e) => {
                    Err(anyhow!("{}", e.get("message").and_then(Value::as_str).unwrap_or("browser error")))
                }
                None => Ok(v["result"].take()),
            };
            let _ = tx.send(result);
        }
    } else if !dialogs.update(&v) {
        let _ = events.send(v);
    }
}

#[derive(Clone)]
pub struct Cdp {
    tx: Outbound,
    dialogs: Dialogs,
    pending: Pending,
    next: Arc<AtomicU64>,
    events: broadcast::WeakSender<Value>,
}

/// Default time a command may take.
pub const TIMEOUT: Duration = Duration::from_secs(30);

impl Cdp {
    /// Connects to a target's websocket (`ws://host:port/devtools/...`).
    pub async fn connect(ws_url: &str) -> Result<Self> {
        let (ws, _) = tokio::time::timeout(Duration::from_secs(10), tokio_tungstenite::connect_async(ws_url))
            .await
            .context("connect to the browser timed out")?
            .context("connect to the browser")?;
        let (mut sink, mut stream) = ws.split();
        let (tx, mut rx) = mpsc::unbounded_channel::<Command>();
        let pending: Pending = Arc::default();
        let (events, _) = broadcast::channel(1024);
        let queue = pending.clone();
        let writer = tokio::spawn(async move {
            while let Some(cmd) = rx.recv().await {
                if !cmd.current(&queue) {
                    continue;
                }
                let text = cmd.text;
                if sink.send(Message::Text(text.into())).await.is_err() {
                    break;
                }
            }
            let _ = sink.close().await;
        });
        let p = pending.clone();
        let dialogs = Dialogs::default();
        let tracker = dialogs.clone();
        let ev = events;
        let events = ev.downgrade();
        tokio::spawn(async move {
            while let Some(Ok(msg)) = stream.next().await {
                let Message::Text(text) = msg else { continue };
                let Ok(v) = serde_json::from_str::<Value>(&text) else { continue };
                dispatch(&p, &ev, &tracker, v);
            }
            writer.abort();
            // The socket closed: fail everything still waiting.
            for (_, tx) in p.lock().unwrap().drain() {
                let _ = tx.reply.send(Err(anyhow!("the browser connection closed")));
            }
        });
        Ok(Self { dialogs, tx: Outbound::Socket(tx), pending, next: Arc::new(AtomicU64::new(1)), events })
    }

    pub async fn call(&self, method: &str, params: Value) -> Result<Value> {
        self.call_timeout(method, params, TIMEOUT).await
    }

    pub async fn call_timeout(&self, method: &str, params: Value, timeout: Duration) -> Result<Value> {
        self.send(None, method, params, timeout, None).await
    }
    /// Flattened child target on this page websocket (out-of-process iframe).
    pub async fn child_call(&self, session: &str, method: &str, params: Value) -> Result<Value> {
        self.send(Some(session), method, params, TIMEOUT, None).await
    }
    async fn send(
        &self,
        session: Option<&str>,
        method: &str,
        params: Value,
        timeout: Duration,
        answer: Option<u64>,
    ) -> Result<Value> {
        let guard = self.dialogs.guard(method, answer)?;
        let mut changed = self.dialogs.subscribe();
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = oneshot::channel();
        self.pending.lock().unwrap().insert(id, Request { session: session.map(str::to_owned), reply: tx });
        let _waiting = Waiting(&self.pending, id);
        let mut msg = json!({"id": id, "method": method, "params": params});
        if let Some(session) = session {
            msg["sessionId"] = json!(session);
        }
        let text = msg.to_string();
        let cmd = Command { id, text, guard: guard.clone() };
        match &self.tx {
            Outbound::Socket(tx) => tx.send(cmd).map_err(|_| anyhow!("the browser connection closed"))?,
            Outbound::Page(tx, _) => {
                anyhow::ensure!(cmd.text.len() < page_pipe::LIMIT, "oversized page command");
                tx.try_send(cmd).map_err(|e| anyhow!("cannot send page command: {e}"))?;
            }
        }
        tokio::select! {
            biased;
            _ = changed.wait_for(|d| guard.as_ref().is_some_and(|g| g.interrupted(d))), if guard.is_some() => bail!("browser dialog interrupted the operation"),
            r = rx => r.context("the browser connection closed")?.with_context(|| method.to_string()),
            _ = self.closed() => bail!("the browser connection closed"),
            _ = tokio::time::sleep(timeout) => {
                // A hung native host must not keep processing queued commands.
                if let Outbound::Page(_, task) = &self.tx { task.abort(); }
                bail!("{method} timed out")
            }
        }
    }

    pub async fn closed(&self) {
        match &self.tx {
            Outbound::Socket(tx) => tx.closed().await,
            Outbound::Page(tx, _) => tx.closed().await,
        }
    }

    pub fn disconnected(&self) -> bool {
        self.events.upgrade().is_none()
    }

    pub fn events(&self) -> broadcast::Receiver<Value> {
        self.events.upgrade().map(|s| s.subscribe()).unwrap_or_else(|| broadcast::channel(1).1)
    }

    /// Evaluates an expression and returns its JSON value.
    pub async fn eval(&self, expression: &str) -> Result<Value> {
        let r = self
            .call(
                "Runtime.evaluate",
                json!({"expression": expression, "returnByValue": true, "awaitPromise": true}),
            )
            .await?;
        if let Some(ex) = r.get("exceptionDetails") {
            let msg = ex.pointer("/exception/description").and_then(Value::as_str).unwrap_or("script error");
            bail!("{}", msg.lines().next().unwrap_or(msg));
        }
        Ok(r.pointer("/result/value").cloned().unwrap_or(Value::Null))
    }
}

enum ContextKind {
    Chrome(String),
    Page(page_pipe::Pipe),
}

/// One disposable context. Disconnect also disposes cancelled or failed setup.
pub struct BrowserContext {
    browser: Cdp,
    kind: ContextKind,
}

impl BrowserContext {
    pub async fn open(http: &str) -> Result<(Self, Cdp)> {
        Self::create(http, "about:blank", json!({"disposeOnDetach":true})).await
    }

    /// Additional context-wide defense for offline targets, including loopback
    /// and requests outside the page's Network domain. No DIRECT fallback.
    pub async fn open_offline(http: &str) -> Result<(Self, Cdp)> {
        // Give sandboxed srcdoc a committed parent site, not Chrome's initial
        // site-less blank target. No network or shared origin is required.
        Self::create(
            http,
            "data:text/html,%3Cbody%3E",
            json!({
                "disposeOnDetach": true,
                "proxyServer": "http://127.0.0.1:0",
                "proxyBypassList": "<-loopback>"
            }),
        )
        .await
    }

    async fn create(http: &str, url: &str, options: Value) -> Result<(Self, Cdp)> {
        let http = resolve(http).await?;
        let version: Value = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(5))
            .build()?
            .get(format!("{http}/json/version"))
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        let ws = version["webSocketDebuggerUrl"].as_str().context("no browser websocket")?;
        let browser = Cdp::connect(&fix_host(ws, &http)?).await?;
        let result = browser.call("Target.createBrowserContext", options).await?;
        let id = result["browserContextId"].as_str().context("missing browser context")?.to_owned();
        browser.call("Browser.setDownloadBehavior", json!({"behavior":"deny","browserContextId":id})).await?;
        let target = browser.call("Target.createTarget", json!({"url":url,"browserContextId":id})).await?;
        let page = target["targetId"].as_str().context("missing page target")?;
        let addr = http.trim_start_matches("http://");
        let cdp = Cdp::connect(&format!("ws://{addr}/devtools/page/{page}")).await?;
        Ok((Self { browser, kind: ContextKind::Chrome(id) }, cdp))
    }

    pub async fn cookies(&self) -> Result<Value> {
        let params = match &self.kind {
            ContextKind::Chrome(id) => json!({"browserContextId":id}),
            ContextKind::Page(_) => json!({}),
        };
        let cookies = self.browser.call("Storage.getCookies", params).await?;
        // Some CEF versions return the empty default jar for a page target,
        // even after Network.setCookies populated its off-the-record context.
        // Only this dedicated one-page host can use the page partition fallback.
        if matches!(self.kind, ContextKind::Page(_))
            && cookies["cookies"].as_array().is_some_and(Vec::is_empty)
        {
            return self.browser.call("Network.getAllCookies", json!({})).await;
        }
        Ok(cookies)
    }

    pub async fn dispose(&self) -> Result<()> {
        match &self.kind {
            ContextKind::Chrome(id) => {
                self.browser.call("Target.disposeBrowserContext", json!({"browserContextId":id})).await?;
            }
            ContextKind::Page(pipe) => {
                pipe.0.abort();
                self.browser.closed().await;
            }
        }
        Ok(())
    }
}

/// Only dedicated HTTP origins. Never accept credentials in the address.
pub fn valid_endpoint(raw: &str) -> bool {
    let Some(authority) = raw.strip_prefix("http://") else { return false };
    let authority = authority.strip_suffix('/').unwrap_or(authority);
    if authority.contains(['/', '@', '?', '#', '\\'])
        || raw.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return false;
    }
    reqwest::Url::parse(raw).is_ok_and(|u| u.host().is_some())
        && authority.rsplit_once(':').is_some_and(|(_, p)| p.parse::<u16>().is_ok_and(|n| n > 0))
}

async fn resolve(http: &str) -> Result<String> {
    anyhow::ensure!(valid_endpoint(http), "invalid CDP HTTP origin");
    let url = reqwest::Url::parse(http)?;
    let host = url.host_str().context("missing CDP host")?.trim_matches(['[', ']']);
    let port = url.port_or_known_default().context("missing port")?;
    let addr = tokio::net::lookup_host((host, port)).await?.next().context("resolve CDP host")?;
    Ok(format!("http://{addr}"))
}

// Chrome may advertise localhost; never follow a different discovery authority.
fn fix_host(ws: &str, http: &str) -> Result<String> {
    let url = reqwest::Url::parse(ws)?;
    anyhow::ensure!(
        url.scheme() == "ws"
            && url.path().starts_with("/devtools/browser/")
            && url.query().is_none()
            && url.fragment().is_none(),
        "unexpected browser websocket path"
    );
    Ok(format!("ws://{}{}", http.strip_prefix("http://").context("missing HTTP scheme")?, url.path()))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn discovery_stays_on_configured_endpoint() {
        let origin = "http://browser:9222";
        assert_eq!(
            fix_host("ws://localhost:9222/devtools/browser/AB", origin).unwrap(),
            "ws://browser:9222/devtools/browser/AB"
        );
        assert!(fix_host("ws://other:9222/unknown", origin).is_err());
        for valid in [origin, "http://127.0.0.1:80/", "http://[::1]:9222"] {
            assert!(valid_endpoint(valid));
        }
        for invalid in [
            "http://host:0",
            "http://user@host:9222",
            "http://host",
            "https://host:9222",
            "http://host:9222/a",
            "http://host:9222?key=a",
        ] {
            assert!(!valid_endpoint(invalid));
        }
    }
}
