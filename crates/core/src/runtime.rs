use crate::{
    agent::Turn,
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

mod worker;
use worker::Worker;

pub struct Resources {
    pub(crate) store: Arc<dyn ObjectStore>,
    capsules: tokio::sync::Mutex<()>,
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
    pub fn new(data: &std::path::Path) -> Result<Self> {
        let store: Arc<dyn ObjectStore> = if let Ok(bucket) = std::env::var("CORE_FILES_S3_BUCKET") {
            Arc::new(AmazonS3Builder::from_env().with_bucket_name(bucket).build()?)
        } else {
            let root = data.join("objects");
            std::fs::create_dir_all(&root)?;
            Arc::new(LocalFileSystem::new_with_prefix(root)?)
        };
        Ok(Self { store, capsules: Default::default() })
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
    pub async fn write(&self, area: &str, name: &str, data: Vec<u8>) -> Result<()> {
        ensure!(data.len() <= 1024 * 1024, "object too large");
        self.store.put(&key(area, name)?, data.into()).await?;
        Ok(())
    }
    pub async fn stream(
        &self,
        name: &str,
        headers: &axum::http::HeaderMap,
    ) -> Result<axum::response::Response> {
        crate::file_response::serve(&*self.store, &key("files", name)?, headers, "application/octet-stream")
            .await
    }
    pub async fn upload(&self, name: &str, body: axum::body::Body) -> Result<usize> {
        use tokio::io::AsyncWriteExt;
        let mut writer = object_store::buffered::BufWriter::with_capacity(
            self.store.clone(),
            key("files", name)?,
            8 * 1024 * 1024,
        )
        .with_max_concurrency(2);
        let mut stream = body.into_data_stream();
        let mut size = 0;
        let copy = async {
            while let Some(chunk) = stream.try_next().await? {
                size += chunk.len();
                ensure!(size <= 128 * 1024 * 1024, "maximum file size is 128 MiB");
                writer.put(chunk).await?;
            }
            writer.shutdown().await?;
            Ok(size)
        }
        .await;
        if copy.is_err() {
            let _ = writer.abort().await;
        }
        copy
    }
    pub async fn capsule_info(&self, name: &str) -> Result<Value> {
        let capsule: Capsule = serde_json::from_slice(&self.read("capsules", name).await?)?;
        Ok(json!({"name":name,"script":capsule.script,"stored_keys":capsule.storage.len()}))
    }
    pub async fn remove_capsule(&self, name: &str, reset: bool) -> Result<()> {
        let _guard = self.capsules.lock().await;
        if reset {
            let mut capsule: Capsule = serde_json::from_slice(&self.read("capsules", name).await?)?;
            capsule.storage.clear();
            self.write("capsules", name, serde_json::to_vec(&capsule)?).await?;
        } else {
            self.store.delete(&key("capsules", name)?).await?;
        }
        Ok(())
    }
    pub async fn remove(&self, name: &str) -> Result<()> {
        self.store.delete(&key("files", name)?).await?;
        Ok(())
    }
}

const TOOLS: [&str; 8] = [
    "dry_run",
    "files_list",
    "files_read",
    "files_write",
    "fetch",
    "runtime_run",
    "capsule_save",
    "capsule_list",
];
pub fn is_tool(name: &str) -> bool {
    TOOLS.contains(&name)
}
pub fn specs() -> Vec<ToolSpec> {
    let string = json!({"type":"string"});
    let names = json!({"type":"array","items":string});
    let request = json!({"type":"object","properties":{"url":string,"credential":string},"required":["url"],"additionalProperties":false});
    let mut run = json!({"code":string,"read":names,"write":names,"fetch":{"type":"array","items":request},"args":{"type":"object"}});
    run["tests"] = string.clone();
    let mut save = run.clone();
    save["name"] = string.clone();
    run["capsule"] = string.clone();
    run["skill"] = string.clone();
    run["script"] = string.clone();
    let mut dry = run.clone();
    dry["inputs"] = json!({"type":"object","additionalProperties":string});
    dry["responses"] = json!({"type":"object","additionalProperties":{"type":"object","properties":{"status":{"type":"integer"},"body":string},"required":["status","body"]}});
    dry["storage"] = json!({"type":"object"});
    let forms = [
        (
            "Debug JavaScript or a saved capsule with mock inputs, responses and storage only. Optional tests: test('name',()=>assert(result===42)). Never commits.",
            dry,
            vec![],
        ),
        ("List shared files", json!({}), vec![]),
        ("Read shared UTF-8 file", json!({"name":string}), vec!["name"]),
        ("Write shared UTF-8 file", json!({"name":string,"text":string}), vec!["name", "text"]),
        (
            "HTTPS request with optional Vault UUID (Bearer, OAuth or regional AWS SigV4). Unum handles approvals according to settings.",
            json!({"url":string,"credential":string,"save_to":string,"method":{"type":"string","enum":["GET","HEAD","POST","PUT","PATCH","DELETE"]},"body":string,"headers":{"type":"object","additionalProperties":string},"binary":{"type":"boolean"}}),
            vec!["url"],
        ),
        (
            "Run a plain JavaScript async function body (code), saved capsule (capsule), or skill + script. Read runtime skill first.",
            run,
            vec![],
        ),
        (
            "Install or replace a JavaScript capsule with fixed grants. Resets private storage.",
            save,
            vec!["name", "code"],
        ),
        ("List installed capsules", json!({}), vec![]),
    ];
    TOOLS.into_iter().zip(forms).map(|(name,(description,properties,required))|ToolSpec{kind:"function",function:FunctionSpec{name,description,parameters:json!({"type":"object","properties":properties,"required":required,"additionalProperties":false})}}).collect()
}
#[derive(Serialize, Deserialize, Default)]
#[serde(default, deny_unknown_fields)]
struct Script {
    code: String,
    tests: String,
    read: Vec<String>,
    write: Vec<String>,
    fetch: Vec<Grant>,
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
        "runtime_run" => {
            let s = &arguments["script"];
            format!(
                "Read: {} · Write: {} · HTTPS scopes: {}. GET/HEAD may run within scope. Other methods may require separate approval.",
                s["read"], s["write"], s["fetch"]
            )
        }
        "fetch" => format!(
            "Send {} to {}{}",
            arguments["method"].as_str().unwrap_or("GET"),
            arguments["url"].as_str().unwrap_or_default(),
            if arguments["credential"].is_string() { " with Vault authentication" } else { "" }
        ),
        "capsule_save" => {
            "Install or replace this capsule? Replacement clears its private storage.".to_string()
        }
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
pub async fn call(turn: &Turn<'_>, name: &str, args: &Value) -> Result<String> {
    let mut ask = allowed(turn, name).await? == Decision::Ask;
    let r = turn.runtime;
    if matches!(name, "runtime_run" | "dry_run") {
        return run(turn, name, args.clone(), ask, None).await;
    }
    // A download also needs permission to write its destination.
    if name == "fetch" && args.get("save_to").is_some() {
        ask |= allowed(turn, "files_write").await? == Decision::Ask;
    }
    if ask {
        approve(turn, name, args.clone()).await?;
    }
    let out = match name {
        "files_list" => json!(r.list("files").await?),
        "capsule_list" => json!(r.list("capsules").await?),
        "files_read" => json!(String::from_utf8(r.read("files", field(args, "name")?).await?)?),
        "files_write" => {
            r.write("files", field(args, "name")?, field(args, "text")?.as_bytes().to_vec()).await?;
            json!("saved")
        }
        "fetch" => {
            let mut data = args.clone();
            let save = data.as_object_mut().context("request")?.remove("save_to");
            let req: Fetch = serde_json::from_value(data)?;
            if let Some(save) = save {
                let dest = save.as_str().context("filename")?;
                key("files", dest)?;
                let response = turn.vault.download(&req).await?;
                let size = r.upload(dest, response).await?;
                json!({"file":dest,"bytes":size})
            } else {
                json!(turn.vault.fetch(&req).await?)
            }
        }
        "capsule_save" => {
            let mut data = args.clone();
            data.as_object_mut().context("capsule")?.remove("name");
            let script: Script = serde_json::from_value(data)?;
            ensure!(!script.code.is_empty(), "missing code");
            let _guard = r.capsules.lock().await;
            r.write(
                "capsules",
                field(args, "name")?,
                serde_json::to_vec(&Capsule { script, storage: Default::default() })?,
            )
            .await?;
            json!("installed")
        }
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
async fn exchange(turn: &Turn<'_>, req: Execution, s: &Script) -> Result<Output> {
    // Never trust a guest's trace when deciding if a request can transmit private inputs.
    let mut sensitive = !s.read.is_empty() || !req.storage.is_empty();
    let mut worker = Worker::start(req).await?;
    for _ in 0..65 {
        let frame = match worker.next().await? {
            WorkerMessage::Done(out) => return Ok(*out),
            WorkerMessage::Call(frame) => frame,
        };
        let reply = match frame {
            Frame::Read { name, offset, length } => {
                ensure!(s.read.contains(&name) && length <= 512 * 1024, "unapproved file or invalid length");
                let path = key("files", &name)?;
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
                    in_scope(g, &url) && (f.credential.is_none() || g.credential == f.credential)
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
    let g = Grant { url: "https://example.org/v1/".into(), credential: None };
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
pub async fn scheduled(turn: &Turn<'_>, name: &str, args: Value, digest: &str) -> Result<String> {
    let ask = allowed(turn, "runtime_run").await? == Decision::Ask;
    run(turn, "runtime_run", json!({"capsule":name,"args":args}), ask, Some(digest)).await
}
async fn run(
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
        for k in ["inputs", "responses", "storage", "tests"] {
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
    let mut capsule = if let Some(name) = &capsule_name {
        let bytes = r.read("capsules", name.as_str().context("capsule name")?).await?;
        let installed = serde_json::from_slice::<Capsule>(&bytes)?;
        if let Some(expected) = digest {
            ensure!(
                script_digest(&json!(installed.script)) == expected,
                "Capsule changed. Review and save the task again."
            );
        }
        original = Some(bytes);
        ensure!(obj.keys().all(|k| k == "args"), "cannot change installed grants");
        installed
    } else {
        if let Some(skill) = obj.remove("skill") {
            let decision = allowed(turn, "skill_read").await?;
            if dry && decision == Decision::Ask {
                approve(turn, "skill_read", json!({"name":skill,"file":obj.get("script")})).await?;
            }
            // For live runs the approval card includes the resolved script.
            ask |= decision == Decision::Ask;
            let s = turn
                .skills
                .by_name(skill.as_str().context("skill name")?)
                .await?
                .filter(|s| s.summary.enabled)
                .context("skill unavailable")?;
            let path = obj.remove("script").context("script path")?;
            let f = s.files.iter().find(|f| path == f.path).context("script not found")?;
            ensure!(!obj.contains_key("code"), "choose code or a script");
            obj.insert("code".into(), json!(f.content));
        }
        Capsule { script: serde_json::from_value(data.clone())?, storage: Default::default() }
    };
    let s = &capsule.script;
    ensure!(
        !s.code.is_empty()
            && s.code.len() <= 128 * 1024
            && s.read.len() <= 8
            && s.write.len() <= 8
            && s.fetch.len() <= 4,
        "invalid script or too many grants"
    );
    if let Some(mut req) = mock {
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
    for (used, tool) in [
        (!s.read.is_empty(), "files_read"),
        (!s.write.is_empty(), "files_write"),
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
        approve(turn, "runtime_run", json!({"capsule":capsule_name,"script":s,"args":args})).await?;
    }
    let mut req = Execution {
        live: true,
        tests: String::new(),
        code: s.code.clone(),
        inputs: Default::default(),
        args: args.clone(),
        storage: std::mem::take(&mut capsule.storage),
        responses: Default::default(),
    };
    for name in &s.read {
        let meta = r.store.head(&key("files", name)?).await?;
        if meta.size <= 512 * 1024
            && let Ok(text) = String::from_utf8(r.read("files", name).await?)
        {
            req.inputs.insert(name.clone(), text);
        }
    }
    ensure!(serde_json::to_vec(&req)?.len() <= 2 * 1024 * 1024, "snapshot too large");
    let out = tokio::time::timeout(std::time::Duration::from_secs(145), exchange(turn, req, s))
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
        let _guard = r.capsules.lock().await;
        ensure!(Some(r.read("capsules", name).await?) == original, "capsule changed during execution");
        capsule.storage = out.storage;
        let bytes = serde_json::to_vec(&capsule)?;
        r.write("capsules", name, bytes).await?;
    }
    for (k, v) in binary {
        r.write("files", k, v).await?;
    }
    for (k, v) in &out.files {
        r.write("files", k, v.as_bytes().to_vec()).await?;
    }
    let response = json!({"result":out.result,"log":out.log,"files":out.files.keys().chain(out.binary_files.keys()).collect::<Vec<_>>()});
    Ok(response.to_string())
}
