//! A broken manifest must not prevent inspection, repair or unrelated tools from running.
use super::{database::Snapshot, *};
use uuid::Uuid;

pub(super) fn initial_files() -> BTreeMap<String, String> {
    BTreeMap::from([("capsule.json".into(), r#"{"tools":{}}"#.into())])
}

// Source budget is independent of the escaped review card and worker IPC frame.
// Charge paths and separators too, so even empty files consume budget.
pub(super) const SOURCE_BYTES: usize = 2 * limits::MIB;

pub(super) fn check_sources(files: &BTreeMap<String, String>) -> Result<()> {
    if let Some(raw) = files.get("capsule.json")
        && let Ok(root) = serde_json::from_str(raw)
    {
        reject_state(&root)?;
    }
    let mut bytes = 0;
    for (path, text) in files {
        ensure!(!text.contains('\0'), "invalid file");
        bytes += path.len() + text.len() + 6; // "path":"text",
        unum_proto::runtime::RuntimeFault::check_bytes("CAPSULE_SOURCE_LIMIT", bytes, SOURCE_BYTES)?;
    }
    Ok(())
}

pub(super) fn ident(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 26
        && !s.contains("__")
        && !s.ends_with('_')
        && !s.starts_with('_')
        && s.bytes().all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-'))
}
fn path(s: &str) -> Result<&str> {
    let s = s.strip_prefix("./").unwrap_or(s);
    ensure!(
        s.len() <= 240
            && s.split('/').all(|p| !p.is_empty()
                && !p.starts_with('.')
                && p.bytes().all(|c| c.is_ascii_alphanumeric() || b"-_.".contains(&c))),
        "invalid capsule path: {s}"
    );
    Ok(s)
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(super) struct Definition {
    #[serde(default)]
    pub view: bool,
    description: String,
    entry: String,
    export: Option<String>,
    pub input_schema: Value,
    tests: Option<String>,
    #[serde(default)]
    pub read: Vec<String>,
    #[serde(default)]
    pub write: Vec<String>,
    #[serde(default)]
    pub fetch: Vec<Grant>,
    #[serde(default)]
    pub calls: Vec<String>,
}
/// A tool and every capsule tool it can reach, pinned to their current source.
pub(super) struct Review {
    pub digest: String,
    pub pins: BTreeMap<String, String>,
    pub scripts: Vec<Script>,
}
impl Snapshot {
    pub(super) fn digest(&self, tool: Option<&str>) -> Result<String> {
        if tool.is_none() && !self.files.contains_key("capsule.json") && self.files.len() == 1 {
            return Ok(script_digest(&json!(self.legacy()?)));
        }
        Ok(script_digest(&json!([tool, self.files])))
    }
}
fn reject_state(root: &Value) -> Result<()> {
    for key in [
        "database",
        "storage",
        "kv",
        "sql",
        "db",
        "DB",
        "postgres",
        "postgresql",
        "pg",
        "pg_host",
        "db_image",
        "generation",
    ] {
        ensure!(root.get(key).is_none(), "capsule.json {key} is unsupported; capsules are stateless");
    }
    Ok(())
}
#[test]
fn rejects_state_declarations_even_when_disabled() {
    for key in ["database", "storage", "sql", "kv", "db"] {
        for value in [json!(false), json!(true), Value::Null] {
            let files =
                BTreeMap::from([("capsule.json".into(), json!({(key):value,"tools":{}}).to_string())]);
            assert!(manifest(&files).unwrap_err().to_string().contains("stateless"));
        }
    }
}
pub(super) fn manifest(files: &BTreeMap<String, String>) -> Result<BTreeMap<String, Value>> {
    let root: Value = serde_json::from_str(files.get("capsule.json").context("missing capsule.json")?)
        .context("invalid capsule.json")?;
    reject_state(&root)?;
    if let Some(permissions) = root.get("permissions") {
        super::access::Requests::deserialize(permissions).context("invalid capsule.json permissions")?;
    }
    serde_json::from_value(root["tools"].clone()).context("expected capsule.json tools map")
}
pub(super) fn definition(files: &BTreeMap<String, String>, name: &str, value: Value) -> Result<Definition> {
    ensure!(ident(name), "invalid tool name");
    let d: Definition = serde_json::from_value(value)?;
    ensure!(
        d.description.len() <= 1024
            && d.input_schema["type"] == "object"
            && d.input_schema.to_string().len() <= 8192,
        "expected description and object inputSchema"
    );
    ensure!(d.entry.ends_with(".js") && files.contains_key(path(&d.entry)?), "missing entry {}", d.entry);
    ensure!(
        d.fetch.iter().all(|g| !g.methods.is_empty()
            && g.methods
                .iter()
                .all(|m| matches!(m.as_str(), "GET" | "HEAD" | "POST" | "PUT" | "PATCH" | "DELETE"))),
        "fetch grants require explicit methods"
    );
    Ok(d)
}
impl Snapshot {
    pub(super) fn script(&self, tool: Option<&str>, args: &Value, validate: bool) -> Result<Script> {
        let Some(tool) = tool else {
            ensure!(!self.files.contains_key("capsule.json"), "select a capsule tool");
            ensure!(!self.has_view, "no capsule tool declared");
            return self.legacy();
        };
        let d = definition(
            &self.files,
            tool,
            manifest(&self.files)?.remove(tool).context("unknown capsule tool")?,
        )?;
        d.script(&self.files, args, validate)
    }
}
impl Definition {
    pub(super) fn script(
        self,
        files: &BTreeMap<String, String>,
        args: &Value,
        validate: bool,
    ) -> Result<Script> {
        let d = self;
        let schema = jsonschema::validator_for(&d.input_schema)?;
        if !validate {
            schema.validate(args).map_err(|e| anyhow::anyhow!("invalid arguments: {e}"))?;
        }
        let entry = json!(format!("./{}", path(&d.entry)?));
        let export = json!(d.export.as_deref().unwrap_or("default"));
        let mut code = format!(
            "const fn=(await import({entry}))[{export}]; if(typeof fn !== 'function') throw Error('Missing exported function: '+{entry}+' '+{export});"
        );
        if !validate {
            code.push_str(
                "return fn(args,{files,fetch,console,tools,browser,net:capsuleNet,vault:capsuleVault,permissions:capsulePermissions});",
            );
        }
        let tests = match d.tests {
            None => String::new(),
            Some(p) => files.get(path(&p)?).with_context(|| format!("missing tests {p}"))?.clone(),
        };
        Ok(Script {
            code,
            tests,
            read: d.read,
            write: d.write,
            fetch: d.fetch,
            credentials: Default::default(),
            calls: d.calls,
            args: json!({}),
        })
    }
}
impl Snapshot {
    pub(super) fn modules(&self) -> BTreeMap<String, String> {
        self.files.iter().filter(|(p, _)| p.ends_with(".js")).map(|(p, s)| (p.clone(), s.clone())).collect()
    }
    async fn validate(&self, r: &Resources) -> Result<Value> {
        let mut errors = BTreeMap::new();
        for (name, raw) in manifest(&self.files)? {
            let check = async {
                let script = definition(&self.files, &name, raw)?.script(&self.files, &Value::Null, true)?;
                for call in &script.calls {
                    ensure!(
                        crate::host_features::capsule_callable(call),
                        "{call} is not available to capsule code ({:?})",
                        crate::host_features::required(call)
                    );
                }
                let req = serde_json::from_value(json!({"code":script.code,"modules":self.modules()}))?;
                let WorkerMessage::Done(out) = Worker::start(req, &r.control).await?.next().await? else {
                    bail!("unexpected call")
                };
                if let Some(e) = out.error {
                    bail!("{e}")
                };
                Ok(())
            }
            .await;
            if let Err(e) = check {
                errors.insert(name, format!("{e:#}"));
            }
        }
        // Reported apart from the tools, which keep working without it.
        if let Err(e) = r.validate_refresh(self).await {
            errors.insert("capsule.json refresh".into(), format!("{e:#}"));
        }
        Ok(json!({"ok":errors.is_empty(),"errors":errors}))
    }
}
impl Resources {
    pub async fn save_sources(&self, name: &str, req: unum_proto::runtime::PutCapsuleSources) -> Result<()> {
        let mut s = self.snapshot(name).await?;
        ensure!(!s.has_view, "use capsule_save for interactive capsules");
        ensure!(
            req.revision == s.revision && req.source_id == script_digest(&json!(s.files)),
            "capsule changed; read again"
        );
        let mut files = req.files;
        if let Some(src) = s.files.get("capsule.json") {
            ensure!(!files.contains_key("capsule.json"), "read-only manifest");
            files.insert("capsule.json".into(), src.clone());
            for p in files.keys() {
                ensure!(
                    path(p)? == p && !p.match_indices('/').any(|(i, _)| files.contains_key(&p[..i])),
                    "invalid file path {p}"
                );
            }
            s.files = files;
            check_sources(&s.files)?;
            // Check every entry point in disposable workers, before acquiring a write lock.
            let result = s.validate(self).await?;
            ensure!(result["ok"] == true, "{}", result["errors"]);
        } else {
            let mut script = s.legacy()?;
            ensure!(files.len() == 2, "expected code and tests");
            script.code = files.remove("index.js").context("missing index.js")?;
            script.tests = files.remove("tests.js").context("missing tests.js")?;
            s.files.insert("script.json".into(), serde_json::to_string(&script)?);
            check_sources(&s.files)?;
        }
        self.write_automation(name, &s).await
    }
    pub(super) async fn write_automation(&self, name: &str, s: &Snapshot) -> Result<()> {
        ensure!(!s.has_view, "use capsule_save for interactive capsules");
        let mut tx = self.db.pool.begin().await?;
        let changed=sqlx::query("UPDATE capsule_projects SET files=$2,revision=revision+1 WHERE owner_id=$1 AND id=$3 AND has_view=0 AND (epoch || ':' || revision)=$4").bind(self.db.owner.to_string())
        .bind(serde_json::to_string(&s.files)?).bind(name).bind(&s.stamp).execute(&mut *tx).await?;
        ensure!(changed.rows_affected() == 1, "capsule changed; read again");
        super::access::prune(&mut tx, &self.db.owner.to_string(), name).await?;
        tx.commit().await?;
        self.changed();
        Ok(())
    }

    pub async fn schedule_digest(&self, name: &str, tool: Option<&str>, args: &Value) -> Result<String> {
        let snapshot = self.snapshot(name).await?;
        let script = snapshot.script(tool, args, false)?;
        Ok(self.review(&snapshot, tool, script).await?.digest)
    }

    // Pin transitive capsule programs as well as the scheduled entry point.
    // Preserve existing schedule digests when no other capsule is called.
    pub(super) async fn review(&self, root: &Snapshot, tool: Option<&str>, script: Script) -> Result<Review> {
        let root_digest = root.digest(tool)?;
        let mut pins = BTreeMap::new();
        let mut todo = script.calls.clone();
        let mut scripts = vec![script];
        // Unlike the root manifest, dependencies can span many source maps.
        let mut dependency_bytes = 0;
        while let Some(target) = todo.pop() {
            let Some((name, entry)) = target.strip_prefix("capsule__").and_then(|s| s.split_once("__"))
            else {
                continue;
            };
            if pins.contains_key(&target) {
                continue;
            }
            let dependency = self.snapshot(name).await?;
            let child = dependency.script(Some(entry), &Value::Null, true)?;
            dependency_bytes += serde_json::to_vec(&child)?.len();
            unum_proto::runtime::RuntimeFault::check_bytes(
                "DEPENDENCY_LIMIT",
                dependency_bytes,
                16 * limits::MIB,
            )?;
            todo.extend(child.calls.iter().cloned());
            scripts.push(child);
            let digest = dependency.digest(Some(entry))?;
            pins.insert(target, digest);
        }
        let digest = if pins.is_empty() { root_digest } else { script_digest(&json!([root_digest, pins])) };
        Ok(Review { digest, pins, scripts })
    }
    pub async fn capsule_specs(&self) -> Result<Vec<ToolSpec>> {
        self.specs_filtered(false).await
    }
    pub(super) async fn isolated_capsule_tools(&self) -> Result<Vec<String>> {
        Ok(self.specs_filtered(true).await?.into_iter().map(|s| s.function.name).collect())
    }
    async fn specs_filtered(&self, isolated: bool) -> Result<Vec<ToolSpec>> {
        let mut specs = Vec::new();
        // Parse manifests without evaluating user code.
        let rows: Vec<(String, String)> =
            sqlx::query_as("SELECT id,files FROM capsule_projects WHERE owner_id=$1 ORDER BY id")
                .bind(self.db.owner.to_string())
                .fetch_all(&self.db.pool)
                .await?;
        for (capsule, raw_files) in rows {
            let files: BTreeMap<String, String> = serde_json::from_str(&raw_files)?;
            if !ident(&capsule) {
                continue;
            }
            let Ok(tools) = manifest(&files) else { continue };
            for (name, raw) in tools {
                let Ok(d) = definition(&files, &name, raw) else { continue };
                if isolated
                    && !(d.read.is_empty() && d.write.is_empty() && d.fetch.is_empty() && d.calls.is_empty())
                {
                    continue;
                }
                if jsonschema::validator_for(&d.input_schema).is_err() {
                    continue;
                }
                specs.push(ToolSpec {
                    kind: "function",
                    function: FunctionSpec {
                        name: format!("capsule__{capsule}__{name}"),
                        description: d.description,
                        parameters: d.input_schema,
                    },
                });
            }
        }
        Ok(specs)
    }
    pub(super) async fn create_automation(&self, name: &str, epoch: &str) -> Result<Value> {
        ensure!(ident(name), "use 1–26 letters, numbers, hyphens or single internal underscores");
        let created=sqlx::query("INSERT INTO capsule_projects(owner_id,id,title,code,files,epoch,has_view) SELECT $1,$2,$2,'',$3,$4,0 WHERE NOT EXISTS(SELECT 1 FROM capsule_ids WHERE owner_id=$1 AND id=$2)").bind(self.db.owner.to_string())
                .bind(name).bind(serde_json::to_string(&initial_files())?).bind(epoch).execute(&self.db.pool).await?;
        ensure!(created.rows_affected() == 1, "reserved capsule name");
        self.changed();
        Ok(json!({"revision":1}))
    }
    pub(super) async fn manage(&self, op: &str, args: &Value) -> Result<Value> {
        let name = field(args, "capsule")?;
        if op == "capsule_create" {
            return self.create_automation(name, &Uuid::new_v4().to_string()).await;
        }
        if op == "capsule_info" {
            let mut info = self.capsule_info(name).await?;
            info.as_object_mut().unwrap().remove("files");
            return Ok(info);
        }
        let mut s = self.snapshot(name).await?;
        if op == "capsule_validate" {
            if s.has_view && !s.files.contains_key("capsule.json") {
                return Ok(json!({"ok":true,"tools":[],"hint":"Use capsule_preview for request handlers"}));
            }
            return s.validate(self).await;
        }
        Self::apply_file(&mut s, op, args)?;
        self.write_automation(name, &s).await?;
        Ok(json!({"revision":s.revision+1}))
    }

    pub(super) fn apply_file(s: &mut Snapshot, op: &str, args: &Value) -> Result<()> {
        ensure!(!s.has_view, "use capsule_save for interactive capsules");
        let p = path(field(args, "path")?)?;
        let current = || s.files.get(p).context("file not found");
        let content = match op {
            "capsule_write" => Some(field(args, "content")?.to_owned()),
            "capsule_edit" => {
                let old = field(args, "oldText")?;
                let src = current()?;
                ensure!(!old.is_empty() && src.matches(old).count() == 1, "oldText must match exactly once");
                Some(src.replacen(old, field(args, "newText")?, 1))
            }
            "capsule_delete_file" => {
                current()?;
                None
            }
            _ => bail!("unknown operation"),
        };
        if let Some(revision) = args.get("revision") {
            ensure!(revision.as_i64() == Some(s.revision), "stale revision");
        }
        if let Some(src) = content {
            s.files.insert(p.to_owned(), src);
            check_sources(&s.files)?;
        } else {
            s.files.remove(p);
        }
        Ok(())
    }
}

// A view may opt into the same statically declared tools as an automation.
pub(super) fn view_tools(files: &BTreeMap<String, String>) -> Result<Vec<String>> {
    if !files.contains_key("capsule.json") {
        return Ok(vec![]);
    }
    let mut names = vec![];
    for (name, raw) in manifest(files)? {
        let d = definition(files, &name, raw)?;
        ensure!(!path(&d.entry)?.starts_with("public/"), "tool entry must be private");
        jsonschema::validator_for(&d.input_schema)?;
        names.push(name);
    }
    refresh::declaration(files).context("invalid refresh in capsule.json")?;
    Ok(names)
}

#[tokio::test]
async fn review_pins_many_tools_once_even_with_a_back_edge() -> Result<()> {
    let r = Resources::memory().await?;
    r.manage("capsule_create", &json!({"capsule":"many"})).await?;
    let mut tools = json!({});
    let mut calls = Vec::new();
    for i in 0..33 {
        tools[format!("t{i}")] = json!({"description":"test","entry":"tool.js",
            "inputSchema":{"type":"object"},"calls":["capsule__many__root"]});
        calls.push(format!("capsule__many__t{i}"));
    }
    tools["root"] = json!({"description":"entry","entry":"tool.js","inputSchema":{"type":"object"},
        "calls":calls,"read":vec!["a";33],"write":vec!["b";17],
        "fetch":vec![json!({"url":"https://example.org","methods":["GET"]});9]});
    for (path, content) in
        [("tool.js", "export default ()=>1".to_owned()), ("capsule.json", json!({"tools":tools}).to_string())]
    {
        r.manage("capsule_write", &json!({"capsule":"many","path":path,"content":content})).await?;
    }
    let snapshot = r.snapshot("many").await?;
    let script = snapshot.script(Some("root"), &json!({}), false)?;
    assert_eq!((script.read.len(), script.write.len(), script.fetch.len()), (33, 17, 9));
    let review = r.review(&snapshot, Some("root"), script).await?;
    assert_eq!(review.pins.len(), 34);
    assert!(calls.iter().all(|name| review.pins.contains_key(name)));
    assert_eq!(review.scripts.len(), 35);
    Ok(())
}
