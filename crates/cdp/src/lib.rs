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
    events: broadcast::Sender<Value>,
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
        tokio::spawn(async move {
            while let Some(text) = rx.recv().await {
                if sink.send(Message::Text(text.into())).await.is_err() {
                    break;
                }
            }
        });
        let p = pending.clone();
        let ev = events.clone();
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
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = oneshot::channel();
        self.pending.lock().await.insert(id, tx);
        let msg = json!({"id": id, "method": method, "params": params});
        self.tx.send(msg.to_string()).map_err(|_| anyhow!("the browser connection closed"))?;
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(r)) => r.with_context(|| method.to_string()),
            Ok(Err(_)) => bail!("the browser connection closed"),
            Err(_) => {
                self.pending.lock().await.remove(&id);
                bail!("{method} timed out")
            }
        }
    }

    pub fn events(&self) -> broadcast::Receiver<Value> {
        self.events.subscribe()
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

/// The CDP HTTP endpoint's first page target websocket, creating a page when
/// there is none. Chromium only accepts an IP or `localhost` as the Host of
/// its debugging endpoint, so a host name is resolved to its address first.
pub async fn page_ws(http: &str) -> Result<String> {
    let http = resolve(http).await?;
    let http = http.as_str();
    let client = reqwest_like::Client::new();
    let list: Value = client.get_json(&format!("{http}/json/list")).await?;
    if let Some(ws) = list
        .as_array()
        .into_iter()
        .flatten()
        .find(|t| t.get("type").and_then(Value::as_str) == Some("page"))
        .and_then(|t| t.get("webSocketDebuggerUrl").and_then(Value::as_str))
    {
        return Ok(fix_host(ws, http));
    }
    let t: Value = client.put_json(&format!("{http}/json/new?about:blank")).await?;
    let ws = t.get("webSocketDebuggerUrl").and_then(Value::as_str).context("no page target")?;
    Ok(fix_host(ws, http))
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

/// The CDP JSON endpoints.
mod reqwest_like {
    use std::time::Duration;

    use anyhow::{Context, Result, bail};
    use serde_json::Value;

    pub struct Client(reqwest::Client);

    impl Client {
        pub fn new() -> Self {
            Self(reqwest::Client::builder().timeout(Duration::from_secs(5)).build().expect("http client"))
        }

        async fn request(&self, method: reqwest::Method, url: &str) -> Result<Value> {
            let r = self.0.request(method, url).send().await.with_context(|| format!("connect {url}"))?;
            if !r.status().is_success() {
                bail!("{url}: {}", r.status());
            }
            r.json().await.context("bad JSON from the browser")
        }

        pub async fn get_json(&self, url: &str) -> Result<Value> {
            self.request(reqwest::Method::GET, url).await
        }

        pub async fn put_json(&self, url: &str) -> Result<Value> {
            self.request(reqwest::Method::PUT, url).await
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rewrites_the_websocket_host() {
        assert_eq!(
            fix_host("ws://localhost:9222/devtools/page/AB", "http://agent-browser-1:9222"),
            "ws://agent-browser-1:9222/devtools/page/AB"
        );
    }
}
