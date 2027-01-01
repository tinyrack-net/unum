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
    ensure!(
        !super::super::pg_store::requested(&source.files),
        "PostgreSQL requires a live capsule principal"
    );
    let script = source.script(Some(entry), &args, false)?;
    ensure!(isolated(&script), "capsule requires host access");
    ensure!(args.is_object(), "invalid capsule input");
    // No nested host grants. Only a POST may commit capsule storage.
    let req = Execution {
        pg_host: false,
        policy: Default::default(),
        bindings: None,
        live: false,
        modules: source.modules(),
        capsule: true,
        args,
        code: execution_code(&script, true),
        tests: script.tests,
        storage: source.storage.clone(),
        inputs: Default::default(),
        responses: Default::default(),
        tool_results: Default::default(),
    };
    let out = super::execute(req, &r.control).await?;
    ensure!(
        out.error.is_none()
            && out.tests.iter().all(|t| t.error.is_none())
            && (write || out.storage == source.storage)
            && out.files.is_empty()
            && out.binary_files.is_empty(),
        "capsule failed"
    );
    if out.storage != source.storage {
        r.commit_capsule(id, &source.generation, &out.storage).await?;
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
    streams: super::super::streams::Streams,
    response: Option<ResponseSpool>,
}
// Only the trusted browser route can opt in. Never publish partial output;
// use an anonymous file rather than retaining a JS result or whole response.
#[derive(Default)]
struct ResponseSpool {
    file: Option<tokio::fs::File>,
    writing: Option<u64>,
}
impl ResponseSpool {
    async fn into_body(self) -> Result<Option<axum::body::Body>> {
        use tokio::io::{AsyncReadExt, AsyncSeekExt};
        ensure!(self.writing.is_none(), "incomplete response");
        let Some(mut file) = self.file else { return Ok(None) };
        file.rewind().await?;
        let input = futures::stream::try_unfold(file, |mut file| async move {
            let mut chunk = vec![0; unum_proto::runtime::pipe::CHUNK];
            let n = file.read(&mut chunk).await?;
            chunk.truncate(n);
            Ok::<_, std::io::Error>((n != 0).then_some((chunk, file)))
        });
        Ok(Some(axum::body::Body::from_stream(input)))
    }
}
impl Host for View<'_> {
    fn streams(&mut self) -> Option<&mut super::super::streams::Streams> {
        Some(&mut self.streams)
    }
    fn budget(&mut self) -> &mut Budget {
        &mut self.budget
    }
    fn call(&mut self, frame: Frame) -> BoxFuture<'_, Result<Reply>> {
        Box::pin(async move {
            let method = match &frame {
                Frame::Fetch(f) => Some(matches!(f.method.as_str(), "GET" | "HEAD")),
                _ => None,
            };
            let result = self.authorized(frame).await;
            if let Some(read) = method {
                super::super::transport::recover(result, read, false, 0)
            } else {
                result
            }
        })
    }
}
impl View<'_> {
    async fn authorized(&mut self, frame: Frame) -> Result<Reply> {
        let Self { app, id, s, .. } = self;
        let r: &Resources = &app.runtime;
        if let Some(pg) = &s.pg {
            pg.external(&frame)?;
        }
        if matches!(
            frame,
            Frame::ViewBody { .. } | Frame::Body { .. } | Frame::Push { .. } | Frame::Finish { .. }
        ) {
            let check = async || -> Result<()> {
                r.check_scope(app)?;
                super::super::access::check_stamp(&r.db, id, s.access_revision, Some(s.generation)).await?;
                ensure!(app.store.policy().await?.revision == s.policy_revision, Changed);
                Ok(())
            };
            check().await?;
            let reply = match frame {
                Frame::ViewBody { id } => {
                    let spool = self.response.as_mut().context("not a browser response")?;
                    ensure!(
                        id != 0 && spool.file.is_none() && !self.streams.sinks.contains_key(&id),
                        "invalid response stream"
                    );
                    spool.writing = Some(id);
                    spool.file = Some(tokio::fs::File::from_std(
                        tokio::task::spawn_blocking(tempfile::tempfile).await??,
                    ));
                    Reply::Data(json!({}))
                }
                Frame::Push { id, length }
                    if self.response.as_ref().is_some_and(|r| r.writing == Some(id)) =>
                {
                    use tokio::io::AsyncWriteExt;
                    let bytes = self.streams.pushed.take().context("missing response bytes")?;
                    ensure!(bytes.len() == length, "invalid response part");
                    self.response
                        .as_mut()
                        .and_then(|r| r.file.as_mut())
                        .context("missing response file")?
                        .write_all(&bytes)
                        .await?;
                    Reply::Data(json!({}))
                }
                Frame::Finish { id, cancel }
                    if self.response.as_ref().is_some_and(|r| r.writing == Some(id)) =>
                {
                    ensure!(!cancel, "cancelled response");
                    self.response.as_mut().unwrap().writing = None;
                    Reply::Data(json!({}))
                }
                Frame::Body { id, cancel } => self.streams.read_frame(id, cancel).await?,
                Frame::Push { id, length } => self.streams.push(id, length).await?,
                Frame::Finish { id, cancel } => self.streams.finish(id, cancel).await?,
                _ => unreachable!(),
            };
            check().await?;
            return Ok(reply);
        }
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
        let policy = super::super::access::scoped_policy(&policy, &access);
        let access = super::super::access::effective(access, &policy);
        Ok(match frame {
            Frame::Db(input) => {
                ensure!(self.streams.sinks.is_empty(), "finish transfers before SQL");
                s.pg.as_mut().context("missing database binding")?.call(input).await?
            }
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
                let approved = super::super::net::endpoint(&self.sockets, &args)?;
                Reply::Tool(self.sockets.call_authorized(&app.vault, args, &approved).await?.to_string())
            }
            Frame::Fetch(mut f) => {
                ensure!(
                    f.upload.is_none() || self.response.as_ref().is_none_or(|r| r.writing != f.upload),
                    "duplicate upload handle"
                );
                ensure!(!super::super::net::authorize_fetch(&access, &mut f)?, "network approval required");
                if self.tool.is_none()
                    && s.http_post
                    && !s.read_only
                    && (f.method != "GET"
                        || !f.headers.is_empty()
                        || f.body.is_some()
                        || f.binary
                        || f.uses_secrets())
                {
                    let _guard = super::super::access::credential_use(app).await;
                    ensure!(app.store.policy().await?.revision == s.policy_revision, Changed);
                    self.streams.capacity(self.budget.policy().fetch_streams)?;
                    if !matches!(f.method.as_str(), "GET" | "HEAD") {
                        r.claim_generation(id, s).await?;
                    }
                    return self.streams.start(&app.vault, &f, |_| true, self.budget.policy(), 0).await;
                }
                ensure!(
                    f.method == "GET"
                        && f.headers.is_empty()
                        && f.body.is_none()
                        && f.upload.is_none()
                        && !f.uses_secrets(),
                    "only GET without headers, body or credentials is supported here"
                );
                https::check_url(&f.url)?;
                self.streams
                    .start(
                        &app.vault,
                        &f,
                        |url| https::check_url(url.as_str()).is_ok(),
                        self.budget.policy(),
                        0,
                    )
                    .await?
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

pub(super) async fn browser_response(
    app: &crate::UserScope,
    id: &str,
    s: &mut Snapshot,
    mut req: Execution,
) -> Result<(Output, Option<axum::body::Body>)> {
    req.live = true;
    req.args["bridge_stream"] = json!(true);
    let mut host = View {
        app,
        id,
        s,
        tool: None,
        budget: Budget::new(app.runtime.control.clone()),
        sockets: Default::default(),
        streams: Default::default(),
        response: Some(Default::default()),
    };
    let out = exchange::live(&mut host, req).await?;
    let body = if out.error.is_none() && out.fault.is_none() {
        host.response.take().unwrap().into_body().await?
    } else {
        None
    };
    Ok((out, body))
}
pub(super) async fn execute(
    app: &crate::UserScope,
    id: &str,
    s: &mut Snapshot,
    mut req: Execution,
) -> Result<Output> {
    req.live = true;
    exchange::live(
        &mut View {
            app,
            id,
            s,
            tool: None,
            budget: Budget::new(app.runtime.control.clone()),
            sockets: Default::default(),
            streams: Default::default(),
            response: None,
        },
        req,
    )
    .await
}

#[cfg(test)]
pub(super) async fn assert_shared_limits(app: &crate::UserScope, id: &str, s: &mut Snapshot) {
    let mut host = View {
        app,
        id,
        s,
        tool: None,
        budget: Budget::new(app.runtime.control.clone()),
        sockets: Default::default(),
        streams: Default::default(),
        response: None,
    };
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
        &mut View {
            app,
            id,
            s,
            tool: Some(tool),
            budget: Budget::new(app.runtime.control.clone()),
            sockets: Default::default(),
            streams: Default::default(),
            response: None,
        },
        req,
    )
    .await
}

#[cfg(test)]
mod stream_tests {
    use super::*;
    use crate::{
        runtime::{access, streams::CHUNK},
        test_app::TestApp,
    };
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    use unum_proto::{pods::PodSource, runtime::ResourcePolicy};
    #[tokio::test]
    async fn stream_slot_is_reusable_and_revocation_stops_body_delivery() -> Result<()> {
        let test = TestApp::new().await?;
        let app = &test.app;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let origin = format!("http://{}", listener.local_addr()?);
        let hits = Arc::new(AtomicUsize::new(0));
        let counter = hits.clone();
        let router = axum::Router::new().route(
            "/feed",
            axum::routing::get(move || {
                counter.fetch_add(1, Ordering::SeqCst);
                async { vec![42u8; CHUNK * 3] }
            }),
        );
        let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        let manifest = json!({"tools":{},"permissions":{"network":[origin]}});
        let src: PodSource = serde_json::from_value(
            json!({"id":"stream","revision":0,"title":"Streaming","files":{"server.js":"export default {fetch(){return Response.json(0)}}","capsule.json":manifest.to_string()}}),
        )?;
        app.runtime.put_pod(src, false).await?;
        let a = access::load(app, "stream").await?;
        let mut snapshot = Snapshot {
            pg: None,
            epoch: String::new(),
            revision: 1,
            generation: 0,
            access_revision: a.revision,
            policy_revision: app.store.policy().await?.revision,
            read_only: true,
            http_post: false,
            claimed: false,
            storage: Default::default(),
        };
        app.runtime.control.apply(1, ResourcePolicy { fetch_streams: 1, ..Default::default() });
        let mut view = View {
            app,
            id: "stream",
            s: &mut snapshot,
            tool: None,
            budget: Budget::new(app.runtime.control.clone()),
            sockets: Default::default(),
            streams: Default::default(),
            response: None,
        };
        let open = || {
            Frame::Fetch(Box::new(
                serde_json::from_value(json!({"url":format!("{origin}/feed"),"stream":true})).unwrap(),
            ))
        };
        let Reply::Data(first) = view.call(open()).await? else { panic!() };
        let id = first["stream"].as_u64().unwrap();
        let e = view.call(open()).await.err().unwrap().downcast::<unum_proto::runtime::RuntimeFault>()?;
        assert_eq!((e.code.as_str(), e.actual, e.limit), ("FETCH_STREAM_LIMIT", Some(2), Some(1)));
        assert_eq!(hits.load(Ordering::SeqCst), 1);
        view.call(Frame::Body { id, cancel: true }).await?;
        let Reply::Data(second) = view.call(open()).await? else { panic!() };
        let id = second["stream"].as_u64().unwrap();
        let Reply::Binary(bytes) = view.call(Frame::Body { id, cancel: false }).await? else { panic!() };
        assert!(!bytes.is_empty() && bytes.iter().all(|v| *v == 42));
        let mut revoked = a;
        revoked.network.insert(origin, "deny".into());
        access::save(app, "stream", revoked).await?;
        assert!(view.call(Frame::Body { id, cancel: false }).await.err().unwrap().is::<Changed>());
        assert_eq!(hits.load(Ordering::SeqCst), 2);
        server.abort();
        Ok(())
    }
}
