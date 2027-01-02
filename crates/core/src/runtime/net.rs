//! Per-invocation sockets. Resolve aliases only in the host, before Vault's own scope check.
use super::{CodeHost, Turn, access, approve_origin, check_turn, policy};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use unum_proto::{capsules::CapsuleAccess, runtime::Fetch};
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
        .filter(|c| c.bound_origins.iter().any(|allowed| allowed == origin))
        .and_then(|c| c.id)
        .context("credential not linked for this destination")
}

// Manifest grants, authorization and the backend GET transport use the same URL semantics.
pub(super) fn fetch_url(raw: &str) -> Result<reqwest::Url> {
    ensure!(
        !raw.contains('\\') && !raw.chars().any(char::is_control) && raw.trim() == raw,
        "invalid capsule fetch URL"
    );
    let url = reqwest::Url::parse(raw).context("invalid capsule fetch URL")?;
    ensure!(matches!(url.scheme(), "http" | "https"), "capsule fetch requires HTTP or HTTPS");
    let authority = raw
        .split_once("://")
        .and_then(|(_, rest)| rest.split(['/', '?', '#']).next())
        .filter(|a| !a.is_empty())
        .context("capsule fetch requires a host")?;
    ensure!(url.host_str().is_some_and(|h| !h.contains('*')), "capsule fetch requires an exact host");
    ensure!(
        !authority.contains('@') && url.username().is_empty() && url.password().is_none(),
        "capsule fetch URL must not contain credentials"
    );
    ensure!(url.fragment().is_none(), "capsule fetch URL must not contain a fragment");
    Ok(url)
}

pub(super) fn authorize_fetch(a: &CapsuleAccess, f: &mut Fetch) -> Result<bool> {
    ensure!(f.credentials.is_empty(), "use a capsule credential alias");
    let url = fetch_url(&f.url)?;
    ensure!(!f.uses_secrets() || url.scheme() == "https", "capsule credential fetch requires HTTPS");
    let origin = url.origin().ascii_serialization();
    let ask = asks(a.network.get(&origin))?;
    f.credentials = f
        .aliases()
        .into_iter()
        .map(|name| {
            let id = binding(a, &name, &origin)?;
            Ok((name, id))
        })
        .collect::<Result<_>>()?;
    Ok(ask)
}

fn resolve(data: &mut Value, a: &CapsuleAccess, origin: &str) -> Result<()> {
    match data {
        Value::Object(o) => {
            for (k, v) in o {
                if k == "credential" {
                    ensure!(origin.starts_with("tls://"), "credentials require TLS");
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

pub(super) fn endpoint(sockets: &Sockets, args: &Value) -> Result<String> {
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
        host: &mut CodeHost<'_>,
        policy: &policy::Policy,
        mut args: Value,
    ) -> Result<Value> {
        let id = host.capsule_stack().last().context("sockets require a capsule")?.clone();
        let a = access::load(turn.server, &id).await?;
        if authorize(&self.sockets, &access::effective(a.clone(), policy), &mut args)?
            && matches!(args["op"].as_str(), Some("connect" | "startTls"))
        {
            ensure!(!turn.conv.unattended() && turn.refresh.is_none(), "interactive approval required");
            let origin = endpoint(&self.sockets, &args)?;
            approve_origin(
                turn,
                host,
                policy,
                &a,
                &origin,
                args["op"].as_str().context("missing operation")?,
            )
            .await?;
        }
        check_turn(turn)?;
        let guard = access::credential_use(turn.server).await;
        ensure!(
            &guard.validate(turn.current_policy()).await? == policy,
            "Permissions changed; request the tool again"
        );
        turn.runtime.check_capsule_stamp(&id, self.stamp).await?;
        let approved = endpoint(&self.sockets, &args)?;
        self.sockets.call_authorized(turn.vault, args, &approved).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use unum_proto::capsules::CapsuleCredentialAccess;
    #[test]
    fn fetch_permission_is_exact_and_credentials_stay_on_https() -> Result<()> {
        let mut a = CapsuleAccess::default();
        let mut f: Fetch = serde_json::from_value(json!({"url":"http://localhost:8080/data"}))?;
        a.network.insert("http://localhost:8080".into(), "ask".into());
        assert!(authorize_fetch(&a, &mut f)?);
        f.sign = Some("mail".into());
        assert!(authorize_fetch(&a, &mut f).unwrap_err().to_string().contains("HTTPS"));
        assert!(f.credentials.is_empty());
        f.sign = None;
        a.network.insert("http://localhost:8080".into(), "allow".into());
        assert!(!authorize_fetch(&a, &mut f)?);
        a.network.insert("http://localhost:8081".into(), "deny".into());
        for raw in
            ["https://localhost:8080", "http://localhost:8081", "http://localhost", "http://other:8080"]
        {
            f.url = raw.into();
            assert!(authorize_fetch(&a, &mut f).is_err());
        }
        for raw in [
            "ftp://host/",
            "http://@host/",
            "http://user:pw@host/",
            "http://host/#frag",
            "http://*.local",
            "http://host:65536",
        ] {
            assert!(fetch_url(raw).is_err(), "{raw}");
        }
        Ok(())
    }

    #[test]
    fn explicit_fetch_capsule_bindings() -> Result<()> {
        let mut access = CapsuleAccess::default();
        let origin = "https://service.example";
        let id = uuid::Uuid::new_v4();
        access.network.insert(origin.into(), "ask".into());
        access.credentials.insert(
            "api".into(),
            CapsuleCredentialAccess {
                title: "Service".into(),
                kind: "api_token".into(),
                origins: vec!["https://service.example:444".into()],
                fields: vec![],
                bound_origins: vec![origin.into()],
                id: Some(id),
            },
        );
        let mut f: Fetch = serde_json::from_value(
            json!({"url":origin,"sign":"api","secret_body":{"ref":"other","field":"token"}}),
        )?;
        assert!(authorize_fetch(&access, &mut f).is_err());
        f.secret_body = None;
        assert!(authorize_fetch(&access, &mut f)?);
        assert_eq!(f.credentials["api"], id);
        assert!(authorize_fetch(&access, &mut f).is_err());
        f.credentials.clear();
        access.network.insert(origin.into(), "deny".into());
        assert!(authorize_fetch(&access, &mut f).is_err());
        access.network.insert(origin.into(), "allow".into());
        access.credentials.get_mut("api").unwrap().bound_origins.clear();
        assert!(authorize_fetch(&access, &mut f).is_err());
        access.credentials.get_mut("api").unwrap().bound_origins.push(origin.into());
        for url in ["https://service.example:444", "http://service.example"] {
            access.network.insert(url.into(), "allow".into());
            f.url = url.into();
            assert!(authorize_fetch(&access, &mut f).is_err());
        }
        Ok(())
    }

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
                origins: vec![],
                fields: vec![],
                bound_origins: vec![tls.into()],
                id: Some(id),
            },
        );
        let mut packet = json!({"base64":[{"credential":"inbox","field":"password"}]});
        assert!(resolve(&mut packet, &access, "tcp://mail.example.com:993").is_err());
        assert!(resolve(&mut packet, &access, "tls://mail.example.com:995").is_err());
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
        assert!(authorize_fetch(&access, &mut f)?);
        f.secret_body = Some(json!({"ref":"inbox","field":"password"}));
        assert!(authorize_fetch(&access, &mut f).is_err());
        f.credentials.insert("inbox".into(), id);
        assert!(authorize_fetch(&access, &mut f).is_err());
        Ok(())
    }
}
