//! Test-only stdio adapter for the Python browser and vault suites. Optional loopback-only test sinks.
use anyhow::{Context, Result};
use browser_hub::{Services, Session};
use serde_json::{Value, from_value, json};
use std::{collections::HashMap, io::BufRead, sync::Arc, time::Duration};

use tokio::sync::mpsc;
use uuid::Uuid;
use vault::Vault;

const PROFILE: Uuid = Uuid::from_u128(1);

struct Stream {
    input: Option<mpsc::Sender<Vec<u8>>>,
    output: mpsc::Receiver<Vec<u8>>,
    task: tokio::task::JoinHandle<Result<bool>>,
}

// Test-only HTTP receivers must share the module's loopback namespace. Never
// return header contents: the test needs only paths and an exact-match bit.
type Receipts = Arc<std::sync::Mutex<Vec<(String, bool)>>>;
async fn receiver(expected: String, redirect: Option<String>, receipts: Receipts) -> Result<String> {
    use axum::{
        Router,
        http::{HeaderMap, StatusCode, Uri},
        response::{IntoResponse, Redirect},
    };
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let origin = format!("http://{}", listener.local_addr()?);
    let app = Router::new().fallback(move |uri: Uri, headers: HeaderMap| {
        let mut values = headers.get_all("authorization").iter();
        let matches =
            values.next().is_some_and(|v| v.as_bytes() == expected.as_bytes()) && values.next().is_none();
        receipts.lock().unwrap().push((uri.path().to_owned(), matches));
        let next = redirect.clone();
        async move {
            if let Some(target) = next
                && uri.path() == "/redirect"
            {
                let mut response = Redirect::temporary(&target).into_response();
                *response.status_mut() = StatusCode::FOUND;
                return response;
            }
            StatusCode::OK.into_response()
        }
    });
    tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });
    Ok(origin)
}

struct Fixture {
    receipts: [Receipts; 2],
    vault: Vault,
    browser: vault::BrowserVault,
    services: Arc<Services>,
    sessions: HashMap<Uuid, Arc<Session>>,
    streams: HashMap<Uuid, Stream>,
}
impl Fixture {
    async fn call(&mut self, method: &str, path: &str, data: Value) -> Result<Value> {
        let parts = path.trim_matches('/').split('/').collect::<Vec<_>>();
        match (method, parts.as_slice()) {
            ("POST", ["receivers"]) => {
                let expected =
                    format!("Bearer {}", data["token"].as_str().context("missing synthetic token")?);
                let other = receiver(expected.clone(), None, self.receipts[1].clone()).await?;
                let origin =
                    receiver(expected, Some(format!("{other}/sink")), self.receipts[0].clone()).await?;
                Ok(json!([origin, other]))
            }
            ("GET", ["receivers"]) => Ok(json!(self.receipts.each_ref().map(|r| r.lock().unwrap().clone()))),
            ("GET", ["secrets"]) => Ok(json!(self.vault.list().await?)),
            ("POST", ["connections"]) => {
                let target = data["endpoint"].as_str().context("missing fixture endpoint")?;
                let id = self
                    .vault
                    .proxy_client()
                    .create_connection_draft(&from_value(data["entry"].clone())?, target)
                    .await?;
                self.vault.promote_draft(id, "Fixture").await?;
                Ok(json!(self.vault.info(id).await?))
            }
            ("POST", ["logins"]) => {
                let site = data["site"].as_str().context("missing fixture site")?;
                let info = self
                    .vault
                    .browser_logins()
                    .create_login(&from_value(data["entry"].clone())?, site)
                    .await?;
                // The app links a login to a profile after approval.
                let mut profiles = self.browser.profiles().await?;
                profiles.entry(PROFILE).or_default().logins.push(info.id);
                self.browser.save_profiles(&profiles).await?;
                Ok(json!(info))
            }
            ("GET", ["secrets", id]) => Ok(json!(self.vault.info(id.parse()?).await?)),
            ("DELETE", ["secrets", id]) => {
                self.vault.delete(id.parse()?).await?;
                Ok(Value::Null)
            }
            ("POST", ["proxy"]) => Ok(json!(self.vault.proxy_client().proxy(&from_value(data)?).await?)),
            ("POST", ["browser", "reset"]) => {
                for (_, session) in self.sessions.drain() {
                    session.discard().await;
                }
                self.browser.reset().await?;
                Ok(Value::Null)
            }
            ("POST", ["sessions"]) => {
                let s = Session::open(self.services.clone()).await?;
                let id = s.id;
                self.sessions.insert(id, Arc::new(s));
                Ok(json!({"id":id}))
            }
            ("DELETE", ["sessions", id]) => {
                if let Some(s) = self.sessions.remove(&id.parse::<Uuid>()?) {
                    s.close().await;
                }
                Ok(Value::Null)
            }
            (_, ["sessions", id, op @ ..]) => {
                let s = self
                    .sessions
                    .get(&id.parse::<Uuid>()?)
                    .ok_or_else(|| anyhow::anyhow!("browser closed"))?;
                Ok(match op {
                    ["act"] => json!(s.act(from_value(data)?).await?),
                    ["fill"] => json!(
                        s.fill_secret(
                            from_value(data["ref"].clone())?,
                            from_value(data["secret"].clone())?,
                            from_value(data["field"].clone())?
                        )
                        .await?
                    ),
                    ["code"] => {
                        json!(s.code_challenge(&from_value::<Vec<u32>>(data["refs"].clone())?).await?)
                    }
                    ["enter_code"] => {
                        json!(s.enter_code(&from_value::<Vec<u8>>(data["sealed_code"].clone())?).await?)
                    }
                    ["screenshot"] => json!(s.screenshot().await?),
                    ["handoff"] => json!(s.handoff().await?),
                    // Send sealed messages, then collect replies until the page is quiet.
                    ["stream", device] => {
                        let key: Uuid = data["stream"].as_str().unwrap_or_default().parse()?;
                        let stream = self.streams.entry(key).or_insert_with(|| {
                            let (input, commands) = mpsc::channel(256);
                            let (out, output) = mpsc::channel(4);
                            let (s, device) = (s.clone(), device.parse().unwrap());
                            let task = tokio::spawn(async move { s.stream(device, commands, out).await });
                            Stream { input: Some(input), output, task }
                        });
                        for message in from_value::<Vec<Vec<u8>>>(data["send"].clone())? {
                            if let Some(input) = &stream.input {
                                let _ = input.send(message).await;
                            }
                        }
                        if data["close"] == true {
                            stream.input = None;
                        }
                        let wait = Duration::from_millis(data["wait"].as_u64().unwrap_or(400));
                        let mut got = vec![];
                        while let Ok(message) = tokio::time::timeout(wait, stream.output.recv()).await {
                            let Some(message) = message else {
                                // The stream closed its output; let it finish its cleanup.
                                let _ = tokio::time::timeout(Duration::from_secs(5), async {
                                    while !stream.task.is_finished() {
                                        tokio::time::sleep(Duration::from_millis(5)).await;
                                    }
                                })
                                .await;
                                break;
                            };
                            got.push(message);
                            if got.len() >= 40 {
                                break;
                            }
                        }
                        let end = if stream.task.is_finished() {
                            let stream = self.streams.remove(&key).unwrap();
                            match stream.task.await? {
                                Ok(returned) => json!({"returned":returned}),
                                Err(e) => json!({"error":e.to_string()}),
                            }
                        } else {
                            Value::Null
                        };
                        json!({"messages":got,"end":end})
                    }
                    ["viewer", device] => json!(s.viewer(device.parse()?, from_value(data)?).await?),
                    _ => anyhow::bail!("unknown session operation"),
                })
            }
            _ => anyhow::bail!("unknown operation"),
        }
    }
}
#[tokio::main]
async fn main() -> Result<()> {
    let (vault, access) = Vault::open(std::env::args_os().nth(1).unwrap().into(), None, None).await?;
    let access = access.profile(PROFILE);
    let services = Arc::new(Services::new(std::env::var("TEST_CDP").unwrap_or_default(), access.clone()));
    let mut fixture = Fixture {
        receipts: Default::default(),
        vault,
        browser: access,
        services,
        sessions: HashMap::new(),
        streams: HashMap::new(),
    };
    for line in std::io::stdin().lock().lines() {
        let (method, path, data): (String, String, Value) = serde_json::from_str(&line?)?;
        let result = match fixture.call(&method, &path, data).await {
            Ok(v) => json!([200, v]),
            Err(e) => {
                json!([e.downcast_ref::<vault::ApiError>().map_or(400,|e|e.0.as_u16()),{"error":e.to_string()}])
            }
        };
        println!("{result}");
    }
    Ok(())
}
