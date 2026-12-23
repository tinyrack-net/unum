//! The Capsule worker has no agent turn. Only explicitly authorized backend operations can leave it.
use super::super::{Script, execution_code};
use super::{Changed, Resources, Snapshot, Worker, can_fetch, https};
use super::{personal, services};
use crate::policy::{self, Decision, Policy};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use std::time::Duration;
use unum_proto::runtime::{Execution, Frame, Output, WorkerMessage};

fn permitted(policy: &Policy, name: &str) -> bool {
    ["runtime_run", "capsule_list", name]
        .into_iter()
        .all(|n| policy::decide(policy, n, None, false, false, &Value::Null) == Decision::Auto)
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
    let source = r.snapshot(id).await?;
    let script = source.script(Some(entry), &args, false)?;
    ensure!(isolated(&script), "capsule requires host access");
    ensure!(args.is_object() && serde_json::to_vec(&args)?.len() <= 65536, "invalid capsule input");
    // No nested host grants. Only a POST may commit capsule storage.
    let req = Execution {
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
    ensure!(serde_json::to_vec(&out.result)?.len() <= 65536, "result too large");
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
    if permitted(policy, "capsule_list") {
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
        .filter(|n| n.to_lowercase().contains(&query) && filter.as_ref().is_none_or(|f| f.contains(n)))
        .take(100)
        .map(|name| json!({"name":name}))
        .collect::<Vec<_>>();
    Ok(json!({"matches":matches}))
}
pub(super) async fn execute(
    app: &crate::UserScope,
    id: &str,
    s: &mut Snapshot,
    mut req: Execution,
) -> Result<Output> {
    let r: &Resources = &app.runtime;
    let write = !s.read_only;
    if !s.internet && !s.personal_data {
        return super::execute(req).await;
    }

    req.live = true;
    tokio::time::timeout(Duration::from_secs(18), async {
        let mut worker = Worker::start(req).await?;
        for n in 0..=4 {
            let frame = match worker.next().await? {
                WorkerMessage::Done(out) => return Ok(*out),
                WorkerMessage::Call(frame) => frame,
            };
            ensure!(n < 4, "Capsule call limit");
            let active: i64 = sqlx::query_scalar(
                "SELECT COUNT(*) FROM capsule_projects WHERE owner_id=$1 AND id=$2 AND revision=$3 AND generation=$4",
            ).bind(r.db.owner.to_string())
            .bind(id)
            .bind(s.revision)
            .bind(s.generation)
            .fetch_one(&r.db.pool)
            .await?;
            ensure!(active == 1 && app.is_active(), Changed);
            let policy = app.store.policy().await?;
            let reply = match frame {
                Frame::Fetch(f) if s.internet && can_fetch(&policy) => {
                    ensure!(
                        f.method == "GET"
                            && f.headers.is_empty()
                            && f.body.is_none()
                            && !f.binary
                            && f.credential.is_none(),
                        "only public JSON GET supported"
                    );
                    let (status, body) = https::get(&f.url).await?;
                    json!({"status":status,"body":body})
                }
                Frame::Search(q) if s.personal_data => json!({"value":search(app,&policy,write,q,id).await?}),
                Frame::Tool { name, arguments } if s.personal_data => {
                    ensure!(
                        arguments.is_object() && serde_json::to_vec(&arguments)?.len() <= 65536,
                        "invalid arguments"
                    );
                    // Remote tools and other capsules can mutate state even if their
                    // names suggest reads. Only known personal reads are exempt.
                    if write && !personal::is_read(&name) {
                        r.claim_external_write(id, s).await?;
                    }
                    let value = if name.starts_with("capsule__") {
                        ensure!(target(&name)?.0 != id, "use a shared module inside the same capsule");
                        capsule(r, &name, arguments, &policy, write).await?
                    } else if name.starts_with("mcp__") {
                        services::call(app, &policy, write, &name, arguments).await?
                    } else {
                        personal::call(app, &policy, write, &name, arguments).await?
                    };
                    ensure!(serde_json::to_vec(&value)?.len() <= 512 * 1024, "result too large");
                    json!({"value":value})
                }
                _ => bail!("unavailable Capsule operation"),
            };
            worker.send(serde_json::to_vec(&reply)?).await?;
        }
        bail!("Capsule call limit")
    })
    .await?
}
