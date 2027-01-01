use crate::{
    agent::{CodeHost, Turn},
    chat::Answer,
    llm::{FunctionSpec, ToolSpec},
    policy::{self, Decision, Mode},
};
use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
#[cfg(test)]
use futures::TryStreamExt;
use futures::future::BoxFuture;
use object_store::{ObjectStore, aws::AmazonS3Builder, local::LocalFileSystem, path::Path};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{collections::BTreeMap, sync::Arc};
use unum_proto::{
    client::RequestKind,
    runtime::{Execution, Fetch, Frame, Grant, WorkerMessage},
};

pub(crate) mod access;
pub(crate) mod catalog;
mod control;
pub(crate) use control::{Control, in_execution};
mod database;
mod exchange;
mod net;
mod outgoing;
pub(crate) mod pg_store;
pub(crate) mod pods;
mod project;
pub(crate) mod refresh;
mod streams;
mod transport;
pub(crate) use transport::UnknownWrite;
mod worker;
pub(crate) use exchange::Budget;
use exchange::{Host, Reply};
use unum_runtime::limits;
use worker::Worker;

pub struct Resources {
    pub(crate) control: Arc<Control>,
    pub(crate) store: Arc<dyn ObjectStore>,
    db: crate::db::Db,
    refreshes: Arc<refresh::Refreshes>,
    pub(crate) deliveries: Arc<pods::delivery::Deliveries>,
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
        let control = Arc::new(Control::default());
        let (rev, policy) = crate::api::accounts::load_resources(&db).await?;
        control.apply(rev, policy);
        let r = Self {
            control,
            store,
            db,
            refreshes: Default::default(),
            deliveries: Default::default(),
            profiles: Some(profiles),
        };
        Ok(r)
    }

    pub fn scoped(&self, owner: uuid::Uuid) -> Self {
        Self {
            control: self.control.clone(),
            store: self.store.clone(),
            db: self.db.scoped(owner),
            refreshes: self.refreshes.clone(),
            deliveries: self.deliveries.clone(),
            profiles: self.profiles.as_ref().map(|p| p.scoped(owner)),
        }
    }

    // Legacy capsule objects predate accounts. Only the primary account may
    // address unprefixed paths. Attachments resolve their own keys via SQL.
    #[cfg(test)]
    fn object_path(&self, path: Path) -> Path {
        if self.db.owner == crate::PRIMARY {
            path
        } else {
            Path::from(format!("users/{}/{path}", self.db.owner))
        }
    }

    #[cfg(test)]
    async fn memory() -> Result<Self> {
        let db = crate::db::Db::connect(&unum_test_db::fresh().await?).await?;
        let store: Arc<dyn ObjectStore> = Arc::new(object_store::memory::InMemory::new());
        Ok(Self {
            control: Default::default(),
            store,
            db,
            refreshes: Default::default(),
            deliveries: Default::default(),
            profiles: None,
        })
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

    #[cfg(test)]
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
}

const TOOLS: [&str; 15] = [
    "dry_run",
    "fetch",
    "runtime_run",
    "capsule_list",
    "capsule_create",
    "capsule_info",
    "capsule_write",
    "capsule_edit",
    "capsule_delete_file",
    "capsule_delete",
    "capsule_validate",
    "capsule_read",
    "capsule_save",
    "capsule_preview",
    "capsule_capture",
];
pub fn is_tool(name: &str) -> bool {
    TOOLS.contains(&name) || name.starts_with("capsule__")
}
// Shared by discovery and declaration validation. A visible model tool may
// require interaction or a separate runtime entry point.
pub(crate) fn callable(name: &str) -> bool {
    crate::host_features::required(name).is_callable_from_code()
}

const CALL_HINT: &str = " Inline: declare calls and use await tools.call(name,args).";

// A direct tools.call("file_send", ...) has a worker and a per-call approval.
// Implicit runtime outputs do not. Keep the schema consistent with allowed().
pub(crate) fn remove_worker_outputs(specs: &mut [ToolSpec]) {
    for spec in specs {
        let key = match spec.function.name.as_str() {
            "runtime_run" | "dry_run" => "write",
            "fetch" => "save_to",
            _ => continue,
        };
        if let Some(props) = spec.function.parameters["properties"].as_object_mut() {
            props.remove(key);
        }
    }
}

// Keep the runnable example next to the code argument, not in every system prompt.
fn code_help(caps: &crate::composition::Capabilities) -> String {
    let mut help = String::from(
        "Async JS body only. Start with statements and return JSON, no outer function or Markdown. Example: return args.n*2. Host refusal ends the run, even inside try/catch; never retry.",
    );
    if !caps.has("browser_snapshot") {
        return help;
    }
    if caps.has("browser_open") && caps.has("browser_close") {
        help.push_str(" Browser example (calls: browser_open, browser_snapshot, browser_close): const page=await browser.open({profile:'ID',tab:'lookup',url:'https://example.org/'}); try {const doc=await page.document();return doc.querySelector('h1')?.textContent.trim()??null} finally {await page.close()} page.openingSnapshot is the initial text.");
    } else {
        help.push_str(" Existing tab example (calls: browser_snapshot): const page=browser.page({profile:'ID',tab:'lookup'}); return await page.text('h1');");
    }
    help.push_str(" Await page methods. Reads and CSS resolution use browser_snapshot: text(css), exists(css), attribute(css,name), links(css) -> [{text,href,ref}], document() -> detached DOM, snapshot({format:'text'}), waitFor(css,{timeoutMs:2000}) -> Element or null. Use .textContent.trim(), .getAttribute('href') (already absolute), .ref. No URL constructor. Re-read after actions. Targets: unique CSS, latest Element or numeric ref.");
    help.push_str(" For frames and open shadow roots use browser_snapshot: const f=await page.frame('#app'); const s=await f.shadow('x-list'); return await s.text('h2'); or await page.links({deep:true}). Use await page.scopes() for readable flags. Scope selectors are local; rebind after navigation.");
    for (name, method) in [
        ("browser_click", "click(css)"),
        ("browser_type", "type(css,text)"),
        ("browser_press", "press('Enter')"),
        ("browser_select", "select(css,visibleLabel) directly, no option nodes"),
        ("browser_fill_secret", "fillSecret({ref:css,credential:'ID',field:'password'})"),
    ] {
        if caps.has(name) {
            help.push_str(&format!(" Declare {name} for page.{method}."));
        }
    }
    if caps.has("browser_click") {
        help.push_str(" For first of many: const d=await page.document(); await page.click(d.querySelector('a.hit').ref);");
    }
    help
}

const CALLS_DESCRIPTION: &str =
    "Exact tool names allowed in tools.call(name, args). Saved capsules use their manifest.";
const PAGE_CALLS: &str = r#"For open/read/close declare ["browser_open","browser_snapshot","browser_close"]. All page reads including document, waitFor, links, text and every CSS action require browser_snapshot. The openingSnapshot property needs no extra read. Add the individual action tools used. Never invent tool names."#;

#[test]
fn page_examples_follow_the_effective_catalog() {
    let mut tools = specs();
    for (names, expected, absent) in [
        (
            vec!["runtime_run", "browser_open", "browser_close", "browser_snapshot", "browser_select"],
            "page.select(",
            "browser_click",
        ),
        (vec!["runtime_run", "browser_snapshot"], "browser.page(", "browser_open"),
        (vec!["runtime_run"], "no outer function", "browser"),
    ] {
        compose_specs(&mut tools, &names.into_iter().collect());
        let f = &tools.iter().find(|t| t.function.name == "runtime_run").unwrap().function;
        let help = f.parameters["properties"]["code"]["description"].as_str().unwrap();
        assert!(help.contains(expected) && !help.contains(absent), "{help}");
        let calls = &f.parameters["properties"]["calls"]["description"];
        assert_eq!(calls == PAGE_CALLS, expected == "page.select(");
    }
}

pub(crate) fn compose_specs(specs: &mut [ToolSpec], caps: &crate::composition::Capabilities) {
    let call = caps.names().any(callable);

    for spec in specs {
        let f = &mut spec.function;
        let Some(props) = f.parameters.get_mut("properties").and_then(Value::as_object_mut) else { continue };
        match f.name.as_str() {
            "fetch" if !caps.has("file_send") => {
                props.remove("save_to");
            }
            "runtime_run" | "dry_run" => {
                if let Some(calls) = props.get_mut("calls") {
                    calls["description"] = json!(if ["browser_open", "browser_snapshot", "browser_close"]
                        .into_iter()
                        .all(|n| caps.has(n))
                    {
                        PAGE_CALLS
                    } else {
                        CALLS_DESCRIPTION
                    });
                }
                if let Some(code) = props.get_mut("code") {
                    code["description"] = json!(code_help(caps));
                }
                for (key, capability) in [
                    ("read", "file_read"),
                    ("inputs", "file_read"),
                    ("write", "file_send"),
                    ("fetch", "fetch"),
                    ("credentials", "fetch"),
                    ("responses", "fetch"),
                ] {
                    if !caps.has(capability) {
                        props.remove(key);
                    }
                }
                if !call {
                    props.remove("calls");
                    props.remove("tool_results");
                    f.description = f.description.replace(CALL_HINT, "");
                } else if !caps.has("tool_search")
                    && let Some(fixtures) = props.get_mut("tool_results")
                {
                    fixtures["description"] =
                        json!("Mock return queues keyed by exact tool name. One value per call.");
                }
            }
            _ => {}
        }
    }
}

#[test]
fn worker_file_send_does_not_enable_implicit_runtime_outputs() {
    let mut tools = specs();
    remove_worker_outputs(&mut tools);
    compose_specs(&mut tools, &["file_send", "runtime_run", "fetch"].into_iter().collect());
    for name in ["runtime_run", "dry_run", "fetch"] {
        let tool = tools.iter().find(|s| s.function.name == name).unwrap();
        let props = &tool.function.parameters["properties"];
        assert!(props.get("write").is_none() && props.get("save_to").is_none());
        if name != "fetch" {
            assert!(props.get("calls").is_some());
        }
    }
}

#[test]
fn code_specs_hide_unavailable_grants_and_fixtures() {
    let mut tools = specs();
    compose_specs(&mut tools, &["file_read", "dry_run", "runtime_run"].into_iter().collect());
    let props = |name: &str| &tools.iter().find(|s| s.function.name == name).unwrap().function.parameters["properties"];
    for name in ["runtime_run", "dry_run"] {
        assert!(props(name)["read"].is_object());
        assert!(props(name)["calls"].is_object());
        assert!(props(name)["calls"].get("maxItems").is_none());
        assert!(props(name).get("fetch").is_none());
        assert!(props(name).get("credentials").is_none());
        assert!(props(name).get("write").is_none());
    }
    for name in ["capsule_save", "capsule_preview", "capsule_capture"] {
        assert!(props(name)["files"].get("maxProperties").is_none());
        assert!(props(name)["changes"].get("maxProperties").is_none());
    }
    assert!(props("fetch").get("save_to").is_none());
    assert!(props("dry_run").get("responses").is_none());
    assert!(!props("dry_run").to_string().contains("tool_search"));
    compose_specs(
        &mut tools,
        &["tool_search", "browser_dialog", "dry_run", "runtime_run"].into_iter().collect(),
    );
    for spec in tools.iter().filter(|s| matches!(s.function.name.as_str(), "runtime_run" | "dry_run")) {
        assert!(!spec.function.description.contains("tools.call"));
        assert!(spec.function.parameters["properties"].get("calls").is_none());
    }
}

pub fn specs() -> Vec<ToolSpec> {
    let string = json!({"type":"string"});
    let names = json!({"type":"array","items":string});
    let credentials = json!({"type":"object","additionalProperties":{"type":"string","format":"uuid"},"description":"Vault alias to UUID permissions. Only explicitly referenced aliases are used; HTTPS and matching credential scope required."});
    let request =
        json!({"type":"object","properties":{"url":string},"required":["url"],"additionalProperties":false});
    let mut run = json!({"code":string,"credentials":credentials,"read":names,"write":names,"fetch":{"type":"array","items":request,"description":"HTTP or HTTPS URL scopes, including IP addresses and ports. Vault credentials require HTTPS."},"args":{"type":"object"}});
    run["calls"] = json!({"type":"array","items":string,"description":CALLS_DESCRIPTION});
    run["tests"] = string.clone();
    run["tool"] = string.clone();
    run["capsule"] = string.clone();

    let mut dry = run.clone();
    dry["tool_results"] = json!({"type":"object","additionalProperties":{"type":"array"},"description":"Mock return queues keyed by exact tool name (tool_search for tools.search). One value per call."});
    dry["inputs"] = json!({"type":"object","additionalProperties":string});
    dry["responses"] = json!({"type":"object","additionalProperties":{"type":"object","properties":{"status":{"type":"integer"},"body":string},"required":["status","body"]}});
    dry["storage"] = json!({"type":"object"});
    let pod_files =
        json!({"type":"object","required":["server.js"],"additionalProperties":{"type":"string"}});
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
            "HTTP or HTTPS request, including IP addresses and ports. HTTPS required for explicit Vault expressions and AWS SigV4 signing. Unum handles approvals according to settings.",
            json!({"url":string,"credentials":credentials,
                "secret_headers":{"type":"object","additionalProperties":{},"description":"Header names to Vault expressions using {ref:alias,field:name}."},
                "secret_body":{"description":"Vault expression instead of body, with {ref:alias,field:name} references."},
                "sign":{"type":"string","description":"AWS SigV4 credential alias"},"redirect":{"type":"string","enum":["manual","follow","error"]},"timeout_ms":{"type":"integer","minimum":1},"save_to":string,"method":{"type":"string","enum":["GET","HEAD","POST","PUT","PATCH","DELETE"]},"body":string,"headers":{"type":"object","additionalProperties":string},"binary":{"type":"boolean"}}),
            vec!["url"],
        ),
        ("Run JavaScript code mode or a saved capsule.", run, vec![]),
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
            "Permanently delete a capsule, its data and history. Use exact revision and generation from capsule_list with library:true.",
            json!({"capsule":string,"revision":{"type":"integer","minimum":1},"generation":{"type":"integer","minimum":0}}),
            vec!["capsule", "revision", "generation"],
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
            "Save a capsule view under tool policy. Browser execution follows capsule permissions. Optional capsule.json declares tools sharing DB and KV; declared tools are available under normal tool policy. For existing revisions prefer edits [{path,oldText,newText}] (unique literal, sequential, title optional); changes replaces named files, null deletes. files replaces ALL files. Split frontend with relative script src and stylesheet link href in app.html. files: server.js (Workers fetch handler), public/app.html (body), app.css and app.js under public/; frontend fetch('/api/...'). Backend: env.storage KV; declare database: true in capsule.json for PostgreSQL env.db (see storage reference). Use a separate setup POST for migrations. Run permits JavaScript; declare shared permissions in capsule.json for tools, credential aliases and network origins: HTTP(S) GET via fetch (any response MIME; text(), json() or binary:true with bytes()); frontend also supports pinned classic CDN script src and stylesheet link href in app.html before app.js. Owner-approved tools via backend env.UNUM.search(query) and env.UNUM.call(name,args). Writes require POST; never forward arbitrary tools from the frontend. Source edits retain policy settings.",
            json!({
                "capsule":pod_id,
                "title":{"type":"string","minLength":1,"maxLength":100},
                "description":{"type":"string","maxLength":120,"description":"Card text. Omit card fields to retain them; empty string clears."},
                "icon":{"type":"string","enum":pods::ICONS},
                "color":{"type":"string","enum":pods::COLORS},
                "revision":{"type":"integer","minimum":0,"description":"0 for new; exact current revision for edits"},
                "edits":edits,
                "changes":{"type":"object","minProperties":1,"additionalProperties":{"type":["string","null"]}},
                "files":pod_files,"code":{"type":"string","minLength":1,"description":"Complete ES module"}
            }),
            vec!["capsule", "revision"],
        ),
        (
            "Test unsaved Capsule code or files (same as capsule_save) from empty KV storage, without database access or grants. Returns initial HTML followed by views for up to five simulated form submissions. Empty fields reopen read-only. For files, use requests instead of steps for ordered HTTP responses. No installed Capsule or user data is accessed.",
            json!({"files":pod_files,"requests":pod_requests,"code":{"type":"string","minLength":1},"steps":{"type":"array","maxItems":5,"items":{"type":"object","additionalProperties":{"type":"string"}}}}),
            vec![],
        ),
        (
            "Capture a Capsule frontend in a disposable offline browser (configured Chromium or an opted-in desktop) under the effective capsule and browser permissions. Supply files OR saved capsule and revision with optional changes or edits. Optional actions in order: {fill:CSS,value:text}, {select:CSS,value:optionValue}, {click:CSS}, {expectText:CSS,value:substring}. One visible target. Synthetic values only. Check action results. No live data, grants or CDN. Optional synthetic requests seed temporary storage. Returns screenshots and untrusted text, errors, request status and layout overflow. Default mobile, light.",
            json!({"edits":edits,"actions":actions,"capsule":pod_id,"revision":{"type":"integer","minimum":1},"files":pod_files,"changes":{"type":"object","minProperties":1,"additionalProperties":{"type":["string","null"]}},"requests":pod_requests,"viewports":{"type":"array","items":{"enum":["mobile","tablet","desktop"]},"minItems":1,"maxItems":3,"uniqueItems":true},"theme":{"enum":["light","dark"]}}),
            vec![],
        ),
    ];
    TOOLS.into_iter().zip(forms).map(|(name,(description,properties,required))|{
        let mut parameters=json!({"type":"object","properties":properties,"required":required,"additionalProperties":false});
        if matches!(name,"capsule_save"|"capsule_create"|"capsule_write"|"capsule_edit"|"capsule_delete_file"|"capsule_delete"|"capsule_capture"|"runtime_run") {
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
        let mut description = description.to_owned();
        if name == "runtime_run" { description.push_str(CALL_HINT); }
        ToolSpec{kind:"function",function:FunctionSpec{name:name.into(),description,parameters}}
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
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    credentials: BTreeMap<String, uuid::Uuid>,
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

pub(crate) fn capsule_operation(
    p: &policy::Policy,
    name: &str,
    args: &Value,
    id: Option<&str>,
    follow_up: bool,
) -> Decision {
    use Decision::{Ask, Auto};
    let (action, smart) = match name {
        "capsule_list" | "capsule_info" | "capsule_read" | "capsule_validate" => ("read", Auto),
        "capsule_create" => ("create", Auto),
        "capsule_save" if args["revision"].as_i64() == Some(0) => ("create", Auto),
        "capsule_save" | "capsule_edit" | "capsule_write" => ("edit", if follow_up { Auto } else { Ask }),
        "capsule_delete_file" => ("edit", Ask),
        "capsule_delete" => ("delete", Ask),
        "capsule_capture" => ("run", Ask),
        "capsule_preview" => ("run", Auto),
        _ => return policy::decide(p, name, None, false, args),
    };
    policy::capsule_tool_decision(p, name, args, action, id, smart)
}

#[test]
fn capsule_actions_distinguish_creation_source_edits_and_removal() {
    use Decision::*;
    let mut p = policy::Policy { mode: Mode::Auto, ..Default::default() };
    p.rules.insert("capsule:create".into(), Deny);
    p.rules.insert("capsule:edit:demo".into(), Ask);
    p.rules.insert("capsule:delete:demo".into(), Deny);
    p.rules.insert("capsule:read:demo".into(), Deny);
    let check =
        |name, revision: i64| capsule_operation(&p, name, &json!({"revision":revision}), Some("demo"), true);
    for name in ["capsule_save", "capsule_create"] {
        assert_eq!(check(name, 0), Deny);
    }
    for name in ["capsule_save", "capsule_write", "capsule_edit", "capsule_delete_file"] {
        assert_eq!(check(name, 1), Ask);
    }
    for name in ["capsule_read", "capsule_info", "capsule_list", "capsule_validate", "capsule_delete"] {
        assert_eq!(check(name, 1), Deny);
    }
    assert_eq!(read_policy(&p, Some("other")), Auto);
}

#[test]
fn saved_runs_keep_explicit_rules_even_for_isolated_computation() {
    use Decision::*;
    for key in ["runtime_run", "capsule__demo__go", "capsule:run", "capsule:run:demo"] {
        for decision in [Ask, Deny] {
            let mut p = policy::Policy { mode: Mode::Smart, ..Default::default() };
            p.rules.insert(key.into(), decision);
            let result = run_approval(&p, "runtime_run", "demo", Some("go"), &Value::Null, Auto);
            assert_eq!(result.ok(), (decision == Ask).then_some(true), "{key}");
        }
    }
    let p = policy::Policy { mode: Mode::Auto, ..Default::default() };
    assert!(!run_approval(&p, "runtime_run", "demo", Some("go"), &Value::Null, Ask).unwrap());
}

fn requires_approval(name: &str, decision: Decision) -> Result<bool> {
    ensure!(decision != Decision::Deny, "policy denies {name}");
    Ok(decision == Decision::Ask)
}

fn read_policy(p: &policy::Policy, id: Option<&str>) -> Decision {
    capsule_operation(p, "capsule_read", &Value::Null, id, false)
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
    assert_eq!(read_policy(&p, Some("demo")), Decision::Deny);
    for name in ["runtime_run", "capsule_write"] {
        assert_eq!(policy::rule(&p, name), Some(Decision::Ask));
    }
    assert_eq!(policy::decide(&p, "capsule__demo__lookup", None, false, &Value::Null), Decision::Deny);
}

/// The origin comes from host parsing, never from guest-supplied approval metadata.
async fn approve_origin(
    turn: &Turn<'_>,
    host: &mut CodeHost<'_>,
    p: &policy::Policy,
    a: &unum_proto::pods::CapsuleAccess,
    origin: &str,
    operation: &str,
) -> Result<()> {
    ensure!(!turn.conv.unattended() && turn.refresh.is_none(), "interactive approval required");
    let id = host.capsule_stack().last().context("not a capsule")?.clone();
    let tool = access::network_tool(origin);
    let global = access::scoped_policy(p, &Default::default());
    let remember = host.capsule_stack().len() == 1
        && p.delegated_by.is_none()
        && !matches!(policy::rule(&global, tool), Some(Decision::Ask | Decision::Deny));
    let key = script_digest(&json!(["capsule-origin", id, a.revision, origin]));
    if remember && (host.remembers_origin(origin) || turn.conv.granted(p.revision, &key)) {
        return Ok(());
    }
    let answer=turn.conv.ask(RequestKind::Approval{
        subject:Some(unum_proto::client::ApprovalSubject::Capsule{id:id.clone()}),
        tool:tool.into(),arguments:json!({"capsule":id,"origin":origin,"operation":operation}),
        summary:format!("Capsule {id}: {operation} · {origin}. Data may leave Unum. Remembering allows this capsule to use this entire origin, including writes. Credential bindings remain separate."),
        remember_chat:remember,remember_tool:remember,remember_service:false,action:None,
    }).await;
    ensure!(
        &turn.current_policy().await? == p && access::load(turn.server, &id).await? == *a,
        "Permissions changed during approval"
    );
    match answer {
        Some(Answer::Approved) => {}
        Some(Answer::ApprovedChat) if remember => turn.conv.grant(p.revision, key),
        Some(Answer::ApprovedTool) if remember => host.remember_origin(origin)?,
        _ => bail!("request not approved; do not retry"),
    }
    Ok(())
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
        "capsule_delete" => format!(
            "Permanently delete Capsule {} (revision {}, generation {}), including its private data and history. This cannot be undone.",
            arguments["capsule"], arguments["revision"], arguments["generation"]
        ),
        "capsule_save" => format!(
            "{} Capsule {} ({}). The view can read private Capsule storage and change it on POST. Declared tools become available under tool policy and can read, change and return stored data. Browser execution follows the retained permission settings.",
            if arguments["revision"] == 0 { "Create" } else { "Update" },
            arguments.get("title").unwrap_or(&arguments["capsule"]),
            arguments["capsule"]
        ),
        "runtime_run" => {
            let s = &arguments["script"];
            format!(
                "Read: {} · Write: {} · HTTP/HTTPS scopes: {} · Vault aliases: {} · Tools: {}. GET/HEAD may run within scope. Other methods may require separate approval. Installed tools can also send data over public sockets within their approved destinations.",
                s["read"],
                s["write"],
                s["fetch"],
                s.get("credentials").unwrap_or(&json!({})),
                s.get("calls").unwrap_or(&json!([]))
            )
        }
        "net" => format!(
            "Allow capsule {} to connect to {} for this session? Data may leave Unum.",
            arguments["capsule"], arguments["origin"]
        ),
        "fetch" => format!(
            "Send {} to {}{}",
            arguments["method"].as_str().unwrap_or("GET"),
            arguments["url"].as_str().unwrap_or_default(),
            if ["credentials", "secret_headers", "secret_body", "sign"]
                .iter()
                .any(|k| !arguments[*k].is_null())
            {
                " with Vault authentication"
            } else {
                ""
            }
        ),

        _ => format!("{name}: review this one-time request and its data access"),
    };
    let answer = turn
        .conv
        .ask(RequestKind::Approval {
            tool: name.into(),
            arguments,
            summary,
            subject: None,
            remember_tool: false,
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
    let current = turn.current_policy().await?;
    let id = match name {
        "capsule_save" | "capsule_read" | "capsule_capture" => args["id"].as_str(),
        "capsule_list" | "capsule_preview" => None,
        _ => args["capsule"].as_str(),
    };
    if matches!(name, "capsule_save" | "capsule_delete") {
        ensure!(!turn.conv.unattended() && current.delegated_by.is_none(), "interactive owner only");
    }
    let r = turn.runtime;
    let approval_card = |args: &Value| {
        let mut card = args.clone();
        if let Some(summary) = &purpose {
            card["summary"] = summary.clone();
        }
        card
    };
    if matches!(name, "runtime_run" | "dry_run") {
        return Box::pin(run(host, turn, name, approval_card(args), &current, None)).await;
    }
    let decision = capsule_operation(&current, name, args, id, false);
    let mut ask = if name == "capsule_list" {
        // A blocked default may have individual read exceptions. Each result is checked below.
        ensure!(policy::catalog::capsule_visible(&current, name) == Some(true), "policy denies {name}");
        decision == Decision::Ask
    } else {
        requires_approval(name, decision)?
    };
    if name == "capsule_capture" {
        ensure!(!turn.conv.unattended(), "interactive capture only");
        if id.is_some() {
            ask |= requires_approval("capsule_read", read_policy(&current, id))?;
        }
        ask |= pods::capture::check(turn, args).await?;
        let renderer = turn.capture_renderer().context("no unambiguous capture renderer available")?;
        let mut approval = approval_card(args);
        let fields = approval.as_object_mut().context("expected capture arguments")?;
        fields.remove("capture_device");
        if let crate::agent::CaptureRenderer::Desktop(target) = &renderer {
            fields.insert("capture_device".into(), json!(target.name));
        }
        let (title, before, files) = pods::capture::prepare(turn, args).await?;
        if ask {
            attach_review(&mut approval, &title, &before, &files, !before.is_empty());
            approve(turn, name, approval).await?;
        }
        ensure!(turn.current_policy().await? == current, "Permissions changed; request the tool again");
        return Ok(pods::capture::run(host, turn, args, renderer, files).await?.to_string());
    }
    // Filter blocked IDs before publishing either listing. Ask once for the exact snapshot.
    if name == "capsule_list" {
        let mut items =
            if args["library"] == true { json!(r.pods().await?) } else { json!(r.capsule_names().await?) };
        items.as_array_mut().context("invalid capsule listing")?.retain(|item| {
            let Some(id) = item.as_str().or_else(|| item["id"].as_str()) else { return false };
            let decision = capsule_operation(&current, name, args, Some(id), false);
            ask |= decision == Decision::Ask;
            decision != Decision::Deny
        });
        if ask {
            approve(turn, name, approval_card(args)).await?;
        }
        ensure!(turn.current_policy().await? == current, "Permissions changed; request the tool again");
        return Ok(items.to_string());
    }
    let patch = name == "capsule_save" && (args.get("edits").is_some() || args.get("changes").is_some());
    let read = read_policy(&current, id);
    if patch {
        requires_approval("capsule_read", read)?;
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
        && capsule_operation(&current, name, args, id, true) == Decision::Auto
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
            ask &= save.as_ref().is_some_and(|(source, before, _)| {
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
    ask |= patch && read == Decision::Ask;
    let mut card = ask.then(|| approval_card(args));
    if let Some(card) = &mut card
        && edit_id.is_some()
    {
        card["follow_up_edits"] = json!(true);
    }
    let readable = read != Decision::Deny;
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
    if execution_consent && name == "capsule_save" {
        requires_approval("run", policy::capsule_decision(&current, "run", id, Decision::Ask))?;
    }
    if ask || name.starts_with("capsule_") {
        ensure!(turn.current_policy().await? == current, "Permissions changed; request the tool again");
    }
    let out = match name {
        "capsule_delete" => {
            let id = field(args, "capsule")?;
            let revision = args["revision"].as_i64().filter(|v| *v > 0).context("invalid revision")?;
            let generation = args["generation"].as_i64().filter(|v| *v >= 0).context("invalid generation")?;
            r.manage_pod(id, unum_proto::pods::PodManage::Delete { revision, generation }, false).await?;
            json!({"deleted":id})
        }
        "capsule_create" => r.create_automation(field(args, "capsule")?, &create_epoch).await?,
        "capsule_preview" => pods::preview(args, &r.control).await?,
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
        "fetch" => {
            let mut data = args.clone();
            let save = data.as_object_mut().context("request")?.remove("save_to");
            let req: Fetch = serde_json::from_value(data)?;
            validate_direct_fetch(&req)?;
            let policy = r.control.policy();
            let report = |e: anyhow::Error| {
                if let Some(f) = e.downcast_ref::<unum_proto::runtime::RuntimeFault>() {
                    r.control.report(f)
                }
                transport::direct_error(e, &req)
            };
            if let Some(save) = save {
                let dest = save.as_str().context("filename")?;
                key("files", dest)?;
                let response = transport::download(turn.vault, &req, policy).await.map_err(report)?;
                let file = turn.server.attachments.stage_stream(dest, response).await.map_err(|e| {
                    let classified = e
                        .chain()
                        .find_map(|cause| cause.downcast_ref::<vault::ApiError>())
                        .and_then(|cause| {
                            cause.fetch_fault(vault::Http::timeout_ms(req.timeout_ms, policy), policy)
                        });
                    report(classified.map_or(e, Into::into))
                })?;
                ensure!(turn.current_policy().await? == current, "Permissions changed during download");
                turn.conv.show_attachments(std::slice::from_ref(&file)).await?;
                json!(file)
            } else {
                json!(transport::fetch(turn.vault, &req, |_| true, policy).await.map_err(report)?)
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
fn validate_fetch_url(url: &reqwest::Url, credential: bool) -> Result<()> {
    ensure!(
        matches!(url.scheme(), "http" | "https") && url.has_host(),
        "fetch requires an HTTP or HTTPS URL"
    );
    ensure!(!credential || url.scheme() == "https", "Vault credentials require HTTPS");
    ensure!(
        url.username().is_empty() && url.password().is_none() && url.fragment().is_none(),
        "fetch URLs cannot include user information or fragments"
    );
    Ok(())
}

fn validate_direct_fetch(f: &Fetch) -> Result<()> {
    ensure!(f.upload.is_none(), "upload is a worker-only operation");
    ensure!(!f.stream, "stream requires worker JavaScript; use save_to for direct downloads");
    validate_fetch_url(&reqwest::Url::parse(&f.url)?, f.uses_secrets())?;
    ensure!(f.aliases().iter().all(|alias| f.credentials.contains_key(alias)), "missing credential alias");
    Ok(())
}

fn authorize_script_fetch<'a>(script: &'a Script, f: &mut Fetch) -> Result<&'a Grant> {
    ensure!(f.credentials.is_empty(), "guest credential bindings forbidden");
    let url = reqwest::Url::parse(&f.url)?;
    validate_fetch_url(&url, f.uses_secrets())?;
    let grant = script
        .fetch
        .iter()
        .find(|g| in_scope(g, &url) && (g.methods.is_empty() || g.methods.contains(&f.method)))
        .context("outside approved URL scope")?;
    f.credentials = f
        .aliases()
        .into_iter()
        .map(|alias| {
            let id = *script.credentials.get(&alias).context("unapproved credential alias")?;
            Ok((alias, id))
        })
        .collect::<Result<_>>()?;
    Ok(grant)
}

fn in_scope(grant: &Grant, url: &reqwest::Url) -> bool {
    let Ok(base) = reqwest::Url::parse(&grant.url) else { return false };
    matches!(base.scheme(), "http" | "https")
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
// Separate IPC metadata, never derived from upstream response headers or body.
struct Chat<'a, 'h> {
    host: &'a mut CodeHost<'h>,
    turn: &'a Turn<'a>,
    script: &'a Script,
    policy: &'a policy::Policy,
    // Never trust a guest's trace when deciding if a request can transmit private inputs.
    sensitive: bool,
    net: Option<net::ToolSockets<'a>>,
    streams: streams::Streams,
    pg: Option<pg_store::Session>,
}
impl Host for Chat<'_, '_> {
    fn streams(&mut self) -> Option<&mut streams::Streams> {
        Some(&mut self.streams)
    }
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
        if let Some(pg) = &self.pg {
            pg.external(&frame)?;
        }
        check_turn(turn)?;
        if !self.host.capsule_stack().is_empty() && !matches!(frame, Frame::Body { .. }) {
            ensure!(
                &turn.current_policy().await? == self.policy,
                "Permissions changed; request the tool again"
            );
        }
        Ok(match frame {
            Frame::Search(query) => Reply::Tool(self.host.search(&query).await?),
            Frame::Tool { name, arguments } => {
                ensure!(
                    !self.host.capsule_stack().is_empty() || s.calls.contains(&name),
                    "undeclared tool: {name}; declare exact names in calls"
                );
                self.sensitive = true;
                Reply::Tool(Box::pin(self.host.invoke(&name, arguments)).await?)
            }
            Frame::Push { id, .. } | Frame::Finish { id, .. } => {
                ensure!(&turn.current_policy().await? == self.policy, "Permissions changed during transfer");
                self.host.check_stream_access().await?;
                let result = match frame {
                    Frame::Push { length, .. } => self.streams.push(id, length).await?,
                    Frame::Finish { cancel, .. } => self.streams.finish(id, cancel).await?,
                    _ => unreachable!(),
                };
                check_turn(turn)?;
                self.host.check_stream_access().await?;
                ensure!(&turn.current_policy().await? == self.policy, "Permissions changed during transfer");
                result
            }
            Frame::Db(input) => {
                ensure!(self.streams.sinks.is_empty(), "finish transfers before SQL");
                let pg = self.pg.as_mut().context("No PostgreSQL capsule store bound")?;
                if !pg.active()
                    && let Some(approval) = turn.refresh.filter(|a| a.browser_run())
                {
                    let name = self.host.capsule_stack().last().context("capsule")?;
                    Box::pin(approval.seal_for_sql(turn, name)).await?;
                }
                Box::pin(pg.call(input)).await?
            }
            Frame::ViewBody { .. } => bail!("view response outside browser"),
            Frame::FileOpen { name } => {
                ensure!(s.read.contains(&name), "unapproved file");
                if self.host.capsule_stack().is_empty() {
                    allowed(turn, "file_read").await?;
                }
                let file = turn.server.attachments.get(turn.conv.id, name.parse()?).await?;
                Reply::Data(json!({"name":file.name,"type":file.mime,"size":file.size}))
            }
            Frame::FileSave { name, id } => {
                ensure!(
                    s.write.contains(&name) && self.policy.delegated_by.is_none() && turn.refresh.is_none(),
                    "unapproved output file"
                );
                ensure!(&turn.current_policy().await? == self.policy, "Permissions changed during transfer");
                if self.host.capsule_stack().is_empty() {
                    allowed(turn, "file_send").await?;
                }
                self.streams.save(
                    id,
                    name,
                    turn.server.attachments.scoped(turn.server.owner),
                    self.host.budget.policy(),
                )?
            }
            Frame::Read { name, offset, length } => {
                ensure!(s.read.contains(&name), "unapproved file");
                unum_proto::runtime::RuntimeFault::check_bytes(
                    "FILE_TRANSFER_LIMIT",
                    usize::try_from(length).unwrap_or(usize::MAX),
                    unum_proto::runtime::FILE_READ_BYTES,
                )?;
                if self.host.capsule_stack().is_empty() {
                    allowed(turn, "file_read").await?;
                }
                let path = input_path(turn, &name).await?;
                let size = turn.runtime.store.head(&path).await?.size;
                let bytes = if offset >= size || length == 0 {
                    axum::body::Bytes::new()
                } else {
                    turn.runtime
                        .store
                        .get_range(&path, offset..offset.saturating_add(length).min(size))
                        .await?
                };
                Reply::Binary(bytes)
            }
            Frame::Net(args) => {
                let net = self.net.as_mut().context("sockets require an installed capsule tool")?;
                self.sensitive = true;
                Reply::Tool(net.call(turn, self.host, self.policy, args).await?.to_string())
            }
            Frame::Permissions(_) => {
                let id = self.host.capsule_stack().last().context("not a capsule")?;
                Reply::Tool(
                    net::status(&access::effective(access::load(turn.server, id).await?, self.policy))
                        .to_string(),
                )
            }
            Frame::Body { id, cancel } => {
                ensure!(
                    &turn.current_policy().await? == self.policy,
                    "Permissions changed while reading response"
                );
                self.host.check_stream_access().await?;
                let reply = self.streams.read_frame(id, cancel).await?;
                check_turn(turn)?;
                ensure!(
                    &turn.current_policy().await? == self.policy,
                    "Permissions changed while reading response"
                );
                self.host.check_stream_access().await?;
                reply
            }
            Frame::Fetch(mut request) if !self.host.capsule_stack().is_empty() => {
                let id = self.host.capsule_stack().last().context("not a capsule")?;
                let a = access::load(turn.server, id).await?;
                let mut approval_ms = 0;
                if net::authorize_fetch(&access::effective(a.clone(), self.policy), &mut request)? {
                    ensure!(
                        !turn.conv.unattended() && turn.refresh.is_none(),
                        "interactive approval required"
                    );
                    let started = std::time::Instant::now();
                    let origin = net::fetch_url(&request.url)?.origin().ascii_serialization();
                    let operation = format!(
                        "{}{}",
                        request.method,
                        if request.uses_secrets() { " with Vault authentication" } else { "" }
                    );
                    approve_origin(turn, self.host, self.policy, &a, &origin, &operation).await?;
                    approval_ms = started.elapsed().as_millis() as u64;
                }
                let guard = access::credential_use(turn.server).await;
                ensure!(
                    &guard.validate(turn.current_policy()).await? == self.policy,
                    "Permissions changed; request the tool again"
                );
                self.sensitive = true;
                let result = self
                    .streams
                    .start(turn.vault, &request, |_| true, self.host.budget.policy(), approval_ms)
                    .await;
                transport::recover(
                    result,
                    matches!(request.method.as_str(), "GET" | "HEAD"),
                    false,
                    approval_ms,
                )?
            }
            Frame::Fetch(mut f) => {
                let decision = allowed(turn, "fetch").await?;
                let grant = authorize_script_fetch(s, &mut f)?;
                let mut approval_ms = 0;
                if decision == Decision::Ask
                    && (self.sensitive
                        || !matches!(f.method.as_str(), "GET" | "HEAD")
                        || f.uses_secrets()
                        || f.body.is_some()
                        || !f.headers.is_empty())
                {
                    let started = std::time::Instant::now();
                    approve(turn, "fetch", json!(f)).await?;
                    approval_ms = started.elapsed().as_millis() as u64;
                    ensure!(
                        &turn.current_policy().await? == self.policy,
                        "Permissions changed; request the tool again"
                    );
                }
                let _credential =
                    if f.uses_secrets() { Some(access::credential_use(turn.server).await) } else { None };
                let current = match &_credential {
                    Some(guard) => guard.validate(turn.current_policy()).await?,
                    None => turn.current_policy().await?,
                };
                ensure!(&current == self.policy, "Permissions changed before transfer");
                self.sensitive |= f.uses_secrets();
                let result = self
                    .streams
                    .start(turn.vault, &f, |url| in_scope(grant, url), self.host.budget.policy(), approval_ms)
                    .await;
                transport::recover(result, matches!(f.method.as_str(), "GET" | "HEAD"), false, approval_ms)?
            }
        })
    }
}

#[test]
fn explicit_fetch_permissions() -> Result<()> {
    let id = uuid::Uuid::new_v4();
    let other = uuid::Uuid::new_v4();
    let url = "https://example.org/api/data";
    let script: Script = serde_json::from_value(json!({
        "fetch":[{"url":"https://example.org/api/","methods":["GET"]}],
        "credentials":{"header":id,"aws":other,"unused":id}
    }))?;
    assert_eq!(json!(script)["credentials"]["header"], json!(id));
    let mut f: Fetch = serde_json::from_value(json!({"url":url}))?;
    authorize_script_fetch(&script, &mut f)?;
    assert!(!f.uses_secrets());
    assert!(serde_json::from_value::<Fetch>(json!({"url":url,"credential":id})).is_err());
    assert!(serde_json::from_value::<Grant>(json!({"url":url,"credential":id})).is_err());
    f.method = "POST".into();
    assert!(authorize_script_fetch(&script, &mut f).is_err());
    let mut f: Fetch = serde_json::from_value(json!({"url":url,"sign":"aws",
        "secret_headers":{"X-Key":{"ref":"header","field":"token"}},
        "secret_body":[{"ref":"unknown","field":"token"}]}))?;
    assert!(authorize_script_fetch(&script, &mut f).is_err());
    assert!(f.credentials.is_empty());
    f.secret_body = None;
    assert!(validate_direct_fetch(&f).is_err());
    authorize_script_fetch(&script, &mut f)?;
    assert_eq!(json!(f.credentials), json!({"header":id,"aws":other}));
    validate_direct_fetch(&f)?;
    assert!(authorize_script_fetch(&script, &mut f).is_err());
    f.url = "http://example.org/api/data".into();
    assert!(validate_direct_fetch(&f).is_err());
    f.credentials.clear();
    assert!(authorize_script_fetch(&script, &mut f).unwrap_err().to_string().contains("HTTPS"));
    f.url = "https://example.org/other".into();
    assert!(authorize_script_fetch(&script, &mut f).is_err());
    Ok(())
}

#[test]
fn fetch_transport_and_origin_scope() -> Result<()> {
    for raw in ["http://127.0.0.1:8080/", "http://localhost/", "https://[::1]:8443/"] {
        let url = reqwest::Url::parse(raw)?;
        validate_fetch_url(&url, false)?;
        assert_eq!(validate_fetch_url(&url, true).is_ok(), url.scheme() == "https");
        let grant = Grant { url: raw.into(), methods: vec![] };
        assert!(in_scope(&grant, &url.join("path")?));
        assert!(!in_scope(&grant, &url.join("//localhost:9090/path")?));
    }
    for raw in ["ftp://localhost/", "http://user@localhost/", "http://localhost/#fragment"] {
        assert!(validate_fetch_url(&raw.parse()?, false).is_err());
    }
    Ok(())
}

#[test]
fn scopes_are_segment_and_origin_bound() {
    let g = Grant { methods: vec![], url: "https://example.org/v1/".into() };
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
    Box::pin(run(
        host,
        turn,
        "runtime_run",
        json!({"capsule":name,"tool":tool,"args":args}),
        &policy,
        Some(digest),
    ))
    .await
}
// Both entry points execute the same installed code. Resolve Smart before applying
// explicit rules, never by clearing an Ask after the fact.
fn run_approval(
    p: &policy::Policy,
    name: &str,
    id: &str,
    tool: Option<&str>,
    args: &Value,
    smart: Decision,
) -> Result<bool> {
    let check = |name: &str| {
        requires_approval(name, policy::capsule_tool_decision(p, name, args, "run", Some(id), smart))
    };
    let mut ask = check(name)?;
    if let Some(tool) = tool {
        ask |= check(&format!("capsule__{id}__{tool}"))?;
    }
    Ok(ask)
}

async fn run(
    host: &mut CodeHost<'_>,
    turn: &Turn<'_>,
    name: &str,
    mut data: Value,
    policy: &policy::Policy,
    digest: Option<&str>,
) -> Result<String> {
    let dry = name == "dry_run";
    let nested = !host.capsule_stack().is_empty();
    let mut ask = if nested {
        false
    } else if let Some(id) = data["capsule"].as_str() {
        run_approval(
            policy,
            name,
            id,
            data["tool"].as_str(),
            &data,
            if dry { Decision::Auto } else { Decision::Ask },
        )?
    } else {
        requires_approval(name, policy::decide(policy, name, None, false, &data))?
    };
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
    let mut native_pg = false;
    let mut modules = BTreeMap::new();
    let mut selected = None;
    let mut capsule = if let Some(name) = &capsule_name {
        let capsule_id = name.as_str().context("capsule name")?;
        let mut snapshot = r.snapshot(capsule_id).await?;
        native_pg = pg_store::requested(&snapshot.files);
        ensure!(
            !native_pg || (!dry && !(nested && turn.refresh.is_some_and(|a| a.browser_run()))),
            "PostgreSQL requires a live capsule; nested browser refresh writes are not supported"
        );
        if let Some(approval) = turn.refresh {
            approval.overlay(capsule_id, &mut snapshot)?;
        }
        selected =
            obj.remove("tool").filter(|v| !v.is_null()).map(serde_json::from_value::<String>).transpose()?;
        if selected.is_some() {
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
            && !nested
            && !native_pg
            && !snapshot.files.get("capsule.json").is_some_and(|m| m.contains("permissions"))
            && snapshot.storage.is_empty()
            && script.read.is_empty()
            && script.write.is_empty()
            && script.fetch.is_empty()
            && script.credentials.is_empty()
            && script.calls.is_empty()
        {
            ask =
                run_approval(policy, "runtime_run", capsule_id, selected.as_deref(), &data, Decision::Auto)?;
        }
        if !dry {
            saved_files = Some((snapshot.revision, snapshot.files));
        }
        original = Some(snapshot.generation);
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
    unum_proto::runtime::RuntimeFault::check_bytes(
        "CAPSULE_SOURCE_LIMIT",
        s.code.len(),
        project::SOURCE_BYTES,
    )?;
    let mut bindings = host.bindings(capsule_name.is_none());
    if turn.policy.delegated_by.is_some() {
        bindings.write = false;
    }
    if let Some(mut req) = mock {
        req.bindings = Some(bindings);
        req.capsule = capsule_name.is_some();
        req.pg_host = false;
        req.modules = modules;
        req.code = execution_code(s, selected.is_some());
        if req.tests.is_empty() {
            req.tests = s.tests.clone();
        }
        req.args = data.get("args").unwrap_or(&s.args).clone();
        ensure!(!req.live, "dry runs cannot make live requests");
        let has_tests = !req.tests.trim().is_empty();
        let WorkerMessage::Done(out) = Worker::start(req, &r.control).await?.next().await? else {
            bail!("unexpected host call during dry run")
        };
        if let Some(f) = out.fault {
            return Err(f.into());
        }
        let ok = out.error.is_none()
            && out.tests.iter().all(|t| t.error.is_none())
            && (!has_tests || !out.tests.is_empty());
        return Ok(json!({"dry_run":true,"ok":ok,"output":out}).to_string());
    }
    ensure!(
        turn.policy.delegated_by.is_none() || s.write.is_empty(),
        "delegated file publishing unavailable"
    );
    if let Some(id) = capsule_name.as_ref().and_then(Value::as_str) {
        host.enter(id).await?;
        let access = access::effective(access::load(turn.server, id).await?, policy);
        for (used, tool) in [(!s.read.is_empty(), "file_read"), (!s.write.is_empty(), "file_send")] {
            if used {
                ask |= net::asks(access.tools.get(tool))?;
            }
        }
    } else {
        host.validate(&s.calls)?;
        for (used, tool) in [
            (!s.read.is_empty(), "file_read"),
            (!s.write.is_empty(), "file_send"),
            (!s.fetch.is_empty() || !s.credentials.is_empty(), "fetch"),
        ] {
            if used {
                ask |= allowed(turn, tool).await? == Decision::Ask;
                ensure!(host.has(tool), "unavailable runtime capability: {tool}");
            }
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
            card["script"] = json!({"read":s.read,"write":s.write,"fetch":s.fetch,"credentials":s.credentials,"calls":s.calls});
            card["revision"] = json!(revision);
            if read_policy(policy, capsule_name.as_ref().and_then(Value::as_str)) != Decision::Deny {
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
        pg_host: false,
        policy: Default::default(),
        bindings: Some(bindings),
        capsule: capsule_name.is_some(),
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
    // Bound eager input buffering before the worker checks the full encoded frame.
    let mut input_bytes = 0;
    for name in &s.read {
        if req.inputs.contains_key(name) {
            continue;
        }
        let path = input_path(turn, name).await?;
        let meta = r.store.head(&path).await?;
        if meta.size <= 512 * 1024
            && let Ok(text) = String::from_utf8(r.store.get(&path).await?.bytes().await?.to_vec())
        {
            input_bytes += name.len() + text.len();
            unum_proto::runtime::RuntimeFault::check_bytes("WORKER_INPUT_LIMIT", input_bytes, limits::IPC)?;
            req.inputs.insert(name.clone(), text);
        }
    }
    let sensitive = !s.read.is_empty() || !req.storage.is_empty() || native_pg;
    let net = match (selected.as_deref(), original.as_deref()) {
        (Some(_), Some(stamp)) => Some(net::ToolSockets::new(stamp)),
        _ => None,
    };
    let pg = if native_pg {
        let name = capsule_name.as_ref().and_then(Value::as_str).context("capsule")?;
        pg_store::Session::install(&mut req);
        Some(
            Box::pin(pg_store::Session::bind(
                &r.db,
                name,
                false,
                host.budget.policy(),
                &r.control,
                original.as_deref().context("missing stamp")?,
            ))
            .await?,
        )
    } else {
        None
    };
    let mut chat = Chat { host, turn, script: s, sensitive, policy, net, streams: Default::default(), pg };
    // Keep the nested tool/transport future off the refresh task stack.
    let out = Box::pin(exchange::live(&mut chat, req)).await?;
    let pg = chat.pg.take();
    let staged = std::mem::take(&mut chat.streams.staged);
    drop(chat);
    if !staged.is_empty() {
        let mut names = std::collections::BTreeSet::new();
        ensure!(
            staged.iter().all(|a| names.insert(&a.name)
                && !out.binary_files.contains_key(&a.name)
                && !out.files.contains_key(&a.name)),
            "duplicate output file"
        );
        host.check_stream_access().await?;
        ensure!(&turn.current_policy().await? == policy, "Permissions changed during transfer");
        if capsule_name.is_none() {
            allowed(turn, "file_send").await?;
        }
    }
    if capsule_name.is_some() {
        ensure!(&turn.current_policy().await? == policy, "Permissions changed; request the tool again");
    }
    if let Some(fault) = out.fault {
        return Err(fault.into());
    }
    if let Some(error) = out.error {
        bail!("{error}")
    }
    ensure!(out.tests.iter().all(|t| t.error.is_none()), "capsule tests failed");
    ensure!(
        out.files.keys().chain(out.binary_files.keys()).all(|k| s.write.contains(k)),
        "unapproved output file"
    );
    if capsule_name.is_none() && (!out.files.is_empty() || !out.binary_files.is_empty()) {
        allowed(turn, "file_send").await?;
    }
    let binary =
        out.binary_files.iter().map(|(k, v)| Ok((k, STANDARD.decode(v)?))).collect::<Result<Vec<_>>>()?;
    if let Some(name) = capsule_name {
        let name = name.as_str().context("capsule name")?;
        let expected = original.as_deref().context("missing snapshot")?;
        let changed = stored_keys != out.storage.len();
        if let Some(pg) = pg {
            host.check_stream_access().await?;
            if let Some(approval) = turn.refresh.filter(|a| a.browser_run()) {
                Box::pin(approval.seal_for_sql(turn, name)).await?;
            }
            Box::pin(pg.finish(expected, policy.revision, &out.storage)).await?;
            if changed {
                r.changed();
            }
        } else if let Some(approval) = turn.refresh.filter(|a| a.browser_run()) {
            approval.stage(name, expected, &out.storage, changed)?;
        } else {
            r.commit_capsule(name, expected, &out.storage).await?;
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
    let names = out
        .files
        .keys()
        .chain(out.binary_files.keys())
        .chain(staged.iter().map(|a| &a.name))
        .collect::<Vec<_>>();
    if !staged.is_empty() {
        turn.conv.show_attachments(&staged).await?;
    }
    if !nested && let Some(change) = host.take_pending() {
        let id = host.capsule_stack().last().context("missing capsule")?;
        // Do not misrepresent a completed external operation as failed if the
        // owner concurrently revoked access or saving the preference failed.
        if access::save_checked(turn.server, id, change, Some(policy.revision)).await.is_err() {
            tracing::warn!("capsule approval preference not confirmed after execution");
            return Ok(json!({"result":out.result,"log":out.log,"files":names,"approval_saved":null,"retryable":false}).to_string());
        }
    }
    let response = json!({"result":out.result,"log":out.log,"files":names});
    Ok(response.to_string())
}

// Only generated tool wrappers receive the DB binding. Legacy scripts keep their original scope.
fn execution_code(script: &Script, tool: bool) -> String {
    if tool { [include_str!("runtime/capsule_db.js"), &script.code].concat() } else { script.code.clone() }
}
