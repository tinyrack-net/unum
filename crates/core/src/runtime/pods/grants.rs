//! The Capsule worker has no agent turn. Only explicitly authorized backend operations can leave it.
use super::super::{
    Script,
    exchange::{self, Budget, Host, Reply},
    execution_code,
};
use super::{Changed, Resources, Snapshot, can_fetch, https};
use super::{personal, services};
use crate::policy::{self, Decision, Policy};
use anyhow::{Context, Result, bail, ensure};
use futures::future::BoxFuture;
use serde_json::{Value, json};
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
    caller: &str,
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
    names.extend(
        app.runtime
            .isolated_capsule_tools()
            .await?
            .into_iter()
            .filter(|n| permitted(policy, n) && target(n).is_ok_and(|(id, _)| id != caller)),
    );
    let matches = names
        .into_iter()
        .filter(|n| n.to_lowercase().contains(&query) && filter.as_ref().is_none_or(|f| f.contains(n)))
        .take(100)
        .map(|name| json!({"name":name}))
        .collect::<Vec<_>>();
    Ok(json!({"matches":matches}))
}
/// A view backend has no conversation: only owner grants, Auto tools and POST writes.
struct View<'a> {
    app: &'a crate::UserScope,
    id: &'a str,
    s: &'a mut Snapshot,
    tool: Option<&'a Script>,
    budget: Budget,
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
        if let Some(script) = self.tool {
            match &frame {
                Frame::Fetch(f) => {
                    let url = reqwest::Url::parse(&f.url)?;
                    ensure!(
                        script.fetch.iter().any(|g| g.credential.is_none()
                            && g.methods.contains(&f.method)
                            && super::super::in_scope(g, &url)),
                        "outside tool scope"
                    );
                }
                Frame::Tool { name, .. } => ensure!(
                    script.calls.contains(name) && !name.starts_with("capsule__"),
                    "undeclared view operation"
                ),
                _ => bail!("unavailable view operation"),
            }
        }
        Ok(match frame {
            Frame::Fetch(f) if s.internet && can_fetch(&policy) => {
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
            Frame::Search(q) if s.personal_data => {
                Reply::Tool(search(app, &policy, write, q, id).await?.to_string())
            }
            Frame::Tool { name, arguments } if s.personal_data => {
                ensure!(arguments.is_object(), "invalid arguments");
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
    req.live = s.internet || s.personal_data;
    exchange::live(&mut View { app, id, s, tool: None, budget: Budget::default() }, req).await
}

#[cfg(test)]
pub(super) async fn assert_shared_limits(app: &crate::UserScope, id: &str, s: &mut Snapshot) {
    let mut host = View { app, id, s, tool: None, budget: Budget::default() };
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
    exchange::live(&mut View { app, id, s, tool: Some(tool), budget: Budget::default() }, req).await
}
