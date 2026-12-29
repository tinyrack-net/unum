//! Capsule source requests capabilities; only the owner can bind them.
use super::pods::Changed;
use crate::{UserScope, db::Db};
use anyhow::{Result, ensure};
use serde::Deserialize;
use sqlx::AnyConnection;
use std::collections::BTreeMap;
use unum_proto::{
    pods::{CapsuleAccess, CapsuleCredentialAccess},
    runtime::Grant,
    vault::SecretKind,
};

#[derive(Default, Deserialize)]
#[serde(default)]
struct Manifest {
    permissions: Requests,
    tools: BTreeMap<String, Tool>,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct Tool {
    calls: Vec<String>,
    fetch: Vec<Grant>,
    read: Vec<String>,
    write: Vec<String>,
}

#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
struct Requests {
    tools: Vec<String>,
    network: Vec<String>,
    credentials: BTreeMap<String, Credential>,
    environments: Vec<String>,
    profiles: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Credential {
    title: String,
    kind: String,
    origin: String,
}

fn name(s: &str) -> bool {
    (1..=128).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
}

fn kind(s: &str) -> Result<SecretKind> {
    match s {
        "login" => Ok(SecretKind::Login),
        "api_token" => Ok(SecretKind::ApiToken),
        _ => anyhow::bail!("unsupported credential kind"),
    }
}

fn origin(s: &str) -> bool {
    if let Some(address) = s.strip_prefix("tcp://") {
        let tls = format!("tls://{address}");
        return vault::credential_origin(SecretKind::Login, &tls).as_deref() == Some(&tls);
    }
    (s.starts_with("https://") || s.starts_with("tls://"))
        && vault::credential_origin(SecretKind::Login, s).as_deref() == Some(s)
}

fn discover(revision: i64, files: &str) -> Result<CapsuleAccess> {
    let files: BTreeMap<String, String> = serde_json::from_str(files)?;
    let manifest: Manifest =
        files.get("capsule.json").map(|raw| serde_json::from_str(raw)).transpose()?.unwrap_or_default();
    let mut req = manifest.permissions;
    for tool in manifest.tools.into_values() {
        req.tools.extend(tool.calls);
        if !tool.read.is_empty() {
            req.tools.push("file_read".into());
        }
        if !tool.write.is_empty() {
            req.tools.push("file_send".into());
        }
        for grant in tool.fetch {
            let url = reqwest::Url::parse(&grant.url)?;
            ensure!(
                url.scheme() == "https" && url.username().is_empty() && url.password().is_none(),
                "invalid fetch origin"
            );
            req.network.push(url.origin().ascii_serialization());
        }
    }
    let mut access = CapsuleAccess { revision, ..Default::default() };
    for (alias, Credential { title, kind: k, origin }) in req.credentials {
        ensure!(
            name(&alias)
                && !title.trim().is_empty()
                && title.len() <= 256
                && !title.chars().any(char::is_control),
            "invalid credential request"
        );
        ensure!(
            vault::credential_origin(kind(&k)?, &origin).as_deref() == Some(&origin),
            "invalid credential scope"
        );
        req.network.push(origin.clone());
        access.credentials.insert(alias, CapsuleCredentialAccess { title, kind: k, origin, id: None });
    }
    for tool in req.tools {
        ensure!(name(&tool), "invalid tool name");
        access.tools.insert(tool, "ask".into());
    }
    for target in req.network {
        ensure!(origin(&target), "invalid network origin");
        access.network.insert(target, "ask".into());
    }
    for (aliases, bindings) in
        [(req.environments, &mut access.environments), (req.profiles, &mut access.profiles)]
    {
        for alias in aliases {
            ensure!(name(&alias), "invalid alias");
            bindings.insert(alias, None);
        }
    }
    Ok(access)
}

// The manifest, not the saved settings, defines all keys and credential scopes.
fn apply(mut requests: CapsuleAccess, saved: &CapsuleAccess) -> CapsuleAccess {
    for (current, previous) in [(&mut requests.tools, &saved.tools), (&mut requests.network, &saved.network)]
    {
        for (key, decision) in current {
            if let Some(value) = previous.get(key).filter(|s| matches!(s.as_str(), "allow" | "ask" | "deny"))
            {
                decision.clone_from(value);
            }
        }
    }
    for (alias, credential) in &mut requests.credentials {
        if let Some(old) = saved.credentials.get(alias)
            && old.kind == credential.kind
            && old.origin == credential.origin
            && old.title == credential.title
        {
            credential.id = old.id;
        }
    }
    for (current, previous) in
        [(&mut requests.environments, &saved.environments), (&mut requests.profiles, &saved.profiles)]
    {
        for (alias, binding) in current {
            *binding = previous.get(alias).cloned().flatten();
        }
    }
    requests
}

pub(crate) fn key(id: &str) -> String {
    format!("capsule_access:{id}")
}

// One snapshot for the source and grants, including across delete/recreate.
async fn read(conn: &mut AnyConnection, owner: &str, id: &str) -> Result<(i64, String, Option<String>)> {
    let (epoch, source, files, raw): (String, i64, String, Option<String>) = sqlx::query_as(
        "SELECT p.epoch,p.revision,p.files,s.value FROM capsule_projects p
        LEFT JOIN settings s ON s.owner_id=p.owner_id AND s.key=$3 WHERE p.owner_id=$1 AND p.id=$2",
    )
    .bind(owner)
    .bind(id)
    .bind(key(id))
    .fetch_one(conn)
    .await?;
    // Opaque CAS token, exactly representable in JavaScript. The persisted
    // revision is the policy counter at the last owner write, never client input.
    let digest = super::script_digest(&serde_json::json!([epoch, source, raw]));
    Ok((i64::from_str_radix(&digest[..13], 16)?, files, raw))
}

pub(crate) async fn load_db(db: &Db, id: &str) -> Result<CapsuleAccess> {
    let mut conn = db.pool.acquire().await?;
    let (revision, files, saved) = read(&mut conn, &db.owner.to_string(), id).await?;
    let requests = discover(revision, &files)?;
    match saved {
        Some(raw) => Ok(apply(requests, &serde_json::from_str(&raw)?)),
        None => Ok(requests),
    }
}

pub(crate) async fn load(app: &UserScope, id: &str) -> Result<CapsuleAccess> {
    load_db(&app.store.db, id).await
}

async fn write(conn: &mut AnyConnection, owner: &str, id: &str, access: &CapsuleAccess) -> Result<()> {
    sqlx::query(
        "INSERT INTO settings(owner_id,key,value) VALUES($1,$2,$3)
        ON CONFLICT(owner_id,key) DO UPDATE SET value=excluded.value",
    )
    .bind(owner)
    .bind(key(id))
    .bind(serde_json::to_string(access)?)
    .execute(conn)
    .await?;
    Ok(())
}

/// Called under the capsule write lock. Removed requests must not regain consent
/// when restored later. A broken manifest can still be saved for repair.
pub(crate) async fn prune(conn: &mut AnyConnection, owner: &str, id: &str) -> Result<()> {
    let (_, files, saved) = read(conn, owner, id).await?;
    if let Some(raw) = saved {
        let old: CapsuleAccess = serde_json::from_str(&raw)?;
        let requests = discover(old.revision, &files).unwrap_or_default();
        let access = apply(requests, &old);
        write(conn, owner, id, &access).await?;
    }
    Ok(())
}

async fn validate_bindings(app: &UserScope, access: &CapsuleAccess) -> Result<()> {
    if access.credentials.values().any(|c| c.id.is_some()) {
        let secrets = app.vault.list().await.map_err(|_| anyhow::anyhow!("Vault unavailable"))?;
        for credential in access.credentials.values() {
            if let Some(id) = credential.id {
                let expected = kind(&credential.kind)?;
                ensure!(
                    secrets.iter().any(|s| s.id == id && s.kind == expected && s.origin == credential.origin),
                    "invalid credential binding"
                );
            }
        }
    }
    if access.environments.values().any(Option::is_some) {
        let envs = app.hub.all().await?;
        for name in access.environments.values().flatten() {
            ensure!(envs.iter().any(|e| &e.name == name), "unknown environment");
        }
    }
    if access.profiles.values().any(Option::is_some) {
        let profiles = app.browsers.profile_settings(&app.vault).await?;
        for id in access.profiles.values().flatten() {
            ensure!(profiles.iter().any(|p| &p.id.to_string() == id), "unknown profile");
        }
    }
    Ok(())
}

pub(crate) async fn save(app: &UserScope, id: &str, mut change: CapsuleAccess) -> Result<CapsuleAccess> {
    let db = &app.store.db;
    let owner = db.owner.to_string();
    validate_bindings(app, &change).await?;
    let mut tx = db.pool.begin().await?;
    // Same lock order as deletion: capsule, then global policy.
    let lock = sqlx::query("UPDATE capsule_projects SET title=title WHERE owner_id=$1 AND id=$2")
        .bind(&owner)
        .bind(id)
        .execute(&mut *tx)
        .await?;
    ensure!(lock.rows_affected() == 1, Changed);
    let (revision, files, _) = read(&mut tx, &owner, id).await?;
    ensure!(revision == change.revision, Changed);
    let requests = discover(revision, &files)?;
    ensure!(apply(requests, &change) == change, "invalid capsule access");
    change.revision = db.bump_policy(&mut tx).await?.try_into()?;
    write(&mut tx, &owner, id, &change).await?;
    change.revision = read(&mut tx, &owner, id).await?.0;
    tx.commit().await?;
    db.changed("policy");
    app.runtime.changed();
    Ok(change)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn only_manifest_requests_and_canonical_scopes() -> Result<()> {
        let parse = |manifest: serde_json::Value| {
            discover(1, &json!({"capsule.json":manifest.to_string()}).to_string())
        };
        let a = parse(json!({"permissions":{"tools":["env_exec"],"network":["tcp://mail.example:25"],
            "credentials":{"mail":{"title":"Mail","kind":"login","origin":"tls://mail.example:993"}},
            "environments":["work"],"profiles":["web"]},
            "tools":{"run":{"calls":["env_exec","env_list"],"read":["a"],"write":["b"],
            "fetch":[{"url":"https://api.example/path"}]}}}))?;
        assert_eq!(a.tools.len(), 4);
        assert!(a.tools.values().all(|v| v == "ask"));
        assert_eq!(a.network["https://api.example"], "ask");
        assert_eq!(a.network["tls://mail.example:993"], "ask");
        assert_eq!(a.credentials["mail"].id, None);
        assert_eq!(a.environments["work"], None);
        assert_eq!(a.profiles["web"], None);
        for bad in ["https://api.example/path", "https://user@api.example", "tls://host", "tcp://host:0", "*"]
        {
            assert!(parse(json!({"permissions":{"network":[bad]}})).is_err());
        }
        assert!(parse(json!({"permissions":{"credentials":{"mail":{"title":"Mail","kind":"login","origin":"https://mail.example","id":null}}}})).is_err());
        Ok(())
    }

    #[tokio::test]
    async fn owner_only_cas_and_pruning() -> Result<()> {
        let fixture = crate::test_app::TestApp::new().await?;
        let app = &fixture.app;
        let r = &app.runtime;
        r.create_automation("demo", "first").await?;
        let edit = |tools: &[&str]| json!({"capsule":"demo","path":"capsule.json","content":json!({"tools":{},"permissions":{"tools":tools,"profiles":["web"],"environments":["work"],"credentials":{"mail":{"title":"Mail","kind":"login","origin":"https://mail.example"}}}}).to_string()});
        r.manage("capsule_write", &edit(&["env_list"])).await?;
        let original = load(app, "demo").await?;
        let other = app.store.db.scoped(uuid::Uuid::new_v4());
        assert!(load_db(&other, "demo").await.is_err());
        let policy = app.store.policy().await?;
        let mut bad = original.clone();
        bad.tools.insert("env_list".into(), "yes".into());
        assert!(save(app, "demo", bad).await.is_err());
        let mut bad = original.clone();
        bad.tools.insert("env_exec".into(), "allow".into());
        assert!(save(app, "demo", bad).await.is_err());
        let mut bad = original.clone();
        bad.credentials.get_mut("mail").unwrap().id = Some(uuid::Uuid::new_v4());
        assert!(save(app, "demo", bad).await.is_err());
        let mut granted = original.clone();
        granted.tools.insert("env_list".into(), "allow".into());
        let saved = save(app, "demo", granted).await?;
        assert_ne!(original.revision, saved.revision);
        assert_eq!(saved, load(app, "demo").await?);
        assert_eq!(app.store.policy().await?.revision, policy.revision + 1);
        assert!(save(app, "demo", original).await.unwrap_err().is::<Changed>());
        r.manage("capsule_write", &edit(&["env_list", "env_exec"])).await?;
        let updated = load(app, "demo").await?;
        assert_eq!(updated.tools["env_list"], "allow");
        assert_eq!(updated.tools["env_exec"], "ask");
        assert!(save(app, "demo", saved).await.unwrap_err().is::<Changed>());
        r.manage("capsule_write", &edit(&[])).await?;
        r.manage("capsule_write", &edit(&["env_list"])).await?;
        assert_eq!(load(app, "demo").await?.tools["env_list"], "ask");
        r.remove_capsule("demo", false).await?;
        r.create_automation("demo", "second").await?;
        r.manage("capsule_write", &edit(&["env_list", "env_exec"])).await?;
        assert!(save(app, "demo", updated).await.unwrap_err().is::<Changed>());
        Ok(())
    }
}
