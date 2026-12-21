//! A minimal Chrome DevTools Protocol client: JSON-RPC over one WebSocket.
//!
//! Commands get an id and wait for the matching reply. Events are kept in a
//! broadcast channel for callers that wait on them (e.g. page loads). Used by
//! browser-hub to drive pages and by the vault to type a credential into a
//! page without the value passing through anyone else.

use std::{
    collections::HashMap,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

use anyhow::{Context, Result, anyhow, bail};
use futures::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::sync::{Mutex, broadcast, mpsc, oneshot};
use tokio_tungstenite::tungstenite::Message;

type Pending = Arc<Mutex<HashMap<u64, oneshot::Sender<Result<Value>>>>>;

#[derive(Clone)]
pub struct Cdp {
    tx: mpsc::UnboundedSender<String>,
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
        let (tx, mut rx) = mpsc::unbounded_channel::<String>();
        let pending: Pending = Arc::default();
        let (events, _) = broadcast::channel(1024);
        let writer = tokio::spawn(async move {
            while let Some(text) = rx.recv().await {
                if sink.send(Message::Text(text.into())).await.is_err() {
                    break;
                }
            }
            let _ = sink.close().await;
        });
        let p = pending.clone();
        let ev = events;
        let events = ev.downgrade();
        tokio::spawn(async move {
            while let Some(Ok(msg)) = stream.next().await {
                let Message::Text(text) = msg else { continue };
                let Ok(v) = serde_json::from_str::<Value>(&text) else { continue };
                if let Some(id) = v.get("id").and_then(Value::as_u64) {
                    if let Some(tx) = p.lock().await.remove(&id) {
                        let r = match v.get("error") {
                            Some(e) => Err(anyhow!(
                                "{}",
                                e.get("message").and_then(Value::as_str).unwrap_or("browser error")
                            )),
                            None => Ok(v.get("result").cloned().unwrap_or(Value::Null)),
                        };
                        let _ = tx.send(r);
                    }
                } else {
                    let _ = ev.send(v);
                }
            }
            writer.abort();
            // The socket closed: fail everything still waiting.
            for (_, tx) in p.lock().await.drain() {
                let _ = tx.send(Err(anyhow!("the browser connection closed")));
            }
        });
        Ok(Self { tx, pending, next: Arc::new(AtomicU64::new(1)), events })
    }

    pub async fn call(&self, method: &str, params: Value) -> Result<Value> {
        self.call_timeout(method, params, TIMEOUT).await
    }

    pub async fn call_timeout(&self, method: &str, params: Value, timeout: Duration) -> Result<Value> {
        self.send(None, method, params, timeout).await
    }
    /// Flattened child target on this page websocket (out-of-process iframe).
    pub async fn child_call(&self, session: &str, method: &str, params: Value) -> Result<Value> {
        self.send(Some(session), method, params, TIMEOUT).await
    }
    async fn send(
        &self,
        session: Option<&str>,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Result<Value> {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = oneshot::channel();
        self.pending.lock().await.insert(id, tx);
        let mut msg = json!({"id": id, "method": method, "params": params});
        if let Some(session) = session {
            msg["sessionId"] = json!(session);
        }
        if self.tx.send(msg.to_string()).is_err() {
            self.pending.lock().await.remove(&id);
            bail!("the browser connection closed");
        }
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(r)) => r.with_context(|| method.to_string()),
            Ok(Err(_)) => bail!("the browser connection closed"),
            Err(_) => {
                self.pending.lock().await.remove(&id);
                bail!("{method} timed out")
            }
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

/// One browser websocket owns exactly one incognito context. Chromium disposes it
/// on disconnect, including hub crashes and cancelled or failed session setup.
pub struct BrowserContext {
    browser: Cdp,
    id: String,
}

impl BrowserContext {
    pub async fn open(http: &str) -> Result<(Self, Cdp)> {
        Self::create(http, json!({"disposeOnDetach":true})).await
    }

    /// Additional context-wide defense for offline targets, including loopback
    /// and requests outside the page's Network domain. No DIRECT fallback.
    pub async fn open_offline(http: &str) -> Result<(Self, Cdp)> {
        Self::create(
            http,
            json!({
                "disposeOnDetach": true,
                "proxyServer": "http://127.0.0.1:0",
                "proxyBypassList": "<-loopback>"
            }),
        )
        .await
    }

    async fn create(http: &str, options: Value) -> Result<(Self, Cdp)> {
        let http = resolve(http).await?;
        let version: Value = reqwest::Client::builder()
            .no_proxy()
            .timeout(Duration::from_secs(5))
            .build()?
            .get(format!("{http}/json/version"))
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        let ws = version["webSocketDebuggerUrl"].as_str().context("no browser websocket")?;
        let browser = Cdp::connect(&fix_host(ws, &http)).await?;
        let result = browser.call("Target.createBrowserContext", options).await?;
        let id = result["browserContextId"].as_str().context("missing browser context")?.to_owned();
        browser.call("Browser.setDownloadBehavior", json!({"behavior":"deny","browserContextId":id})).await?;
        let target =
            browser.call("Target.createTarget", json!({"url":"about:blank","browserContextId":id})).await?;
        let page = target["targetId"].as_str().context("missing page target")?;
        let addr = http.trim_start_matches("http://");
        let cdp = Cdp::connect(&format!("ws://{addr}/devtools/page/{page}")).await?;
        Ok((Self { browser, id }, cdp))
    }

    pub async fn cookies(&self) -> Result<Value> {
        self.browser.call("Storage.getCookies", json!({"browserContextId":self.id})).await
    }

    pub async fn dispose(&self) -> Result<()> {
        self.browser.call("Target.disposeBrowserContext", json!({"browserContextId":self.id})).await?;
        Ok(())
    }
}

/// `http://name:port` -> `http://ip:port`.
async fn resolve(http: &str) -> Result<String> {
    let host = http.trim_start_matches("http://");
    let host = host.split('/').next().unwrap_or(host);
    let addr = tokio::net::lookup_host(host)
        .await
        .with_context(|| format!("resolve {host}"))?
        .next()
        .with_context(|| format!("resolve {host}"))?;
    Ok(format!("http://{addr}"))
}

/// Chromium reports `ws://localhost:9222/...`; reach it through the host the
/// HTTP endpoint was reached on.
fn fix_host(ws: &str, http: &str) -> String {
    let host = http.trim_start_matches("http://").trim_start_matches("https://");
    let host = host.split('/').next().unwrap_or(host);
    match ws.split_once("/devtools/") {
        Some((_, path)) => format!("ws://{host}/devtools/{path}"),
        None => ws.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rewrites_the_websocket_host() {
        assert_eq!(
            fix_host("ws://localhost:9222/devtools/page/AB", "http://unum-browser-1:9222"),
            "ws://unum-browser-1:9222/devtools/page/AB"
        );
    }
}
