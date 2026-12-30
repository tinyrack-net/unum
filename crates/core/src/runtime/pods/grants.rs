//! The Capsule worker has no agent turn. Only explicitly authorized backend operations can leave it.
use super::super::{
    Script,
    exchange::{self, Budget, Host, Reply},
    execution_code,
};
use super::{Changed, Resources, Snapshot, https};
use super::{personal, services};
use crate::policy::{self, Decision, Policy};
use anyhow::{Context, Result, bail, ensure};
use futures::future::BoxFuture;
use serde_json::{Value, json};
use unum_proto::pods::CapsuleAccess;
use unum_proto::runtime::{Execution, Frame, Output};

fn permitted(policy: &Policy, name: &str) -> bool {
    target(name).is_ok_and(|(id, entry)| {
        policy::capsule_tool_decision(policy, "capsule_list", &Value::Null, "read", Some(id), Decision::Auto)
            == Decision::Auto
            && super::super::run_approval(policy, "runtime_run", id, Some(entry), &Value::Null, Decision::Ask)
                .is_ok_and(|ask| !ask)
    })
}
fn isolated(script: &Script) -> bool {
    script.read.is_empty() && script.write.is_empty() && script.fetch.is_empty() && script.calls.is_empty()
}
fn target(name: &str) -> Result<(&str, &str)> {
    let (id, entry) = name
        .strip_prefix("capsule__")
        .and_then(|v| v.split_once("__"))
        .context("invalid capsule function")?;
    ensure!(
        super::super::project::ident(id) && super::super::project::ident(entry),
        "invalid capsule function"
    );
    Ok((id, entry))
}
async fn capsule(r: &Resources, name: &str, args: Value, policy: &Policy, write: bool) -> Result<Value> {
    ensure!(permitted(policy, name), "capsule unavailable");
    let (id, entry) = target(name)?;
    ensure!(
        policy::capsule_tool_decision(policy, name, &args, "run", Some(id), Decision::Ask) == Decision::Auto,
        "capsule unavailable"
    );
    let source = r.snapshot(id).await?;
    let script = source.script(Some(entry), &args, false)?;
    ensure!(isolated(&script), "capsule requires host access");
    ensure!(args.is_object(), "invalid capsule input");
    // No nested host grants. Only a POST may commit capsule storage.
    let req = Execution {
        bindings: None,
        live: false,
        modules: source.modules(),
        pod_db: Some(source.db_image),
        pod_db_write: write,
        args,
        code: execution_code(&script, true),
        tests: script.tests,
        storage: source.storage.clone(),
        inputs: Default::default(),
        responses: Default::default(),
        tool_results: Default::default(),
    };
    let out = super::execute(req).await?;
    ensure!(
        out.error.is_none()
            && out.tests.iter().all(|t| t.error.is_none())
            && (write || (out.storage == source.storage && out.pod_db.is_none()))
            && out.files.is_empty()
            && out.binary_files.is_empty(),
        "capsule failed"
    );
    if out.storage != source.storage || out.pod_db.is_some() {
        r.commit_capsule(id, &source.generation, &out.storage, out.pod_db.as_deref()).await?;
    } else {
        ensure!(r.snapshot(id).await?.generation == source.generation, Changed);
    }
    Ok(out.result)
}

async fn search(
    app: &crate::UserScope,
    policy: &Policy,
    write: bool,
    q: Value,
    backend: Option<&str>,
    access: &CapsuleAccess,
) -> Result<Value> {
    ensure!(q.is_object(), "invalid search");
    let query = q
        .get("query")
        .map(|v| v.as_str().context("invalid query"))
        .transpose()?
        .unwrap_or_default()
        .to_lowercase();
    let filter: Option<Vec<String>> = q.get("names").cloned().map(serde_json::from_value).transpose()?;
    let mut names = personal::names(app, policy, write).await?;
    names.extend(services::names(app, policy, write).await?);
    // A view-exposed tool cannot invoke even an isolated capsule. Don't
    // advertise routes here that its dispatch path must reject.
    if let Some(caller) = backend {
        names.extend(
            app.runtime
                .isolated_capsule_tools()
                .await?
                .into_iter()
                .filter(|n| permitted(policy, n) && target(n).is_ok_and(|(id, _)| id != caller)),
        );
    }
    let matches = names
        .into_iter()
        .filter(|n| allowed(access, n))
        .filter(|n| n.to_lowercase().contains(&query) && filter.as_ref().is_none_or(|f| f.contains(n)))
        .take(100)
        .map(|name| json!({"name":name}))
        .collect::<Vec<_>>();
    Ok(json!({"matches":matches}))
}
fn allowed(access: &CapsuleAccess, name: &str) -> bool {
    crate::host_features::capsule_callable(name)
        && access.tools.get(name).is_some_and(|decision| decision == "allow")
}

#[test]
fn exact_noninteractive_tool_access() {
    let mut access = CapsuleAccess::default();
    access.tools.insert("*".into(), "allow".into());
    access.tools.insert("notes_read".into(), "allow".into());
    access.tools.insert("notes_write".into(), "ask".into());
    access.tools.insert("notes_search".into(), "deny".into());
    assert!(allowed(&access, "notes_read"));
    for name in [
        "ask_user",
        "browser_enter_code",
        "request_credential",
        "tool_execute",
        "capsule_capture",
        "runtime_run",
        "mcp_add",
    ] {
        access.tools.insert(name.into(), "allow".into());
        assert!(!allowed(&access, name), "{name}");
    }
    for name in ["notes_write", "notes_search", "notes_read_more", "Notes_read"] {
        assert!(!allowed(&access, name));
    }
}

/// A view backend has no conversation: only owner grants, Auto tools and POST writes.
struct View<'a> {
    app: &'a crate::UserScope,
    id: &'a str,
    s: &'a mut Snapshot,
    tool: Option<&'a Script>,
    budget: Budget,
    sockets: ::vault::Sockets,
}
impl Host for View<'_> {
    fn budget(&mut self) -> &mut Budget {
        &mut self.budget
    }
    fn call(&mut self, frame: Frame) -> BoxFuture<'_, Result<Reply>> {
        Box::pin(self.authorized(frame))
    }
}
impl View<'_> {
    async fn authorized(&mut self, frame: Frame) -> Result<Reply> {
        let Self { app, id, s, .. } = self;
        let r: &Resources = &app.runtime;
        let write = !s.read_only;
        let active: i64 = sqlx::query_scalar(
            "SELECT COUNT(*) FROM capsule_projects WHERE owner_id=$1 AND id=$2 AND revision=$3 AND generation=$4",
        )
        .bind(r.db.owner.to_string())
        .bind(*id)
        .bind(s.revision)
        .bind(s.generation)
        .fetch_one(&r.db.pool)
        .await?;
        ensure!(active == 1 && app.is_active(), Changed);
        let policy = app.store.policy().await?;
        ensure!(policy.revision == s.policy_revision && super::view_allowed(&policy, id), Changed);
        let access = super::super::access::load(app, id).await?;
        ensure!(access.revision == s.access_revision, Changed);
        Ok(match frame {
            Frame::Permissions(_) => Reply::Tool(super::super::net::status(&access).to_string()),
            Frame::Net(mut args) => {
                ensure!(s.http_post && !s.read_only, "network requires POST");
                ensure!(
                    self.tool.is_none() || ::vault::Sockets::credentials(&args)?.is_empty(),
                    "Vault use not permitted"
                );
                ensure!(
                    !super::super::net::authorize(&self.sockets, &access, &mut args)?,
                    "network approval required"
                );
                let _guard = super::super::access::credential_use(app).await;
                ensure!(app.store.policy().await?.revision == s.policy_revision, Changed);
                r.claim_generation(id, s).await?;
                Reply::Tool(self.sockets.call(&app.vault, args).await?.to_string())
            }
            Frame::CapsuleFetch { alias, mut request }
                if self.tool.is_none() && s.http_post && !s.read_only =>
            {
                ensure!(
                    !super::super::net::authorize_fetch(&access, &mut request, Some(alias.as_str()))?,
                    "network approval required"
                );
                let _guard = super::super::access::credential_use(app).await;
                ensure!(app.store.policy().await?.revision == s.policy_revision, Changed);
                r.claim_generation(id, s).await?;
                Reply::Data(json!(app.vault.fetch(&request).await?))
            }
            Frame::Fetch(mut f) => {
                ensure!(f.credential.is_none(), "credential alias required");
                ensure!(
                    !super::super::net::authorize_fetch(&access, &mut f, None)?,
                    "network approval required"
                );
                if self.tool.is_none()
                    && s.http_post
                    && !s.read_only
                    && (f.method != "GET" || !f.headers.is_empty() || f.body.is_some() || f.binary)
                {
                    r.claim_generation(id, s).await?;
                    return Ok(Reply::Data(json!(app.vault.fetch(&f).await?)));
                }
                ensure!(
                    f.method == "GET"
                        && f.headers.is_empty()
                        && f.body.is_none()
                        && !f.binary
                        && f.credential.is_none(),
                    "only public JSON GET supported"
                );
                if self.tool.is_some() {
                    let response = https::frontend(&f.url).await?;
                    return Ok(Reply::Data(json!({"status":response.status,"body":response.body})));
                }
                let (status, body) = https::get(&f.url).await?;
                Reply::Data(json!({"status":status,"body":body}))
            }
            Frame::Search(q) => Reply::Tool(
                search(app, &policy, write, q, self.tool.is_none().then_some(*id), &access)
                    .await?
                    .to_string(),
            ),
            Frame::Tool { name, arguments } => {
                ensure!(allowed(&access, &name), "tool not permitted");
                ensure!(self.tool.is_none() || !name.starts_with("capsule__"), "nested capsule unavailable");
                ensure!(arguments.is_object(), "invalid arguments");
                if !name.starts_with("capsule__") && !name.starts_with("mcp__") {
                    ensure!(personal::permitted(&policy, write, &name, &arguments), "tool not permitted");
                }
                // Remote tools and other capsules can mutate state even if their
                // names suggest reads. Only known personal reads are exempt.
                if write && !personal::is_read(&name) {
                    r.claim_external_write(id, s).await?;
                }
                let value = if name.starts_with("capsule__") {
                    ensure!(target(&name)?.0 != *id, "use a shared module inside the same capsule");
                    capsule(r, &name, arguments, &policy, write).await?
                } else if name.starts_with("mcp__") {
                    services::call(app, &policy, write, &name, arguments).await?
                } else {
                    personal::call(app, &policy, write, &name, arguments).await?
                };
                Reply::Tool(value.to_string())
            }
            _ => bail!("unavailable Capsule operation"),
        })
    }
}

pub(super) async fn execute(
    app: &crate::UserScope,
    id: &str,
    s: &mut Snapshot,
    mut req: Execution,
) -> Result<Output> {
    req.live = true;
    exchange::live(
        &mut View { app, id, s, tool: None, budget: Budget::default(), sockets: Default::default() },
        req,
    )
    .await
}

#[cfg(test)]
pub(super) async fn assert_shared_limits(app: &crate::UserScope, id: &str, s: &mut Snapshot) {
    let mut host = View { app, id, s, tool: None, budget: Budget::default(), sockets: Default::default() };
    let read = || Frame::Tool { name: "notes_search".into(), arguments: json!({"query":"none"}) };
    exchange::tests::assert_limits(&mut host, read).await;
    // Views never get browser tools, whatever else is granted.
    let mut host = View { budget: Budget::default(), ..host };
    for name in ["browser_open", "browser_snapshot", "env_exec"] {
        let frame = Frame::Tool { name: name.into(), arguments: json!({}) };
        assert!(host.call(frame).await.is_err(), "{name}");
    }
}

pub(super) async fn execute_tool(
    app: &crate::UserScope,
    id: &str,
    s: &mut Snapshot,
    tool: &Script,
    mut req: Execution,
) -> Result<Output> {
    req.live = true;
    exchange::live(
        &mut View { app, id, s, tool: Some(tool), budget: Budget::default(), sockets: Default::default() },
        req,
    )
    .await
}
