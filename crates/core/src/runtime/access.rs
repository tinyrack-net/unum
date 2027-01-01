//! Capsule source requests capabilities; only the owner can bind them.
mod accounts;
use super::pods::Changed;
use crate::{UserScope, db::Db};
pub(crate) use accounts::begin_credential_edit;
pub(super) use accounts::{clear, scope as account_scope};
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
pub(super) struct Requests {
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
    #[serde(default)]
    origins: Vec<String>,
    #[serde(default)]
    fields: Vec<String>,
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
    if s.starts_with("tls://") {
        return vault::credential_origin(SecretKind::Login, s).as_deref() == Some(s);
    }
    super::net::fetch_url(s).is_ok_and(|url| url.origin().ascii_serialization() == s)
}

fn secure_origin(kind: SecretKind, raw: &str) -> bool {
    (raw.starts_with("https://") || raw.starts_with("tls://"))
        && origin(raw)
        && vault::credential_origin(kind, raw).as_deref() == Some(raw)
}

fn discover(revision: i64, source_revision: i64, files: &str) -> Result<CapsuleAccess> {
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
            let url = super::net::fetch_url(&grant.url)?;
            req.network.push(url.origin().ascii_serialization());
        }
    }
    let mut access = CapsuleAccess { revision, source_revision, ..Default::default() };
    for (alias, Credential { title, kind: k, origins, fields }) in req.credentials {
        ensure!(
            name(&alias)
                && !title.trim().is_empty()
                && title.len() <= 256
                && !title.chars().any(char::is_control),
            "invalid credential request"
        );
        let expected = kind(&k)?;
        ensure!(
            origins.iter().all(|o| vault::credential_origin(expected, o).as_deref() == Some(o)),
            "invalid credential suggestion"
        );
        ensure!(fields.iter().all(|field| name(field)), "invalid credential field");
        access.credentials.insert(
            alias,
            CapsuleCredentialAccess { title, kind: k, origins, fields, bound_origins: vec![], id: None },
        );
    }
    for tool in req.tools {
        ensure!(name(&tool), "invalid tool name");
        // Do not offer a switch for capabilities a capsule cannot receive.
        if crate::host_features::capsule_callable(&tool) {
            access.tools.insert(tool, "inherit".into());
        }
    }
    for target in req.network {
        ensure!(origin(&target), "invalid network origin");
        access.network.insert(target, "inherit".into());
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

// Source controls descriptions, never binding IDs or standing destinations.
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
            && old.id.is_some()
        {
            credential.id = old.id;
            credential.bound_origins =
                old.bound_origins.iter().filter(|o| requests.network.contains_key(*o)).cloned().collect();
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

/// Owner-facing access stays sparse in storage and explicit on the wire. This
/// projection is execution-only. A caller's private grants never follow it.
pub(crate) fn scoped_policy(base: &crate::policy::Policy, a: &CapsuleAccess) -> crate::policy::Policy {
    use crate::policy::{self, Decision};
    let mut p = base.clone();
    p.agent_overrides.clear();
    p.parent_guards.clear();
    // Let ordinary dispatch resolve Smart with the real args and MCP route.
    // Never mask service-specific rules or grant browser effects implicitly.
    for (name, value) in &a.tools {
        if value == "allow"
            && !name.starts_with("mcp__")
            && !name.starts_with("capsule__")
            && crate::host_features::capsule_callable(name)
            && policy::rule(&p, name).is_none()
        {
            p.agent_overrides.insert(name.clone(), Decision::Auto);
        }
    }
    p
}

/// Only project decisions for declared keys. Dispatch still validates aliases,
/// feature availability, arguments, exact services and the current revision.
pub(super) fn effective(mut a: CapsuleAccess, p: &crate::policy::Policy) -> CapsuleAccess {
    use crate::policy::{self, Decision};
    let p = scoped_policy(p, &a);
    let resolve = |value: &mut String, name: &str, network: bool| {
        let d = policy::decide(&p, name, None, false, &serde_json::Value::Null);
        *value = match (value.as_str(), d) {
            ("deny", _) | (_, Decision::Deny) => "deny",
            ("ask", _) => "ask",
            ("allow", _) if network && policy::rule(&p, name).is_none() => "allow",
            ("allow" | "inherit", Decision::Auto) => "allow",
            ("allow" | "inherit", Decision::Ask) => "ask",
            _ => "deny",
        }
        .into();
    };
    for (name, value) in &mut a.tools {
        resolve(value, name, false);
    }
    for (origin, value) in &mut a.network {
        resolve(value, network_tool(origin), true);
    }
    a
}
pub(super) fn network_tool(origin: &str) -> &'static str {
    if origin.starts_with("tcp://") || origin.starts_with("tls://") { "net" } else { "fetch" }
}

pub(crate) fn key(id: &str) -> String {
    format!("capsule_access:{id}")
}

struct AccessSnapshot {
    revision: i64,
    source_revision: i64,
    files: String,
    saved: Option<String>,
}

// One snapshot for the source and grants, including across delete/recreate.
async fn read(conn: &mut AnyConnection, owner: &str, id: &str) -> Result<AccessSnapshot> {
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
    let revision = stamp(&epoch, source, &raw)?;
    Ok(AccessSnapshot { revision, source_revision: source, files, saved: raw })
}

fn stamp(epoch: &str, source: i64, raw: &Option<String>) -> Result<i64> {
    let digest = super::script_digest(&serde_json::json!([epoch, source, raw]));
    Ok(i64::from_str_radix(&digest[..13], 16)?)
}
// Revalidate the pinned owner, source incarnation and grant without loading
// megabytes of capsule source on every stream read.
pub(crate) async fn check_stamp(db: &Db, id: &str, expected: i64, generation: Option<i64>) -> Result<()> {
    let _guard = read_for_validation(db.owner).await;
    let row:Option<(String,i64,i64,Option<String>)>=sqlx::query_as("SELECT p.epoch,p.revision,p.generation,s.value FROM capsule_projects p LEFT JOIN settings s ON s.owner_id=p.owner_id AND s.key=$3 WHERE p.owner_id=$1 AND p.id=$2")
        .bind(db.owner.to_string()).bind(id).bind(key(id)).fetch_optional(&db.pool).await?;
    let Some((epoch, source, current, raw)) = row else { return Err(Changed.into()) };
    ensure!(generation.is_none_or(|v| v == current) && stamp(&epoch, source, &raw)? == expected, Changed);
    Ok(())
}

pub(crate) async fn load_db(db: &Db, id: &str) -> Result<CapsuleAccess> {
    let _guard = read_for_validation(db.owner).await;
    let mut conn = db.pool.acquire().await?;
    let AccessSnapshot { revision, source_revision, files, saved } =
        read(&mut conn, &db.owner.to_string(), id).await?;
    let requests = discover(revision, source_revision, &files)?;
    match saved {
        Some(raw) => Ok(apply(requests, &serde_json::from_str(&raw)?)),
        None => Ok(requests),
    }
}

// Tokio RwLock queues readers behind waiting writers. A final policy check
// may reenter both check_stamp and load_db while a credential read is held.
// Limit reuse to that future and owner; never propagate it to spawned tasks.
tokio::task_local! {static VALIDATING:uuid::Uuid;}
async fn read_for_validation(owner: uuid::Uuid) -> Option<tokio::sync::OwnedRwLockReadGuard<()>> {
    if VALIDATING.try_with(|held| *held == owner).unwrap_or(false) {
        return None;
    }
    Some(accounts::edits(owner).read_owned().await)
}
pub(super) struct CredentialUse {
    owner: uuid::Uuid,
    _guard: tokio::sync::OwnedRwLockReadGuard<()>,
}
impl CredentialUse {
    pub(super) async fn validate<F: std::future::Future>(&self, check: F) -> F::Output {
        VALIDATING.scope(self.owner, check).await
    }
}
// Hold from the last policy check through the Vault call, never across Ask.
pub(super) async fn credential_use(app: &UserScope) -> CredentialUse {
    let owner = app.store.db.owner;
    CredentialUse { owner, _guard: accounts::edits(owner).read_owned().await }
}

#[tokio::test]
async fn queued_edit_does_not_deadlock_nested_validation() -> Result<()> {
    use std::time::Duration;
    let test = crate::test_app::TestApp::new().await?;
    let app = &test.app;
    app.runtime.create_automation("locktest", "test").await?;
    let revision = load(app, "locktest").await?.revision;
    let guard = credential_use(app).await;
    let mut writer = Box::pin(accounts::edits(app.store.db.owner).write_owned());
    assert!(futures::poll!(&mut writer).is_pending());
    tokio::time::timeout(
        Duration::from_secs(3),
        guard.validate(async {
            let db = &app.store.db;
            assert!(read_for_validation(uuid::Uuid::new_v4()).await.is_some());
            assert_eq!(load_db(db, "locktest").await?.revision, revision);
            check_stamp(db, "locktest", revision, None).await
        }),
    )
    .await??;
    assert!(futures::poll!(&mut writer).is_pending());
    assert!(futures::poll!(Box::pin(read_for_validation(app.store.db.owner))).is_pending());
    drop(guard);
    let _writer = tokio::time::timeout(Duration::from_secs(3), writer).await?;
    Ok(())
}

pub(crate) async fn load(app: &UserScope, id: &str) -> Result<CapsuleAccess> {
    load_db(&app.store.db, id).await
}

async fn write(conn: &mut AnyConnection, owner: &str, id: &str, access: &CapsuleAccess) -> Result<()> {
    // Only the wire needs the source version. Older readers reject unknown fields.
    // Inheritance is absence, never a persisted snapshot of the global decision.
    let mut overrides = access.clone();
    overrides.tools.retain(|_, v| v != "inherit");
    overrides.network.retain(|_, v| v != "inherit");
    let mut policy = serde_json::to_value(overrides)?;
    policy.as_object_mut().expect("CapsuleAccess is an object").remove("source_revision");
    sqlx::query(
        "INSERT INTO settings(owner_id,key,value) VALUES($1,$2,$3)
        ON CONFLICT(owner_id,key) DO UPDATE SET value=excluded.value",
    )
    .bind(owner)
    .bind(key(id))
    .bind(serde_json::to_string(&policy)?)
    .execute(conn)
    .await?;
    Ok(())
}

/// Called under the capsule write lock. Removed requests must not regain consent
/// when restored later. A broken manifest can still be saved for repair.
pub(crate) async fn prune(conn: &mut AnyConnection, owner: &str, id: &str) -> Result<bool> {
    let AccessSnapshot { source_revision, files, saved, .. } = read(conn, owner, id).await?;
    if let Some(raw) = saved {
        let old: CapsuleAccess = serde_json::from_str(&raw)?;
        let requests = discover(old.revision, source_revision, &files).unwrap_or_else(|_| CapsuleAccess {
            revision: old.revision,
            source_revision,
            ..Default::default()
        });
        let access = apply(requests, &old);
        let switched = accounts::switch(conn, owner, id, &old, &access).await?;
        write(conn, owner, id, &access).await?;
        return Ok(switched);
    }
    Ok(false)
}

async fn validate_bindings(app: &UserScope, access: &CapsuleAccess) -> Result<()> {
    if access.credentials.values().any(|c| c.id.is_some()) {
        let secrets = app.vault.list().await.map_err(|_| anyhow::anyhow!("Vault unavailable"))?;
        for credential in access.credentials.values() {
            if let Some(id) = credential.id {
                let expected = kind(&credential.kind)?;
                ensure!(
                    credential.bound_origins.iter().all(|o| secure_origin(expected, o)),
                    "invalid credential destination"
                );
                ensure!(
                    secrets.iter().any(|s| s.id == id && s.kind == expected),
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

pub(crate) async fn save(app: &UserScope, id: &str, change: CapsuleAccess) -> Result<CapsuleAccess> {
    save_checked(app, id, change, None).await
}
pub(super) async fn save_checked(
    app: &UserScope,
    id: &str,
    mut change: CapsuleAccess,
    expected: Option<u64>,
) -> Result<CapsuleAccess> {
    let db = &app.store.db;
    let owner = db.owner.to_string();
    let _guard = accounts::edits(db.owner).write_owned().await;
    validate_bindings(app, &change).await?;
    let mut tx = db.pool.begin().await?;
    // Same lock order as deletion: capsule, then global policy.
    let lock = sqlx::query("UPDATE capsule_projects SET title=title WHERE owner_id=$1 AND id=$2")
        .bind(&owner)
        .bind(id)
        .execute(&mut *tx)
        .await?;
    ensure!(lock.rows_affected() == 1, Changed);
    let AccessSnapshot { revision, source_revision, files, saved } = read(&mut tx, &owner, id).await?;
    ensure!(revision == change.revision && source_revision == change.source_revision, Changed);
    let requests = discover(revision, source_revision, &files)?;
    ensure!(apply(requests, &change) == change, "invalid capsule access");
    let old: CapsuleAccess = saved.as_deref().map(serde_json::from_str).transpose()?.unwrap_or_default();
    accounts::switch(&mut tx, &owner, id, &old, &change).await?;
    let revision = db.bump_policy(&mut tx).await?;
    ensure!(expected.is_none_or(|v| v.checked_add(1) == Some(revision)), Changed);
    change.revision = revision.try_into()?;
    write(&mut tx, &owner, id, &change).await?;
    change.revision = read(&mut tx, &owner, id).await?.revision;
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
    fn backend_origins_accept_local_hosts_and_ports_but_remain_canonical() -> Result<()> {
        let manifest = json!({"permissions":{"network":["http://localhost:8000", "https://[::1]:9443"]},
            "tools":{"read":{"fetch":[{"url":"http://10.0.0.1:80/data?q=1"}]}}});
        let a = discover(1, 1, &json!({"capsule.json":manifest.to_string()}).to_string())?;
        for key in ["http://localhost:8000", "https://[::1]:9443", "http://10.0.0.1"] {
            assert_eq!(a.network[key], "inherit");
        }
        for bad in ["http://host/", "http://host:80", "http://host?x", "http://*.local", "http://user@host"] {
            assert!(!origin(bad), "{bad}");
        }
        let credentials = json!({"tools":{},"permissions":{"credentials":{"mail":{"title":"Mail","kind":"login","origin":"https://host"}}}});
        assert!(discover(1, 1, &json!({"capsule.json":credentials.to_string()}).to_string()).is_err());
        let files = BTreeMap::from([("capsule.json".into(), credentials.to_string())]);
        assert!(super::super::project::manifest(&files).is_err());
        let hints = json!({"permissions":{"credentials":{"mail":{"title":"Mail","kind":"login","origins":["http://host"]}}}});
        let parsed = discover(1, 1, &json!({"capsule.json":hints.to_string()}).to_string())?;
        assert!(parsed.network.is_empty() && parsed.credentials["mail"].bound_origins.is_empty());
        Ok(())
    }

    #[test]
    fn hints_neither_grant_access_nor_expand_bindings() -> Result<()> {
        let id = uuid::Uuid::new_v4();
        let first = "https://first.example";
        let second = "https://second.example";
        let old = serde_json::from_value::<CapsuleAccess>(
            json!({"revision":1,"tools":{},"profiles":{},"environments":{},
                "network":{(first):"allow"},"credentials":{"api":{"title":"Old","kind":"api_token","origins":[second],"bound_origins":[first],"id":id}}
            }),
        )?;
        let mut outdated = json!(old);
        outdated["credentials"]["api"]["origin"] = json!(first);
        assert!(serde_json::from_value::<CapsuleAccess>(outdated).is_err());
        let parse = |network: &[&str], credential: serde_json::Value| {
            let manifest = json!({"permissions":{"network":network,"credentials":{"api":credential}}});
            discover(2, 2, &json!({"capsule.json":manifest.to_string()}).to_string())
        };
        let hints =
            json!({"title":"New","kind":"api_token","origins":[second,first],"fields":["client_id","token"]});
        let mut mixed = hints.clone();
        mixed["origin"] = json!(second);
        assert!(parse(&[], mixed).is_err());
        let fresh = parse(&[], hints.clone())?;
        assert!(fresh.network.is_empty());
        assert_eq!(fresh.credentials["api"].fields, ["client_id", "token"]);
        assert_eq!(fresh.credentials["api"].origins, [second, first]);
        let access = apply(parse(&[first, second], hints.clone())?, &old);
        assert_eq!(access.credentials["api"].id, Some(id));
        assert_eq!(access.credentials["api"].bound_origins, [first]);
        assert_eq!(access.network[second], "inherit");
        let removed = apply(fresh, &access);
        let restored = apply(parse(&[first], json!({"title":"New","kind":"api_token"}))?, &removed);
        assert_eq!(restored.credentials["api"].id, Some(id));
        assert!(restored.credentials["api"].bound_origins.is_empty());
        assert_eq!(
            apply(parse(&[first], json!({"title":"New","kind":"login"}))?, &old).credentials["api"].id,
            None
        );
        for key in ["bound_origins", "id"] {
            let mut bad = hints.clone();
            bad[key] = json!([second]);
            assert!(parse(&[], bad).is_err());
        }
        Ok(())
    }

    #[test]
    fn only_manifest_requests_and_canonical_scopes() -> Result<()> {
        let parse = |manifest: serde_json::Value| {
            discover(1, 1, &json!({"capsule.json":manifest.to_string()}).to_string())
        };
        let a = parse(
            json!({"permissions":{"tools":["env_exec"],"network":["tcp://mail.example:25","tls://mail.example:993"],
            "credentials":{"mail":{"title":"Mail","kind":"login","origins":["tls://mail.example:993"]}},
            "environments":["work"],"profiles":["web"]},
            "tools":{"run":{"calls":["env_exec","env_list"],"read":["a"],"write":["b"],
            "fetch":[{"url":"https://api.example/path"}]}}}),
        )?;
        assert_eq!(a.tools.len(), 4);
        let search = parse(
            json!({"permissions":{"profiles":["personal"],"tools":["ask_user","request_credential"]},"tools":{"search":{"calls":["browser_snapshot","browser_enter_code","browser_dialog","browser_request_help"]}}}),
        )?;
        assert_eq!(search.tools, BTreeMap::from([("browser_snapshot".into(), "inherit".into())]));
        assert_eq!(search.profiles["personal"], None);
        assert!(a.tools.values().all(|v| v == "inherit"));
        assert_eq!(a.network["https://api.example"], "inherit");
        assert_eq!(a.network["tls://mail.example:993"], "inherit");
        assert_eq!(a.credentials["mail"].id, None);
        assert_eq!(a.environments["work"], None);
        assert_eq!(a.profiles["web"], None);
        for bad in ["https://api.example/path", "https://user@api.example", "tls://host", "tcp://host:0", "*"]
        {
            assert!(parse(json!({"permissions":{"network":[bad]}})).is_err());
        }
        assert!(parse(json!({"permissions":{"credentials":{"mail":{"title":"Mail","kind":"login","origins":["https://mail.example"],"id":null}}}})).is_err());
        Ok(())
    }

    #[tokio::test]
    async fn access_http_round_trip_checks_source_and_token_independently() -> Result<()> {
        let fixture = crate::test_app::TestApp::new().await?;
        let app = &fixture.app;
        app.runtime.create_automation("demo", "first").await?;
        let (_, token) = fixture.root.store.create_session("test", None).await?;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let url = format!("http://{}/api/capsules/demo/access", listener.local_addr()?);
        let router = crate::api::router(fixture.root.clone());
        let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        let http = reqwest::Client::builder().no_proxy().build()?;
        let get = async || {
            http.get(&url)
                .bearer_auth(&token)
                .send()
                .await?
                .error_for_status()?
                .json::<serde_json::Value>()
                .await
        };
        let put = |body: &serde_json::Value| http.put(&url).bearer_auth(&token).json(body).send();
        let original = get().await?;
        assert_eq!(original["source_revision"], 1);
        let saved: serde_json::Value = put(&original).await?.error_for_status()?.json().await?;
        assert_eq!(saved["source_revision"], 1);
        assert_ne!(saved["revision"], original["revision"]);
        assert_eq!(saved, get().await?);
        assert_eq!(put(&original).await?.status(), 409);

        app.runtime
            .manage("capsule_write", &json!({"capsule":"demo","path":"note.txt","content":"new"}))
            .await?;
        let current = get().await?;
        assert_eq!(current["source_revision"], 2);
        assert_ne!(current["revision"], saved["revision"]);
        let mut stale = current.clone();
        stale["source_revision"] = saved["source_revision"].clone();
        assert_eq!(put(&stale).await?.status(), 409);
        stale.as_object_mut().unwrap().remove("source_revision");
        assert_eq!(put(&stale).await?.status(), 409);
        assert_eq!(current, get().await?);
        server.abort();
        Ok(())
    }

    #[tokio::test]
    async fn legacy_policy_keeps_grants_and_counter_on_source_edit() -> Result<()> {
        let fixture = crate::test_app::TestApp::new().await?;
        let app = &fixture.app;
        let db = &app.store.db;
        app.runtime.create_automation("demo", "first").await?;
        let manifest = json!({"tools":{},"permissions":{"tools":["env_list"]}});
        let edit = json!({"capsule":"demo","path":"capsule.json","content":manifest.to_string()});
        app.runtime.manage("capsule_write", &edit).await?;
        let legacy = json!({"revision":41,"tools":{"env_list":"allow"},"network":{},"credentials":{},"environments":{},"profiles":{}});
        sqlx::query("INSERT INTO settings(owner_id,key,value) VALUES($1,$2,$3)")
            .bind(db.owner.to_string())
            .bind(key("demo"))
            .bind(legacy.to_string())
            .execute(&db.pool)
            .await?;
        let access = load(app, "demo").await?;
        assert_eq!(access.source_revision, 2);
        assert_eq!(access.tools["env_list"], "allow");
        app.runtime
            .manage("capsule_write", &json!({"capsule":"demo","path":"note.txt","content":"new"}))
            .await?;
        let raw: String = sqlx::query_scalar("SELECT value FROM settings WHERE owner_id=$1 AND key=$2")
            .bind(db.owner.to_string())
            .bind(key("demo"))
            .fetch_one(&db.pool)
            .await?;
        let stored: serde_json::Value = serde_json::from_str(&raw)?;
        assert_eq!(stored, legacy);
        assert_eq!(load(app, "demo").await?.source_revision, 3);
        Ok(())
    }

    #[tokio::test]
    async fn inheritance_is_sparse_live_and_revocable() -> Result<()> {
        use crate::policy::{Decision, Mode, Policy};
        let test = crate::test_app::TestApp::new().await?;
        let app = &test.app;
        app.runtime.create_automation("demo", "first").await?;
        let site = "https://feed.test";
        let manifest = json!({"tools":{},"permissions":{"tools":["file_read","env_exec"],"network":[site,"tls://mail.test:993"]}});
        app.runtime
            .manage(
                "capsule_write",
                &json!({"capsule":"demo","path":"capsule.json","content":manifest.to_string()}),
            )
            .await?;
        let mut a = load(app, "demo").await?;
        assert_eq!(a.network[site], "inherit");
        a.tools.insert("env_exec".into(), "ask".into());
        a.network.insert(site.into(), "deny".into());
        let mut a = save(app, "demo", a).await?;
        let mut p = Policy::default();
        assert_eq!(effective(a.clone(), &p).network[site], "deny");
        a.network.insert(site.into(), "inherit".into());
        let a = save(app, "demo", a).await?;
        let db = &app.store.db;
        let raw: String = sqlx::query_scalar("SELECT value FROM settings WHERE owner_id=$1 AND key=$2")
            .bind(db.owner.to_string())
            .bind(key("demo"))
            .fetch_one(&db.pool)
            .await?;
        let stored: CapsuleAccess = serde_json::from_str(&raw)?;
        assert!(stored.network.is_empty());
        assert_eq!(stored.tools.len(), 1);
        assert_eq!(stored.tools["env_exec"], "ask");
        p.agent_overrides.insert("fetch".into(), Decision::Deny);
        let live = effective(a.clone(), &p);
        assert_eq!(live.network[site], "allow");
        assert_eq!(live.tools["env_exec"], "ask");
        assert!(!live.tools.contains_key("env_list"));
        p.mode = Mode::Smart;
        assert_eq!(effective(a.clone(), &p).network[site], "ask");
        p.mode = Mode::Auto;
        p.rules.insert("fetch".into(), Decision::Deny);
        let mut explicit = a.clone();
        explicit.network.insert(site.into(), "allow".into());
        assert_eq!(effective(explicit, &p).network[site], "deny");
        crate::policy::restrict(&mut p, &BTreeMap::from([("net".into(), Decision::Deny)]));
        assert_eq!(effective(a.clone(), &p).network["tls://mail.test:993"], "deny");
        assert_eq!(load(app, "demo").await?, a);
        Ok(())
    }
    #[tokio::test]
    async fn owner_only_cas_and_pruning() -> Result<()> {
        let fixture = crate::test_app::TestApp::new().await?;
        let app = &fixture.app;
        let r = &app.runtime;
        r.create_automation("demo", "first").await?;
        let edit = |tools: &[&str]| json!({"capsule":"demo","path":"capsule.json","content":json!({"tools":{},"permissions":{"tools":tools,"profiles":["web"],"environments":["work"],"credentials":{"mail":{"title":"Mail","kind":"login","origins":["https://mail.example"]}}}}).to_string()});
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
        assert_eq!(updated.tools["env_exec"], "inherit");
        assert!(save(app, "demo", saved).await.unwrap_err().is::<Changed>());
        r.manage("capsule_write", &edit(&[])).await?;
        r.manage("capsule_write", &edit(&["env_list"])).await?;
        assert_eq!(load(app, "demo").await?.tools["env_list"], "inherit");
        r.remove_capsule("demo", false).await?;
        r.create_automation("demo", "second").await?;
        r.manage("capsule_write", &edit(&["env_list", "env_exec"])).await?;
        assert!(save(app, "demo", updated).await.unwrap_err().is::<Changed>());
        Ok(())
    }
}
