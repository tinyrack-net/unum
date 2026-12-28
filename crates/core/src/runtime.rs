use crate::{
    agent::{CodeHost, Turn},
    chat::Answer,
    llm::{FunctionSpec, ToolSpec},
    policy::{self, Decision, Mode},
};
use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use futures::{TryStreamExt, future::BoxFuture};
use object_store::{ObjectStore, aws::AmazonS3Builder, local::LocalFileSystem, path::Path};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{collections::BTreeMap, sync::Arc};
use unum_proto::{
    client::RequestKind,
    runtime::{Execution, Fetch, Frame, Grant, WorkerMessage},
};

mod database;
mod exchange;
pub(crate) mod pods;
mod project;
pub(crate) mod refresh;
mod worker;
pub(crate) use exchange::Budget;
use exchange::{Host, Reply};
use unum_runtime::limits;
use worker::Worker;

pub struct Resources {
    pub(crate) store: Arc<dyn ObjectStore>,
    db: crate::db::Db,
    refreshes: Arc<refresh::Refreshes>,
    /// Names and existence of browser profiles, never their site data.
    profiles: Option<::vault::BrowserVault>,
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
    pub async fn new(
        data: &std::path::Path,
        db: crate::db::Db,
        profiles: ::vault::BrowserVault,
    ) -> Result<Self> {
        ensure!(db.owner == crate::PRIMARY, "expected primary database");
        let store: Arc<dyn ObjectStore> = if let Ok(bucket) = std::env::var("CORE_FILES_S3_BUCKET") {
            Arc::new(AmazonS3Builder::from_env().with_bucket_name(bucket).build()?)
        } else {
            let root = data.join("objects");
            std::fs::create_dir_all(&root)?;
            Arc::new(LocalFileSystem::new_with_prefix(root)?)
        };
        let r = Self { store, db, refreshes: Default::default(), profiles: Some(profiles) };
        r.import_capsules().await?;
        Ok(r)
    }

    pub fn scoped(&self, owner: uuid::Uuid) -> Self {
        Self {
            store: self.store.clone(),
            db: self.db.scoped(owner),
            refreshes: self.refreshes.clone(),
            profiles: self.profiles.as_ref().map(|p| p.scoped(owner)),
        }
    }

    // Legacy capsule objects predate accounts. Only the primary account may
    // address unprefixed paths. Attachments resolve their own keys via SQL.
    fn object_path(&self, path: Path) -> Path {
        if self.db.owner == crate::PRIMARY {
            path
        } else {
            Path::from(format!("users/{}/{path}", self.db.owner))
        }
    }

    #[cfg(test)]
    async fn memory() -> Result<Self> {
        let db = crate::db::Db::connect("sqlite::memory:").await?;
        let store: Arc<dyn ObjectStore> = Arc::new(object_store::memory::InMemory::new());
        Ok(Self { store, db, refreshes: Default::default(), profiles: None })
    }

    #[cfg(test)]
    async fn test_user(&self) -> Result<Self> {
        let id = uuid::Uuid::new_v4();
        sqlx::query(
            "INSERT INTO accounts(id,email,display_name,role,status) VALUES($1,$2,'User','user','active')",
        )
        .bind(id.to_string())
        .bind(format!("{id}@example.test"))
        .execute(&self.db.pool)
        .await?;
        Ok(self.scoped(id))
    }

    /// Call after a commit. Running refreshes and sign-in viewers recheck their grant.
    pub(crate) fn changed(&self) {
        self.db.changed("capsules");
        self.refreshes.recheck();
    }

    async fn list(&self, area: &str) -> Result<Vec<String>> {
        let mut stream = self.store.list(Some(&self.object_path(Path::from(format!("unum/{area}")))));
        let mut names = vec![];
        while let Some(item) = stream.try_next().await? {
            if let Some(s) = item.location.filename()
                && let Ok(bytes) = hex::decode(s)
                && let Ok(name) = String::from_utf8(bytes)
                && key(area, &name).ok().map(|p| self.object_path(p)).as_ref() == Some(&item.location)
            {
                names.push(name)
            }
        }
        names.sort();
        Ok(names)
    }
    async fn read(&self, area: &str, name: &str) -> Result<Vec<u8>> {
        let result = self
            .store
            .get(&self.object_path(key(area, name)?))
            .await
            .map_err(|_| anyhow::anyhow!("object unavailable"))?;
        ensure!(result.meta.size <= 1024 * 1024, "object too large");
        Ok(result.bytes().await?.to_vec())
    }
}

const TOOLS: [&str; 14] = [
    "dry_run",
    "fetch",
    "runtime_run",
    "capsule_list",
    "capsule_create",
    "capsule_info",
    "capsule_write",
    "capsule_edit",
    "capsule_delete_file",
    "capsule_validate",
    "capsule_read",
    "capsule_save",
    "capsule_preview",
    "capsule_capture",
];
pub fn is_tool(name: &str) -> bool {
    TOOLS.contains(&name) || name.starts_with("capsule__")
}
pub fn specs() -> Vec<ToolSpec> {
    let string = json!({"type":"string"});
    let names = json!({"type":"array","items":string});
    let request = json!({"type":"object","properties":{"url":string,"credential":string},"required":["url"],"additionalProperties":false});
    let mut run = json!({"code":string,"read":names,"write":names,"fetch":{"type":"array","items":request},"args":{"type":"object"}});
    run["calls"] = json!({"type":"array","items":string,"maxItems":32,"description":"Exact tool names allowed in tools.call(name, args). Saved capsules use their manifest."});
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
    let edits = json!({"type":"array","minItems":1,"maxItems":32,"items":{
        "type":"object","additionalProperties":false,"required":["path","oldText","newText"],
        "properties":{"path":{"type":"string","minLength":1,"maxLength":200},"oldText":{"type":"string","minLength":1},"newText":string}
    }});
    let selector = json!({"type":"string","minLength":1,"maxLength":256});
    let actions = json!({"type":"array","minItems":1,"maxItems":12,"items":{
        "type":"object","additionalProperties":false,
        "properties":{"click":selector,"fill":selector,"select":selector,"expectText":selector,"value":{"type":"string","maxLength":2048}},
        "not":{"required":["click","value"]},"oneOf":[{"required":["click"]},{"required":["fill","value"]},{"required":["select","value"]},{"required":["expectText","value"]}]
    }});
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
            "Run JavaScript code mode or a saved capsule. Inline: declare calls and use await tools.call(name,args).",
            run,
            vec![],
        ),
        (
            "List capsule names, or library:true for card metadata",
            json!({"library":{"type":"boolean"}}),
            vec![],
        ),
        ("Create an empty capsule.", json!({"capsule":string}), vec!["capsule"]),
        ("Inspect capsule manifest, revision and file paths", json!({"capsule":string}), vec!["capsule"]),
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
        (
            "Read capsule source only. Prefer list:true for paths and byte sizes, then path for a file (Unicode character offset, limit defaults to 8000, follow next_offset). Optional revision rejects stale reads. Without list or path returns all source.",
            json!({"capsule":string,"list":{"type":"boolean"},"path":{"type":"string"},"offset":{"type":"integer","minimum":0},"limit":{"type":"integer","minimum":1,"maximum":16000},"revision":{"type":"integer","minimum":1}}),
            vec!["capsule"],
        ),
        (
            "Save a capsule view under tool policy. Browser execution requires separate owner consent. Optional capsule.json declares tools sharing DB and KV; declared tools are available under normal tool policy. For existing revisions prefer edits [{path,oldText,newText}] (unique literal, sequential, title optional); changes replaces named files, null deletes. files replaces ALL files. Split frontend with relative script src and stylesheet link href in app.html. files: server.js (Workers fetch handler), public/app.html (body), app.css and app.js under public/; frontend fetch('/api/...'). Backend: env.DB SQLite, env.storage KV. With Internet: public HTTPS GET JSON via fetch; frontend also supports pinned classic CDN script src and stylesheet link href in app.html before app.js. Optional owner-only personal data via backend env.UNUM.search(query) and env.UNUM.call(name,args). Writes require POST; never forward arbitrary tools from the frontend. Source edits reset grants.",
            json!({
                "capsule":pod_id,
                "title":{"type":"string","minLength":1,"maxLength":100},
                "description":{"type":"string","maxLength":120,"description":"Card text. Omit card fields to retain them; empty string clears."},
                "icon":{"type":"string","enum":pods::ICONS},
                "color":{"type":"string","enum":pods::COLORS},
                "revision":{"type":"integer","minimum":0,"description":"0 for new; exact current revision for edits"},
                "edits":edits,
                "changes":{"type":"object","minProperties":1,"maxProperties":64,"additionalProperties":{"type":["string","null"]}},
                "files":pod_files,"code":{"type":"string","minLength":1,"description":"Complete ES module, up to 128 KiB"}
            }),
            vec!["capsule", "revision"],
        ),
        (
            "Test unsaved Capsule code or files (same as capsule_save) from empty storage and SQLite, without any grants. Returns initial HTML followed by views for up to five simulated form submissions. Empty fields reopen read-only. For files, use requests instead of steps for ordered HTTP responses. No installed Capsule or user data is accessed.",
            json!({"files":pod_files,"requests":pod_requests,"code":{"type":"string","minLength":1},"steps":{"type":"array","maxItems":5,"items":{"type":"object","additionalProperties":{"type":"string"}}}}),
            vec![],
        ),
        (
            "Capture a Capsule frontend in a disposable offline browser (configured Chromium or an opted-in desktop) with revision-specific browser consent. Supply files OR saved capsule and revision with optional changes or edits. Optional actions in order: {fill:CSS,value:text}, {select:CSS,value:optionValue}, {click:CSS}, {expectText:CSS,value:substring}. One visible target. Synthetic values only. Check action results. No live data, grants or CDN. Optional synthetic requests seed temporary storage. Returns screenshots and untrusted text, errors, request status and layout overflow. Default mobile, light.",
            json!({"edits":edits,"actions":actions,"capsule":pod_id,"revision":{"type":"integer","minimum":1},"files":pod_files,"changes":{"type":"object","minProperties":1,"maxProperties":64,"additionalProperties":{"type":["string","null"]}},"requests":pod_requests,"viewports":{"type":"array","items":{"enum":["mobile","tablet","desktop"]},"minItems":1,"maxItems":3,"uniqueItems":true},"theme":{"enum":["light","dark"]}}),
            vec![],
        ),
    ];
    TOOLS.into_iter().zip(forms).map(|(name,(description,properties,required))|{
        let mut parameters=json!({"type":"object","properties":properties,"required":required,"additionalProperties":false});
        if matches!(name,"capsule_save"|"capsule_create"|"capsule_write"|"capsule_edit"|"capsule_delete_file"|"capsule_capture"|"runtime_run") {
            parameters["properties"]["summary"]=json!({"type":"string","minLength":1,"maxLength":160,"pattern":"^[^\\x00-\\x1f\\x7f]+$","description":"Short purpose in the user's language for the approval card. No secrets. Does not grant permission."});
        }
        if name=="capsule_preview" {
            parameters["oneOf"]=json!([{"required":["code"]},{"required":["files"]}]);
        }
        if name=="capsule_save" {
            parameters["oneOf"]=json!([{"required":["code"]},{"required":["files"]},{"required":["changes"]},{"required":["edits"]}]);
            parameters["if"]=json!({"required":["edits"]});
            parameters["else"]=json!({"required":["title"]});
            parameters["not"]=json!({"properties":{"revision":{"const":0}},"anyOf":[{"required":["changes"]},{"required":["edits"]}]});
        }
        if name=="capsule_capture" {
            parameters["oneOf"]=json!([{"required":["files"],"not":{"anyOf":[{"required":["capsule"]},{"required":["revision"]},{"required":["changes"]}]}},{"required":["capsule","revision"],"not":{"required":["files"]}}]);
            parameters["not"]=json!({"required":["changes","edits"]});
        }
        if name=="capsule_read" {
            parameters["dependentRequired"]=json!({"offset":["path"],"limit":["path"]});
        }
        if name=="capsule_preview" {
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
    // Downloads and script outputs publish files just like a direct file_send.
    ensure!(
        name != "file_send" || turn.policy.delegated_by.is_none(),
        "delegated file publishing unavailable"
    );
    let current = turn.current_policy().await?;
    let decision = crate::policy::decide(&current, name, None, false, &Value::Null);
    ensure!(decision != Decision::Deny, "policy denies {name}");
    Ok(decision)
}
// Request cards are also stored in the chat transcript. Limit the serialized
// addition (including JSON escapes), not the sum of source text lengths. Never
// show a truncated tree as if files were removed. Fall back to the original call.
fn attach_review(card: &mut Value, title: &str, before: &pods::Files, after: &pods::Files, comparison: bool) {
    let review = json!({"title":title,"before":before,"after":after,"comparison":comparison});
    if review.to_string().len() <= 576 * 1024 {
        card["review"] = review;
    }
}

#[test]
fn review_limit_counts_escaped_bytes_and_never_truncates() {
    let files = pods::Files::from([("a.js".into(), "\u{0001}".repeat(120 * 1024))]);
    let mut card = json!({"path":"a.js"});
    attach_review(&mut card, "demo", &files, &pods::Files::new(), true);
    assert_eq!(card, json!({"path":"a.js"}));
}

fn can_review(policy: &policy::Policy) -> bool {
    policy::decide(policy, "capsule_read", None, false, &Value::Null) != Decision::Deny
}

#[test]
fn profile_limits_disable_smart_shortcuts_and_source_disclosure() {
    let mut p = policy::Policy { mode: Mode::Smart, ..Default::default() };
    policy::restrict(
        &mut p,
        &BTreeMap::from([
            ("runtime_run".into(), Decision::Ask),
            ("capsule_read".into(), Decision::Deny),
            ("capsule_write".into(), Decision::Ask),
            ("capsule__demo__lookup".into(), Decision::Deny),
        ]),
    );
    assert!(!can_review(&p));
    for name in ["runtime_run", "capsule_write"] {
        assert_eq!(policy::rule(&p, name), Some(Decision::Ask));
    }
    assert_eq!(policy::decide(&p, "capsule__demo__lookup", None, false, &Value::Null), Decision::Deny);
}

async fn approve(turn: &Turn<'_>, name: &str, arguments: Value) -> Result<bool> {
    let mut arguments = arguments;
    if matches!(name, "capsule_save" | "capsule_capture" | "capsule_read")
        && let Some(id) = arguments.as_object_mut().and_then(|o| o.remove("id"))
    {
        arguments["capsule"] = id;
    }
    let summary = match name {
        "capsule_capture" => {
            let location = arguments["capture_device"]
                .as_str()
                .map(|name| format!(" on desktop {:?} (receives the public frontend and test actions)", name))
                .unwrap_or_default();
            format!(
                "Run this Capsule revision and any listed test actions in a temporary offline browser{location} with blank storage and no grants. Browser scripts may transmit data. Screenshots and diagnostics are shared with this chat and model."
            )
        }
        "capsule_save" => format!(
            "{} Capsule {} ({}). The view can read private Capsule storage and change it on POST. Declared tools become available under tool policy and can read, change and return stored data. Browser execution requires separate consent. Permissions reset.",
            if arguments["revision"] == 0 { "Create" } else { "Update" },
            arguments.get("title").unwrap_or(&arguments["capsule"]),
            arguments["capsule"]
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
    let answer = turn
        .conv
        .ask(RequestKind::Approval {
            tool: name.into(),
            arguments,
            summary,
            remember_chat: false,
            remember_service: false,
            action: None,
        })
        .await;
    ensure!(
        matches!(answer, Some(Answer::Approved | Answer::ApprovedCapsule)),
        "request not approved; do not retry"
    );
    tracing::info!(tool = name, "approved runtime operation");
    Ok(matches!(answer, Some(Answer::ApprovedCapsule)))
}
fn field<'a>(args: &'a Value, k: &str) -> Result<&'a str> {
    args[k].as_str().context("missing string argument")
}
fn check_turn(turn: &Turn<'_>) -> Result<()> {
    ensure!(
        turn.server.is_active()
            && turn.server.owner == turn.runtime.db.owner
            && turn.server.owner == turn.store.db.owner,
        "runtime scope unavailable"
    );
    Ok(())
}

pub(crate) async fn call(
    host: &mut CodeHost<'_>,
    turn: &Turn<'_>,
    name: &str,
    args: &Value,
) -> Result<String> {
    check_turn(turn)?;
    if let Some((capsule, tool)) = name.strip_prefix("capsule__").and_then(|s| s.split_once("__")) {
        let policy = turn.current_policy().await?;
        return run(
            host,
            turn,
            "runtime_run",
            json!({"capsule":capsule,"tool":tool,"args":args}),
            &policy,
            None,
        )
        .await;
    }
    // Even direct calls that bypass catalog schema validation cannot provide a review.
    ensure!(
        ["review", "follow_up_edits", "deleted_files"].iter().all(|key| args.get(key).is_none()),
        "review is server-generated"
    );
    let mut clean;
    let mut purpose = None;
    let args = if let Some(value) = args.get("summary") {
        let text = value.as_str().context("invalid summary")?;
        ensure!(
            !text.trim().is_empty() && text.chars().count() <= 160 && !text.chars().any(char::is_control),
            "invalid summary"
        );
        purpose = Some(value.clone());
        clean = args.clone();
        clean.as_object_mut().unwrap().remove("summary");
        &clean
    } else {
        args
    };
    // Owner APIs identify projects by id; all agent tools use capsule.
    let mut normalized;
    let args = if matches!(name, "capsule_save" | "capsule_read" | "capsule_capture")
        && args.get("capsule").is_some()
    {
        normalized = args.clone();
        normalized["id"] =
            normalized.as_object_mut().unwrap().remove("capsule").context("capsule required")?;
        &normalized
    } else {
        args
    };
    if matches!(name, "capsule_save" | "capsule_preview") {
        ensure!(
            ["code", "files", "changes", "edits"].iter().filter(|k| args.get(**k).is_some()).count() == 1
                && (name == "capsule_save" || (args.get("changes").is_none() && args.get("edits").is_none())),
            "supply exactly one source format"
        );
    }
    if name == "capsule_save" {
        ensure!(!turn.conv.unattended(), "scheduled runs cannot save capsules");
        if args.get("edits").is_some() || args.get("changes").is_some() {
            allowed(turn, "capsule_read").await?;
        }
    }
    let approval_card = |args: &Value| {
        let mut card = args.clone();
        if let Some(summary) = &purpose {
            card["summary"] = summary.clone();
        }
        card
    };
    if name == "capsule_capture" {
        ensure!(!turn.conv.unattended(), "interactive capture only");
        let ask = pods::capture::check(turn, args).await?;
        let renderer = turn.capture_renderer().context("no unambiguous capture renderer available")?;
        let current = turn.current_policy().await?;
        let mut approval = approval_card(args);
        let fields = approval.as_object_mut().context("expected capture arguments")?;
        fields.remove("capture_device");
        if let crate::agent::CaptureRenderer::Desktop(target) = &renderer {
            fields.insert("capture_device".into(), json!(target.name));
        }
        // A tool policy cannot confer browser consent. Never render an unreviewed
        // draft in Allow all, or turn a request for a screenshot into a prompt.
        if current.mode == Mode::Auto {
            ensure!(
                args.get("changes").is_none() && args.get("edits").is_none() && args.get("files").is_none(),
                "Capture requires a saved revision with browser consent; use capsule_preview for drafts"
            );
            turn.runtime
                .pod_browser(field(args, "id")?, args["revision"].as_i64().context("missing revision")?)
                .await?;
        }
        let (title, before, files) = pods::capture::prepare(turn, args).await?;
        if ask || current.mode != Mode::Auto {
            attach_review(&mut approval, &title, &before, &files, !before.is_empty());
            approve(turn, name, approval).await?;
            ensure!(turn.current_policy().await? == current, "Permissions changed; request the tool again");
        }
        return Ok(pods::capture::run(host, turn, args, renderer, files).await?.to_string());
    }
    let current = turn.current_policy().await?;
    let decision = policy::decide(&current, name, None, false, args);
    ensure!(decision != Decision::Deny, "policy denies {name}");
    let mut ask = decision == Decision::Ask;
    let r = turn.runtime;
    if matches!(name, "runtime_run" | "dry_run") {
        return run(host, turn, name, approval_card(args), &current, None).await;
    }
    let save = if name == "capsule_save" { Some(r.prepare_save(args).await?) } else { None };
    let mut file_edit = if matches!(name, "capsule_write" | "capsule_edit" | "capsule_delete_file") {
        Some(r.snapshot(field(args, "capsule")?).await?)
    } else {
        None
    };
    // Automation IDs can be reused. Bind Smart follow-up consent to the
    // original project identity as well as its revision, even across conversion.
    let create_epoch = uuid::Uuid::new_v4().to_string();
    let mut edit_id = None;
    if current.mode == Mode::Smart
        && current.delegated_by.is_none()
        && policy::rule(&current, name).is_none()
        && matches!(name, "capsule_create" | "capsule_save" | "capsule_write" | "capsule_edit")
    {
        let id = field(args, if save.is_some() { "id" } else { "capsule" })?;
        let (revision, epoch) = if let Some((source, _, epoch)) = &save {
            (source.revision, epoch.clone().unwrap_or_default())
        } else if let Some(snapshot) = &file_edit {
            (snapshot.revision, snapshot.epoch.clone())
        } else {
            (0, create_epoch.clone())
        };
        let grant = turn.grant_key(&current, id);
        if turn.conv.capsule_edit_allowed(&grant, current.revision, revision, &epoch) {
            // A full replacement can implicitly remove files. Keep deletions separate.
            ask = save.as_ref().is_some_and(|(source, before, _)| {
                let after = pods::source_files(source);
                before.keys().any(|path| !after.contains_key(path))
            });
        }
        edit_id = Some((grant, epoch));
    }
    // A download also needs permission to write its destination.
    if name == "fetch" && args.get("save_to").is_some() {
        ask |= allowed(turn, "file_send").await? == Decision::Ask;
    }
    if name == "capsule_save" && (args.get("edits").is_some() || args.get("changes").is_some()) {
        ask |= allowed(turn, "capsule_read").await? == Decision::Ask;
    }
    let mut card = ask.then(|| approval_card(args));
    if let Some(card) = &mut card
        && edit_id.is_some()
    {
        card["follow_up_edits"] = json!(true);
    }
    let readable = can_review(&current);
    if let Some(snapshot) = &mut file_edit {
        let before = snapshot.files.clone();
        Resources::apply_file(snapshot, name, args)?;
        if let Some(card) = &mut card {
            card["revision"] = json!(snapshot.revision);
            if readable {
                attach_review(card, field(args, "capsule")?, &before, &snapshot.files, true);
            }
        }
    } else if let Some(card) = &mut card {
        if let Some((source, before, _)) = &save {
            if source.revision == 0 || readable {
                let after = pods::source_files(source);
                attach_review(card, &source.title, before, &after, source.revision != 0);
                if card.get("review").is_none() {
                    card["deleted_files"] =
                        json!(before.keys().filter(|path| !after.contains_key(*path)).collect::<Vec<_>>());
                }
            }
        } else if name == "capsule_create" {
            attach_review(
                card,
                field(args, "capsule")?,
                &pods::Files::new(),
                &project::initial_files(),
                false,
            );
        }
    }
    let execution_consent = if let Some(card) = card { approve(turn, name, card).await? } else { false };
    if ask || edit_id.is_some() || name == "capsule_save" || file_edit.is_some() || name == "capsule_create" {
        ensure!(turn.current_policy().await? == current, "Permissions changed; request the tool again");
    }
    if name == "capsule_save" && (args.get("edits").is_some() || args.get("changes").is_some()) {
        allowed(turn, "capsule_read").await?;
        allowed(turn, "capsule_save").await?;
    }
    let out = match name {
        "capsule_create" => r.create_automation(field(args, "capsule")?, &create_epoch).await?,
        "capsule_preview" => pods::preview(args).await?,
        "capsule_read" => r.read_pod_files(args).await?,
        "capsule_save" => {
            let (source, _, epoch) = save.context("missing draft")?;
            json!(r.commit_save(source, execution_consent, epoch.as_deref()).await?)
        }
        "capsule_write" | "capsule_edit" | "capsule_delete_file" => {
            let snapshot = file_edit.context("missing draft")?;
            r.write_automation(field(args, "capsule")?, &snapshot).await?;
            json!({"revision":snapshot.revision+1})
        }
        "capsule_list" if args["library"] == true => json!(r.pods().await?),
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
    if let Some((id, epoch)) = edit_id
        && let Some(rev) = out["revision"].as_i64()
    {
        turn.conv.record_capsule_edit(&id, current.revision, rev, epoch);
    }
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
    turn.server.attachments.key(file.id).await
}

/// An agent turn, a schedule or a refresh: declared grants under tool policy.
struct Chat<'a, 'h> {
    host: &'a mut CodeHost<'h>,
    turn: &'a Turn<'a>,
    script: &'a Script,
    // Never trust a guest's trace when deciding if a request can transmit private inputs.
    sensitive: bool,
}
impl Host for Chat<'_, '_> {
    fn budget(&mut self) -> &mut Budget {
        &mut self.host.budget
    }
    fn call(&mut self, frame: Frame) -> BoxFuture<'_, Result<Reply>> {
        Box::pin(self.authorized(frame))
    }
}
impl Chat<'_, '_> {
    async fn authorized(&mut self, frame: Frame) -> Result<Reply> {
        let (turn, s) = (self.turn, self.script);
        check_turn(turn)?;
        Ok(match frame {
            Frame::Search(query) => Reply::Tool(self.host.search(&query).await?),
            Frame::Tool { name, arguments } => {
                ensure!(s.calls.contains(&name), "undeclared tool: {name}; declare exact names in calls");
                self.sensitive = true;
                Reply::Tool(self.host.invoke(&name, arguments).await?)
            }
            Frame::Read { name, offset, length } => {
                ensure!(s.read.contains(&name), "unapproved file");
                ensure!(length <= 2 * 1024 * 1024, "file read bytes: actual={length} limit=2097152");
                allowed(turn, "file_read").await?;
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
                Reply::Data(json!({"body":bytes}))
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
                    && (self.sensitive
                        || !matches!(f.method.as_str(), "GET" | "HEAD")
                        || f.body.is_some()
                        || !f.headers.is_empty())
                {
                    approve(turn, "fetch", json!(f)).await?;
                }
                self.sensitive |= f.credential.is_some();
                Reply::Data(json!(turn.vault.fetch(&f).await?))
            }
        })
    }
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
    check_turn(turn)?;
    let policy = turn.current_policy().await?;
    run(host, turn, "runtime_run", json!({"capsule":name,"tool":tool,"args":args}), &policy, Some(digest))
        .await
}
async fn run(
    host: &mut CodeHost<'_>,
    turn: &Turn<'_>,
    name: &str,
    mut data: Value,
    policy: &policy::Policy,
    digest: Option<&str>,
) -> Result<String> {
    let decision = policy::decide(policy, name, None, false, &data);
    ensure!(decision != Decision::Deny, "policy denies {name}");
    let mut ask = decision == Decision::Ask;
    let dry = name == "dry_run";
    if dry && ask {
        approve(turn, name, data.clone()).await?;
        ensure!(&turn.current_policy().await? == policy, "Permissions changed; request the tool again");
    }
    let r = turn.runtime;
    let obj = data.as_object_mut().context("run request")?;
    let purpose = obj.remove("summary");
    let mut saved_files = None;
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
    let mut pod_db = None;
    let mut modules = BTreeMap::new();
    let mut selected = None;
    let mut capsule = if let Some(name) = &capsule_name {
        let capsule_id = name.as_str().context("capsule name")?;
        let mut snapshot = r.snapshot(capsule_id).await?;
        if let Some(approval) = turn.refresh {
            approval.overlay(capsule_id, &mut snapshot)?;
        }
        selected =
            obj.remove("tool").filter(|v| !v.is_null()).map(serde_json::from_value::<String>).transpose()?;
        if let Some(tool) = &selected {
            if !dry {
                ask |= allowed(turn, &format!("capsule__{}__{tool}", name.as_str().context("name")?)).await?
                    == Decision::Ask;
            }
            modules = snapshot.modules();
        }
        ensure!(obj.keys().all(|k| k == "args"), "cannot change installed grants");
        let mut script =
            snapshot.script(selected.as_deref(), obj.get("args").unwrap_or(&json!({})), false)?;
        if let Some(expected) = digest {
            let review = r.review(&snapshot, selected.as_deref(), script).await?;
            ensure!(review.digest == expected, "Capsule changed. Review and save the task again.");
            host.pins = Some(review.pins);
            script = review.scripts.into_iter().next().context("missing script")?;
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
        // A saved computation with neither private state nor external capabilities
        // needs no blanket runtime approval. Inline code still follows runtime_run.
        if !dry
            && snapshot.storage.is_empty()
            && snapshot.db_image.is_empty()
            && script.read.is_empty()
            && script.write.is_empty()
            && script.fetch.is_empty()
            && script.calls.is_empty()
        {
            let p = turn.current_policy().await?;
            if p.mode == Mode::Smart
                && policy::rule(&p, "runtime_run").is_none()
                && selected
                    .as_ref()
                    .is_none_or(|tool| policy::rule(&p, &format!("capsule__{capsule_id}__{tool}")).is_none())
            {
                ask = false;
            }
        }
        if !dry {
            saved_files = Some((snapshot.revision, snapshot.files));
        }
        original = Some(snapshot.generation);
        if selected.is_some() {
            // A simulation can exercise SQL but must never inherit the installed image.
            pod_db = Some(if dry { String::new() } else { snapshot.db_image });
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
    ensure!(!s.code.is_empty(), "empty script");
    limits::check("script bytes", s.code.len(), 256 * 1024)?;
    limits::check("read grants", s.read.len(), 32)?;
    limits::check("write grants", s.write.len(), 16)?;
    limits::check("fetch grants", s.fetch.len(), 8)?;
    limits::check("tool grants", s.calls.len(), 32)?;
    if let Some(mut req) = mock {
        req.pod_db_write = pod_db.is_some();
        req.pod_db = pod_db;
        req.modules = modules;
        req.code = execution_code(s, selected.is_some());
        if req.tests.is_empty() {
            req.tests = s.tests.clone();
        }
        req.args = data.get("args").unwrap_or(&s.args).clone();
        ensure!(!req.live, "dry runs cannot make live requests");
        let has_tests = !req.tests.trim().is_empty();
        let WorkerMessage::Done(mut out) = Worker::start(req).await?.next().await? else {
            bail!("unexpected host call during dry run")
        };
        out.pod_db = None;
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
        let mut card = json!({"capsule":capsule_name,"tool":selected,"args":args});
        if let Some(summary) = purpose {
            card["summary"] = summary;
        }
        if let Some((revision, files)) = saved_files {
            // No execution snapshot, KV, SQL image or duplicate module tree in history.
            card["script"] = json!({"read":s.read,"write":s.write,"fetch":s.fetch,"calls":s.calls});
            card["revision"] = json!(revision);
            if can_review(policy) {
                attach_review(
                    &mut card,
                    capsule_name.as_ref().and_then(Value::as_str).context("capsule name")?,
                    &pods::Files::new(),
                    &files,
                    false,
                );
            }
        } else {
            card["script"] = json!(s);
            card["modules"] = json!(modules);
        }
        approve(turn, "runtime_run", card).await?;
    }
    ensure!(&turn.current_policy().await? == policy, "Permissions changed; request the tool again");
    // Permission or source may have changed while the user was reviewing the call.
    if let (Some(name), Some(stamp)) = (capsule_name.as_ref().and_then(Value::as_str), original.as_deref()) {
        r.check_capsule_stamp(name, stamp).await?;
    }
    let stored_keys = capsule.storage.len();
    let mut req = Execution {
        pod_db_write: pod_db.is_some(),
        pod_db,
        modules,
        live: true,
        tests: String::new(),
        code: execution_code(s, selected.is_some()),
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
    let sensitive =
        !s.read.is_empty() || !req.storage.is_empty() || req.pod_db.as_ref().is_some_and(|db| !db.is_empty());
    let out = exchange::live(&mut Chat { host, turn, script: s, sensitive }, req).await?;
    if let Some(error) = out.error {
        bail!("{error}")
    }
    ensure!(out.tests.iter().all(|t| t.error.is_none()), "capsule tests failed");
    ensure!(
        out.files.keys().chain(out.binary_files.keys()).all(|k| s.write.contains(k)),
        "unapproved output file"
    );
    if !out.files.is_empty() || !out.binary_files.is_empty() {
        allowed(turn, "file_send").await?;
    }
    let binary =
        out.binary_files.iter().map(|(k, v)| Ok((k, STANDARD.decode(v)?))).collect::<Result<Vec<_>>>()?;
    if let Some(name) = capsule_name {
        let name = name.as_str().context("capsule name")?;
        let expected = original.as_deref().context("missing snapshot")?;
        let changed = stored_keys != out.storage.len();
        if let Some(approval) = turn.refresh.filter(|a| a.browser_run()) {
            approval.stage(name, expected, &out.storage, out.pod_db.as_deref(), changed)?;
        } else {
            r.commit_capsule(name, expected, &out.storage, out.pod_db.as_deref()).await?;
            // Capsule metadata exposes the key count, not values or execution generations.
            if changed {
                r.changed();
            }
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

// Only generated tool wrappers receive the DB binding. Legacy scripts keep their original scope.
fn execution_code(script: &Script, tool: bool) -> String {
    if tool { [include_str!("runtime/capsule_db.js"), &script.code].concat() } else { script.code.clone() }
}
