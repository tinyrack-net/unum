//! Test-only stdio adapter for the Python browser and vault suites. No listener.
use anyhow::Result;
use browser_hub::{Services, Session};
use serde_json::{Value, from_value, json};
use std::{collections::HashMap, io::BufRead, sync::Arc};

use uuid::Uuid;
use vault::Vault;

struct Fixture {
    vault: Vault,
    browser: vault::BrowserVault,
    services: Arc<Services>,
    sessions: HashMap<Uuid, Session>,
}
impl Fixture {
    async fn call(&mut self, method: &str, path: &str, data: Value) -> Result<Value> {
        let parts = path.trim_matches('/').split('/').collect::<Vec<_>>();
        match (method, parts.as_slice()) {
            ("GET", ["secrets"]) => Ok(json!(self.vault.list().await?)),
            ("POST", ["secrets"]) => Ok(json!(self.vault.create(&from_value(data)?).await?)),
            ("GET", ["secrets", id]) => Ok(json!(self.vault.info(id.parse()?).await?)),
            ("DELETE", ["secrets", id]) => {
                self.vault.delete(id.parse()?).await?;
                Ok(Value::Null)
            }
            ("POST", ["proxy"]) => Ok(json!(self.vault.proxy(&from_value(data)?).await?)),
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
                self.sessions.insert(id, s);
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
    let services = Arc::new(Services::new(std::env::var("TEST_CDP").unwrap_or_default(), access.clone()));
    let mut fixture = Fixture { vault, browser: access, services, sessions: HashMap::new() };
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
