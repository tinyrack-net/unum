//! Per-invocation sockets. Resolve aliases only in the host, before Vault's own scope check.
use super::{CodeHost, Turn, access, approve, check_turn, policy};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use unum_proto::{pods::CapsuleAccess, runtime::Fetch};
use vault::Sockets;

pub(super) fn status(a: &CapsuleAccess) -> Value {
    json!({
        "tools":a.tools,
        "network":a.network,
        "credentials":a.credentials.iter().filter(|(_,v)|v.id.is_some()).map(|(k,_)|k).collect::<Vec<_>>()
    })
}

pub(super) fn asks(decision: Option<&String>) -> Result<bool> {
    match decision.map(String::as_str) {
        Some("allow") => Ok(false),
        Some("ask") => Ok(true),
        _ => bail!("capsule permission not granted"),
    }
}

fn binding(a: &CapsuleAccess, alias: &str, origin: &str) -> Result<uuid::Uuid> {
    a.credentials
        .get(alias)
        .filter(|c| c.origin == origin)
        .and_then(|c| c.id)
        .context("credential not linked for this destination")
}

pub(super) fn authorize_fetch(a: &CapsuleAccess, f: &mut Fetch, alias: Option<&str>) -> Result<bool> {
    ensure!(f.credential.is_none(), "use a capsule credential alias");
    let url = reqwest::Url::parse(&f.url)?;
    ensure!(
        url.scheme() == "https" && url.username().is_empty() && url.password().is_none(),
        "HTTPS required"
    );
    let origin = url.origin().ascii_serialization();
    let ask = asks(a.network.get(&origin))?;
    if let Some(alias) = alias {
        f.credential = Some(binding(a, alias, &origin)?);
    }
    Ok(ask)
}

fn resolve(data: &mut Value, a: &CapsuleAccess, origin: &str) -> Result<()> {
    match data {
        Value::Object(o) => {
            for (k, v) in o {
                if k == "credential" {
                    *v = json!(binding(a, v.as_str().context("expected alias")?, origin)?);
                } else {
                    resolve(v, a, origin)?;
                }
            }
        }
        Value::Array(parts) => {
            for part in parts {
                resolve(part, a, origin)?;
            }
        }
        _ => {}
    }
    Ok(())
}

fn endpoint(sockets: &Sockets, args: &Value) -> Result<String> {
    if args["op"] == "connect" {
        let port = u16::try_from(args["port"].as_u64().context("missing port")?)?;
        let tls = vault::tls_origin(args["hostname"].as_str().context("missing hostname")?, port)?;
        return Ok(if args["tls"] == true { tls } else { tls.replacen("tls:", "tcp:", 1) });
    }
    let origin = sockets.endpoint(args["id"].as_u64().context("missing socket")?)?;
    Ok(if args["op"] == "startTls" { origin.replacen("tcp:", "tls:", 1) } else { origin })
}

pub(super) fn authorize(sockets: &Sockets, a: &CapsuleAccess, args: &mut Value) -> Result<bool> {
    let origin = endpoint(sockets, args)?;
    // A plaintext session and its TLS upgrade require separate explicit grants.
    let ask = asks(a.network.get(&origin))?;
    if let Some(data) = args.get_mut("data") {
        resolve(data, a, &origin)?;
    }
    Sockets::credentials(args)?;
    Ok(ask)
}

pub(super) struct ToolSockets<'a> {
    sockets: Sockets,
    stamp: &'a str,
}
impl<'a> ToolSockets<'a> {
    pub(super) fn new(stamp: &'a str) -> Self {
        Self { sockets: Default::default(), stamp }
    }
    pub(super) async fn call(
        &mut self,
        turn: &Turn<'_>,
        host: &CodeHost<'_>,
        policy: &policy::Policy,
        mut args: Value,
    ) -> Result<Value> {
        let id = host.capsule_stack().last().context("sockets require a capsule")?;
        let a = access::load(turn.server, id).await?;
        if authorize(&self.sockets, &a, &mut args)?
            && matches!(args["op"].as_str(), Some("connect" | "startTls"))
        {
            ensure!(!turn.conv.unattended() && turn.refresh.is_none(), "interactive approval required");
            approve(
                turn,
                "net",
                json!({"capsule":id,"origin":endpoint(&self.sockets,&args)?,"request":args}),
            )
            .await?;
        }
        check_turn(turn)?;
        let _guard = access::credential_use(turn.server).await;
        ensure!(&turn.current_policy().await? == policy, "Permissions changed; request the tool again");
        turn.runtime.check_capsule_stamp(id, self.stamp).await?;
        self.sockets.call(turn.vault, args).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use unum_proto::pods::CapsuleCredentialAccess;
    #[test]
    fn aliases_are_local_and_transport_specific() -> Result<()> {
        let mut access = CapsuleAccess::default();
        let tls = "tls://mail.example.com:993";
        let id = uuid::Uuid::new_v4();
        access.network.insert(tls.into(), "allow".into());
        access.credentials.insert(
            "inbox".into(),
            CapsuleCredentialAccess {
                title: "Mail".into(),
                kind: "login".into(),
                origin: tls.into(),
                id: Some(id),
            },
        );
        let mut packet = json!({"base64":[{"credential":"inbox","field":"password"}]});
        assert!(resolve(&mut packet, &access, "tcp://mail.example.com:993").is_err());
        resolve(&mut packet, &access, tls)?;
        assert_eq!(packet["base64"][0]["credential"], json!(id));
        assert!(resolve(&mut packet, &access, tls).is_err());
        let mut args = json!({"op":"connect","hostname":"mail.example.com","port":993,"tls":true});
        assert!(!authorize(&Sockets::default(), &access, &mut args)?);
        args["tls"] = json!(false);
        assert!(authorize(&Sockets::default(), &access, &mut args).is_err());
        assert!(!status(&access).to_string().contains(&id.to_string()));
        let mut f: Fetch = serde_json::from_value(json!({"url":"https://mail.example.com/"}))?;
        access.network.insert("https://mail.example.com".into(), "ask".into());
        assert!(authorize_fetch(&access, &mut f, None)?);
        assert!(authorize_fetch(&access, &mut f, Some("inbox")).is_err());
        f.credential = Some(id);
        assert!(authorize_fetch(&access, &mut f, None).is_err());
        Ok(())
    }
}
