use crate::{
    agent::{CodeHost, Turn},
    chat::Answer,
    llm::{FunctionSpec, ToolSpec},
    policy::Decision,
};
use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use futures::TryStreamExt;
use object_store::{ObjectStore, aws::AmazonS3Builder, local::LocalFileSystem, path::Path};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{collections::BTreeMap, sync::Arc};
use unum_proto::{
    client::RequestKind,
    runtime::{Execution, Fetch, Frame, Grant, Output, WorkerMessage},
};

mod database;
pub(crate) mod pods;
mod project;
mod worker;
use worker::Worker;

pub struct Resources {
    pub(crate) store: Arc<dyn ObjectStore>,
    db: crate::db::Db,
}
fn key(area: &str, name: &str) -> Result<Path> {
    ensure!(
        !name.is_empty()
            && name.len() <= 110
            && name.chars().all(|c| c.is_alphanumeric() || "._- ".contains(c))
            && !name.starts_with('.')
            && !name.ends_with([' ', '.'])
            && name.trim() == name,
        "invalid object name"
    );
    Ok(Path::from(format!("unum/{area}/{}", hex::encode(name))))
}
impl Resources {
    pub async fn new(data: &std::path::Path, db: crate::db::Db) -> Result<Self> {
        let store: Arc<dyn ObjectStore> = if let Ok(bucket) = std::env::var("CORE_FILES_S3_BUCKET") {
            Arc::new(AmazonS3Builder::from_env().with_bucket_name(bucket).build()?)
        } else {
            let root = data.join("objects");
            std::fs::create_dir_all(&root)?;
            Arc::new(LocalFileSystem::new_with_prefix(root)?)
        };
        let r = Self { store, db };
        r.import_capsules().await?;
        Ok(r)
    }
    pub async fn list(&self, area: &str) -> Result<Vec<String>> {
        let mut stream = self.store.list(Some(&Path::from(format!("unum/{area}"))));
        let mut names = vec![];
        while let Some(item) = stream.try_next().await? {
            if let Some(s) = item.location.filename()
                && let Ok(bytes) = hex::decode(s)
                && let Ok(name) = String::from_utf8(bytes)
                && key(area, &name).ok().as_ref() == Some(&item.location)
            {
                names.push(name)
            }
        }
        names.sort();
        Ok(names)
    }
    pub async fn read(&self, area: &str, name: &str) -> Result<Vec<u8>> {
        let result =
            self.store.get(&key(area, name)?).await.map_err(|_| anyhow::anyhow!("object unavailable"))?;
        ensure!(result.meta.size <= 1024 * 1024, "object too large");
        Ok(result.bytes().await?.to_vec())
    }
}

const TOOLS: [&str; 15] = [
    "dry_run",
    "fetch",
    "runtime_run",
    "capsule_list",
    "capsule_create",
    "capsule_info",
    "capsule_read",
    "capsule_write",
    "capsule_edit",
    "capsule_delete_file",
    "capsule_validate",
    "pod_list",
    "pod_read",
    "pod_save",
    "pod_preview",
];
pub fn is_tool(name: &str) -> bool {
    TOOLS.contains(&name) || name.starts_with("capsule__")
}
pub fn specs() -> Vec<ToolSpec> {
    let string = json!({"type":"string"});
    let names = json!({"type":"array","items":string});
    let request = json!({"type":"object","properties":{"url":string,"credential":string},"required":["url"],"additionalProperties":false});
    let mut run = json!({"code":string,"read":names,"write":names,"fetch":{"type":"array","items":request},"args":{"type":"object"}});
    run["calls"] = json!({"type":"array","items":string,"maxItems":32,"description":"Exact tool names allowed in tools.call(name, args). Declare before running inline code; saved capsules use their manifest."});
    run["tests"] = string.clone();
    run["tool"] = string.clone();
    run["capsule"] = string.clone();

    let mut dry = run.clone();
    dry["tool_results"] = json!({"type":"object","additionalProperties":{"type":"array"},"description":"Mock return queues keyed by exact tool name (tool_search for tools.search). One value per call."});
    dry["inputs"] = json!({"type":"object","additionalProperties":string});
    dry["responses"] = json!({"type":"object","additionalProperties":{"type":"object","properties":{"status":{"type":"integer"},"body":string},"required":["status","body"]}});
    dry["storage"] = json!({"type":"object"});
    let pod_files = json!({"type":"object","required":["server.js"],"maxProperties":64,"additionalProperties":{"type":"string"}});
    let pod_requests = json!({"type":"array","minItems":1,"maxItems":6,"items":{"type":"object","properties":{"path":string,"method":{"enum":["GET","POST"]},"body":string,"content_type":{"enum":["application/json","text/plain"]}},"required":["method","path"],"additionalProperties":false}});
    let pod_id = json!({"type":"string","pattern":"^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$"});
    let forms = [
        (
            "Debug JavaScript or a saved capsule with mock inputs, responses and storage only. Optional tests: test('name',()=>assert(result===42)). Never commits.",
            dry,
            vec![],
        ),
        (
            "HTTPS request with optional Vault UUID (Bearer, OAuth or regional AWS SigV4). Unum handles approvals according to settings.",
            json!({"url":string,"credential":string,"save_to":string,"method":{"type":"string","enum":["GET","HEAD","POST","PUT","PATCH","DELETE"]},"body":string,"headers":{"type":"object","additionalProperties":string},"binary":{"type":"boolean"}}),
            vec!["url"],
        ),
        (
            "Run JavaScript code mode or a saved capsule. Inline: declare calls and use await tools.call(name,args). Read runtime skill first.",
            run,
            vec![],
        ),
        ("List capsules", json!({}), vec![]),
        (
            "Create an empty capsule. Read capsule-development first.",
            json!({"capsule":string}),
            vec!["capsule"],
        ),
        ("Inspect capsule manifest, revision and file paths", json!({"capsule":string}), vec!["capsule"]),
        ("Read capsule source", json!({"capsule":string,"path":string}), vec!["capsule", "path"]),
        (
            "Create or replace a file immediately",
            json!({"capsule":string,"path":string,"content":string,"revision":{"type":"integer"}}),
            vec!["capsule", "path", "content"],
        ),
        (
            "Replace one unique substring immediately",
            json!({"capsule":string,"path":string,"oldText":string,"newText":string,"revision":{"type":"integer"}}),
            vec!["capsule", "path", "oldText", "newText"],
        ),
        (
            "Remove a capsule source file",
            json!({"capsule":string,"path":string,"revision":{"type":"integer"}}),
            vec!["capsule", "path"],
        ),
        (
            "Check manifest, imports and exports without live access",
            json!({"capsule":string}),
            vec!["capsule"],
        ),
        ("List Pod summaries without source or private data", json!({}), vec![]),
        ("Read Pod source and revision, not private data", json!({"id":pod_id}), vec!["id"]),
        (
            "Create or replace Pod source with one-time user approval. Use exactly one: files (server.js default {async fetch(request,env){...}}, relative .js modules, public/ text assets via env.ASSETS.fetch, GET / opens, POST / JSON fields) or code ES module: export default async (fields, ctx) => htmlString. Initial fields={} is read-only; forms submit string fields. ctx.storage.get/set and private SQLite ctx.DB.prepare(sql).bind(...values).all()/first()/run(). Create tables on first submission, not on open. Test with pod_preview. ctx.capsuleNames is null unless separately authorized by the owner in settings (array of names only). Edits revoke all grants. Optional Flutter Web UI: public/app.html (body), public/app.css and public/app.js (classic JS, fetch local /api/ paths only); separate owner opt-in, incompatible with capsule names. No external services. Escape dynamic HTML. Native fallback: h1, h2, p, ul/li, strong, form, named text or hidden input, button with name/value.",
            json!({
                "id":pod_id,
                "title":{"type":"string","minLength":1,"maxLength":100},
                "revision":{"type":"integer","minimum":0,"description":"0 for new; exact current revision for edits"},
                "files":pod_files,"code":{"type":"string","minLength":1,"description":"Complete ES module, up to 128 KiB"}
            }),
            vec!["id", "title", "revision"],
        ),
        (
            "Test unsaved Pod code or files (same as pod_save) from empty storage and SQLite, without any grants. Returns initial HTML followed by views for up to five simulated form submissions. Empty fields reopen read-only. For files, use requests instead of steps for ordered HTTP responses. No installed Pod or user data is accessed.",
            json!({"files":pod_files,"requests":pod_requests,"code":{"type":"string","minLength":1},"steps":{"type":"array","maxItems":5,"items":{"type":"object","additionalProperties":{"type":"string"}}}}),
            vec![],
        ),
    ];
    TOOLS.into_iter().zip(forms).map(|(name,(description,properties,required))|{
        let mut parameters=json!({"type":"object","properties":properties,"required":required,"additionalProperties":false});
        if matches!(name,"pod_save"|"pod_preview") {
            parameters["oneOf"]=json!([{"required":["code"]},{"required":["files"]}]);
        }
        if name=="pod_preview" {
            parameters["not"]=json!({"anyOf":[{"required":["steps","requests"]},{"required":["code","requests"]}]});
        }
        ToolSpec{kind:"function",function:FunctionSpec{name:name.into(),description:description.into(),parameters}}
    }).collect()
}
#[derive(Serialize, Deserialize, Default)]
#[serde(default, deny_unknown_fields)]
struct Script {
    code: String,
    tests: String,
    read: Vec<String>,
    write: Vec<String>,
    fetch: Vec<Grant>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    calls: Vec<String>,
    args: Value,
}
#[derive(Serialize, Deserialize)]
struct Capsule {
    script: Script,
    storage: BTreeMap<String, Value>,
}
async fn allowed(turn: &Turn<'_>, name: &str) -> Result<Decision> {
    let current = turn.store.policy().await?;
    let decision = crate::policy::decide(&current, name, None, false, false, &Value::Null);
    ensure!(decision != Decision::Deny, "policy denies {name}");
    Ok(decision)
}
async fn approve(turn: &Turn<'_>, name: &str, arguments: Value) -> Result<()> {
    let summary = match name {
        "pod_save" => format!(
            "{} Pod {} ({}). This code can read private Pod storage and change it on POST. Saving resets all Pod permissions; browser execution needs separate approval.",
            if arguments["revision"] == 0 { "Create" } else { "Update" },
            arguments["title"],
            arguments["id"]
        ),
        "runtime_run" => {
            let s = &arguments["script"];
            format!(
                "Read: {} · Write: {} · HTTPS scopes: {} · Tools: {}. GET/HEAD may run within scope. Other methods may require separate approval.",
                s["read"],
                s["write"],
                s["fetch"],
                s.get("calls").unwrap_or(&json!([]))
            )
        }
        "fetch" => format!(
            "Send {} to {}{}",
            arguments["method"].as_str().unwrap_or("GET"),
            arguments["url"].as_str().unwrap_or_default(),
            if arguments["credential"].is_string() { " with Vault authentication" } else { "" }
        ),

        _ => format!("{name}: review this one-time request and its data access"),
    };
    ensure!(
        matches!(
            turn.conv
                .ask(RequestKind::Approval {
                    tool: name.into(),
                    arguments,
                    summary,
                    remember_chat: false,
                    remember_service: false,
                    action: None
                })
                .await,
            Some(Answer::Approved)
        ),
        "request not approved; do not retry"
    );
    tracing::info!(tool = name, "approved runtime operation");
    Ok(())
}
fn field<'a>(args: &'a Value, k: &str) -> Result<&'a str> {
    args[k].as_str().context("missing string argument")
}
pub(crate) async fn call(
    host: &mut CodeHost<'_>,
    turn: &Turn<'_>,
    name: &str,
    args: &Value,
) -> Result<String> {
    if let Some((capsule, tool)) = name.strip_prefix("capsule__").and_then(|s| s.split_once("__")) {
        let ask = allowed(turn, "runtime_run").await? == Decision::Ask;
        return run(host, turn, "runtime_run", json!({"capsule":capsule,"tool":tool,"args":args}), ask, None)
            .await;
    }
    if matches!(name, "pod_save" | "pod_preview") {
        ensure!(
            args.get("code").is_some() ^ args.get("files").is_some(),
            "supply exactly one of code or files"
        );
    }
    if name == "pod_save" {
        ensure!(!turn.conv.unattended(), "scheduled runs cannot save Pods");
    }
    let mut ask = allowed(turn, name).await? == Decision::Ask;
    let r = turn.runtime;
    if matches!(name, "runtime_run" | "dry_run") {
        return run(host, turn, name, args.clone(), ask, None).await;
    }
    // A download also needs permission to write its destination.
    if name == "fetch" && args.get("save_to").is_some() {
        ask |= allowed(turn, "file_send").await? == Decision::Ask;
    }
    if ask {
        approve(turn, name, args.clone()).await?;
    }
    let out = match name {
        "pod_preview" => pods::preview(args).await?,
        "pod_list" => json!(r.pods().await?),
        "pod_read" => json!(r.pod_source(field(args, "id")?).await?),
        "pod_save" => json!(r.put_pod(serde_json::from_value(args.clone())?).await?),
        "capsule_list" => json!(r.capsule_names().await?),
        "fetch" => {
            let mut data = args.clone();
            let save = data.as_object_mut().context("request")?.remove("save_to");
            let req: Fetch = serde_json::from_value(data)?;
            if let Some(save) = save {
                let dest = save.as_str().context("filename")?;
                key("files", dest)?;
                let response = turn.vault.download(&req).await?;
                let bytes = axum::body::to_bytes(response, unum_proto::client::MAX_FILE_BYTES).await?;
                let file = turn.server.attachments.stage(dest, bytes.to_vec()).await?;
                turn.conv.show_attachments(std::slice::from_ref(&file)).await?;
                json!(file)
            } else {
                json!(turn.vault.fetch(&req).await?)
            }
        }
        n if n.starts_with("capsule_") => r.manage(n, args).await?,
        _ => bail!("unknown tool"),
    };
    Ok(out.to_string())
}
fn in_scope(grant: &Grant, url: &reqwest::Url) -> bool {
    let Ok(base) = reqwest::Url::parse(&grant.url) else { return false };
    base.scheme() == "https"
        && base.origin() == url.origin()
        && base.username().is_empty()
        && base.password().is_none()
        && base.fragment().is_none()
        && url.username().is_empty()
        && url.password().is_none()
        && url.fragment().is_none()
        && !url.path().contains(['%', ';'])
        && (base.path() == url.path() || (base.path().ends_with('/') && url.path().starts_with(base.path())))
        && (base.query().is_none() || base.query() == url.query())
}
async fn input_path(turn: &Turn<'_>, name: &str) -> Result<Path> {
    let file = turn.server.attachments.get(turn.conv.id, name.parse()?).await?;
    Ok(crate::attachments::key(file.id))
}

async fn exchange(host: &mut CodeHost<'_>, turn: &Turn<'_>, req: Execution, s: &Script) -> Result<Output> {
    // Never trust a guest's trace when deciding if a request can transmit private inputs.
    let mut sensitive = !s.read.is_empty() || !req.storage.is_empty();
    let mut worker = Worker::start(req).await?;
    for _ in 0..65 {
        let frame = match worker.next().await? {
            WorkerMessage::Done(out) => return Ok(*out),
            WorkerMessage::Call(frame) => frame,
        };
        let reply = match frame {
            Frame::Search(query) => json!({"value":host.search(&query)?}),
            Frame::Tool { name, arguments } => {
                ensure!(s.calls.contains(&name), "undeclared tool: {name}; declare exact names in calls");
                sensitive = true;
                let value = Box::pin(host.invoke(&name, arguments)).await?;
                json!({"value":value})
            }
            Frame::Read { name, offset, length } => {
                ensure!(s.read.contains(&name) && length <= 512 * 1024, "unapproved file or invalid length");
                let path = input_path(turn, &name).await?;
                let size = turn.runtime.store.head(&path).await?.size;
                let bytes = if offset >= size || length == 0 {
                    String::new()
                } else {
                    STANDARD.encode(
                        turn.runtime
                            .store
                            .get_range(&path, offset..offset.saturating_add(length).min(size))
                            .await?,
                    )
                };
                json!({"body":bytes})
            }
            Frame::Fetch(mut f) => {
                let decision = allowed(turn, "fetch").await?;
                let url = reqwest::Url::parse(&f.url)?;
                let mut grants = s.fetch.iter().filter(|g| {
                    in_scope(g, &url)
                        && (g.methods.is_empty() || g.methods.contains(&f.method))
                        && (f.credential.is_none() || g.credential == f.credential)
                });
                let grant = grants.next().context("outside approved URL scope")?;
                ensure!(grants.all(|g| g.credential == grant.credential), "ambiguous credential scope");
                f.credential = grant.credential;
                if decision == Decision::Ask
                    && (sensitive
                        || !matches!(f.method.as_str(), "GET" | "HEAD")
                        || f.body.is_some()
                        || !f.headers.is_empty())
                {
                    approve(turn, "fetch", json!(f)).await?;
                }
                sensitive |= f.credential.is_some();
                json!(turn.vault.fetch(&f).await?)
            }
        };
        worker.send(serde_json::to_vec(&reply)?).await?;
    }
    bail!("too many runtime operations")
}

#[test]
fn scopes_are_segment_and_origin_bound() {
    let g = Grant { methods: vec![], url: "https://example.org/v1/".into(), credential: None };
    for (url, ok) in [
        ("https://example.org/v1/a?page=2", true),
        ("https://example.org/v10/a", false),
        ("https://other.example/v1/", false),
        ("https://example.org/v1/../a", false),
        ("https://example.org/v1/a%2Fb", false),
    ] {
        assert_eq!(in_scope(&g, &url.parse().unwrap()), ok);
    }
}
pub fn script_digest(script: &Value) -> String {
    use sha2::{Digest, Sha256};
    hex::encode(Sha256::digest(script.to_string()))
}
pub(crate) async fn scheduled(
    host: &mut CodeHost<'_>,
    turn: &Turn<'_>,
    name: &str,
    tool: Option<String>,
    args: Value,
    digest: &str,
) -> Result<String> {
    let ask = allowed(turn, "runtime_run").await? == Decision::Ask;
    run(host, turn, "runtime_run", json!({"capsule":name,"tool":tool,"args":args}), ask, Some(digest)).await
}
async fn run(
    host: &mut CodeHost<'_>,
    turn: &Turn<'_>,
    name: &str,
    mut data: Value,
    mut ask: bool,
    digest: Option<&str>,
) -> Result<String> {
    let dry = name == "dry_run";
    if dry && ask {
        approve(turn, name, data.clone()).await?;
    }
    let r = turn.runtime;
    let obj = data.as_object_mut().context("run request")?;
    // Extract fixtures before resolving saved code. Never copy live grants or state into a simulation.
    let mock = if dry {
        let mut fixtures = json!({"code":""});
        for k in ["inputs", "responses", "storage", "tests", "tool_results"] {
            if let Some(v) = obj.remove(k) {
                fixtures[k] = v;
            }
        }
        Some(serde_json::from_value::<Execution>(fixtures)?)
    } else {
        None
    };
    let capsule_name = obj.remove("capsule");
    let mut original = None;
    let mut modules = BTreeMap::new();
    let mut selected = None;
    let mut capsule = if let Some(name) = &capsule_name {
        let snapshot = r.snapshot(name.as_str().context("capsule name")?).await?;
        selected =
            obj.remove("tool").filter(|v| !v.is_null()).map(serde_json::from_value::<String>).transpose()?;
        if let Some(tool) = &selected {
            if !dry {
                ask |= allowed(turn, &format!("capsule__{}__{tool}", name.as_str().context("name")?)).await?
                    == Decision::Ask;
            }
            modules = snapshot.modules();
        }
        original = Some(snapshot.generation.clone());
        ensure!(obj.keys().all(|k| k == "args"), "cannot change installed grants");
        let script = snapshot.script(selected.as_deref(), obj.get("args").unwrap_or(&json!({})), false)?;
        if let Some(expected) = digest {
            let (actual, pins) = r.review(&snapshot, selected.as_deref(), &script).await?;
            ensure!(actual == expected, "Capsule changed. Review and save the task again.");
            host.pins = Some(pins);
        } else if let Some(pins) = &host.pins {
            let key = format!(
                "capsule__{}__{}",
                name.as_str().context("capsule name")?,
                selected.as_deref().context("missing tool")?
            );
            ensure!(
                pins.get(&key) == Some(&snapshot.digest(selected.as_deref())?),
                "Capsule changed. Review and save the task again."
            );
        }
        Capsule { script, storage: snapshot.storage }
    } else {
        ensure!(
            !obj.contains_key("skill") && !obj.contains_key("script"),
            "use a capsule, not a skill script"
        );
        Capsule { script: serde_json::from_value(data.clone())?, storage: Default::default() }
    };
    let s = &capsule.script;
    ensure!(
        !s.code.is_empty()
            && s.code.len() <= 128 * 1024
            && s.read.len() <= 8
            && s.write.len() <= 8
            && s.fetch.len() <= 4
            && s.calls.len() <= 32,
        "invalid script or too many grants"
    );
    if let Some(mut req) = mock {
        ensure!(req.pod_db.is_none(), "pod DB unavailable in dry runs");
        req.modules = modules;
        req.code = s.code.clone();
        if req.tests.is_empty() {
            req.tests = s.tests.clone();
        }
        req.args = data.get("args").unwrap_or(&s.args).clone();
        ensure!(serde_json::to_vec(&req)?.len() <= 2 * 1024 * 1024, "snapshot too large");
        ensure!(!req.live, "dry runs cannot make live requests");
        let has_tests = !req.tests.trim().is_empty();
        let WorkerMessage::Done(out) = Worker::start(req).await?.next().await? else {
            bail!("unexpected host call during dry run")
        };
        let ok = out.error.is_none()
            && out.tests.iter().all(|t| t.error.is_none())
            && (!has_tests || !out.tests.is_empty());
        return Ok(json!({"dry_run":true,"ok":ok,"output":out}).to_string());
    }
    host.validate(&s.calls)?;
    if let Some(name) = capsule_name.as_ref().and_then(Value::as_str) {
        host.enter(name)?;
    }
    for (used, tool) in [
        (!s.read.is_empty(), "file_read"),
        (!s.write.is_empty(), "file_send"),
        (!s.fetch.is_empty(), "fetch"),
    ] {
        if used {
            // Check every grant even if another one already requires approval.
            ask |= allowed(turn, tool).await? == Decision::Ask;
        }
    }
    for file in s.read.iter().chain(&s.write) {
        key("files", file)?;
    }
    let args = data.get("args").unwrap_or(&s.args);
    if ask {
        approve(
            turn,
            "runtime_run",
            json!({"capsule":capsule_name,"tool":selected,"script":s,"modules":modules,"args":args}),
        )
        .await?;
    }
    let stored_keys = capsule.storage.len();
    let mut req = Execution {
        pod_db: None,
        modules,
        live: true,
        tests: String::new(),
        code: s.code.clone(),
        inputs: Default::default(),
        args: args.clone(),
        storage: std::mem::take(&mut capsule.storage),
        responses: Default::default(),
        tool_results: Default::default(),
    };
    for name in &s.read {
        let path = input_path(turn, name).await?;
        let meta = r.store.head(&path).await?;
        if meta.size <= 512 * 1024
            && let Ok(text) = String::from_utf8(r.store.get(&path).await?.bytes().await?.to_vec())
        {
            req.inputs.insert(name.clone(), text);
        }
    }
    ensure!(serde_json::to_vec(&req)?.len() <= 2 * 1024 * 1024, "snapshot too large");
    let out = tokio::time::timeout(std::time::Duration::from_secs(145), exchange(host, turn, req, s))
        .await
        .map_err(|_| {
            turn.conv.cancel_requests();
            anyhow::anyhow!("live execution timed out")
        })??;
    if let Some(error) = out.error {
        bail!("{error}")
    }
    ensure!(
        out.files.keys().chain(out.binary_files.keys()).all(|k| s.write.contains(k)),
        "unapproved output file"
    );
    let binary =
        out.binary_files.iter().map(|(k, v)| Ok((k, STANDARD.decode(v)?))).collect::<Result<Vec<_>>>()?;
    if let Some(name) = capsule_name {
        let name = name.as_str().context("capsule name")?;
        r.commit_storage(name, original.as_deref().context("missing snapshot")?, &out.storage).await?;
        // Capsule metadata exposes the key count, not values or execution generations.
        if stored_keys != out.storage.len() {
            r.db.changed("capsules");
        }
    }
    for (name, bytes) in binary
        .into_iter()
        .map(|(k, v)| (k.as_str(), v))
        .chain(out.files.iter().map(|(k, v)| (k.as_str(), v.as_bytes().to_vec())))
    {
        let file = turn.server.attachments.stage(name, bytes).await?;
        turn.conv.show_attachments(&[file]).await?;
    }
    let response = json!({"result":out.result,"log":out.log,"files":out.files.keys().chain(out.binary_files.keys()).collect::<Vec<_>>()});
    Ok(response.to_string())
}
