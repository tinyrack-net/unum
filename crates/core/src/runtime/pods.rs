//! A pod receives only its own snapshot. HTML is untrusted data for the client's
//! native renderer or isolated browser, never a document on the Unum origin.
use super::{Resources, Worker, project::SOURCE_BYTES};
pub(super) mod capture;
pub(crate) mod delivery;
mod grants;
mod https;
mod library;
mod view_call;
pub(crate) use library::LibraryRequest;
mod personal;
mod services;
use anyhow::{Context, Result, bail, ensure};
use serde_json::Value;
use sqlx::Row;
use std::collections::BTreeMap;
use unum_proto::{
    pods::{
        PodBrowser, PodExport, PodHttpInput, PodHttpOutput, PodInput, PodManage, PodPermission, PodRequest,
        PodResponse, PodRevision, PodSource, PodSummary, PodView,
    },
    runtime::{Execution, Output, WorkerMessage},
};

#[derive(Debug)]
pub(crate) struct Changed;
impl std::fmt::Display for Changed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("capsule changed; reload")
    }
}
impl std::error::Error for Changed {}

#[cfg(test)]
const MAX_STORAGE: usize = unum_proto::runtime::CAPSULE_KV_BYTES;
const MAX_HTML: usize = unum_proto::runtime::CAPSULE_RESPONSE_BYTES;

fn new_id() -> String {
    format!("c{}", &uuid::Uuid::new_v4().simple().to_string()[..24])
}
pub(crate) fn check_id(id: &str) -> Result<()> {
    ensure!(
        !id.is_empty()
            && id.len() <= 64
            && id.as_bytes()[0].is_ascii_alphanumeric()
            && id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_')),
        "invalid capsule id"
    );
    Ok(())
}

// Only this fixed bootstrap runs in the worker's lexical scope. The supplied
// module has no access to bootstrap locals (including files, fetch and tools).
const BOOTSTRAP: &str = r#"
const UNUM = Object.freeze({call:tools.call, search:tools.search});
const writable = args.http ? args.http.method === "POST" : Object.keys(args.fields).length > 0;
const kv = {
    get: storage.get,
    set: writable ? storage.set : () => { throw Error('Capsule storage is read-only on initial render'); },
    get put() { throw TypeError('Use env.storage.set(key, value) on POST, not put'); }
};
"#;
const LEGACY: &str = r#"
const render = (await import('./view.js')).default;
if (typeof render !== 'function') throw Error('Expected a default render function');
const html = await render(args.fields, {DB, storage: kv, UNUM});
if (typeof html !== "string") throw Error("Capsule must return an HTML string");
return html;
"#;

struct Snapshot {
    pg: Option<super::pg_store::Session>,
    epoch: String,
    policy_revision: u64,
    access_revision: i64,
    revision: i64,
    generation: i64,
    read_only: bool,
    http_post: bool,
    claimed: bool,
    storage: BTreeMap<String, Value>,
}

use crate::policy::{Decision, Policy, capsule_decision};

// Run covers the screen, scripts and public network access. Browser consent
// is a revision-bound answer to Ask, never a separate policy or an Auto grant.
fn run_decision(p: &Policy, id: &str) -> Decision {
    capsule_decision(p, "run", Some(id), Decision::Ask)
}
fn browser_enabled(p: &Policy, id: &str, approved: bool) -> bool {
    match run_decision(p, id) {
        Decision::Deny => false,
        Decision::Auto => true,
        Decision::Ask => approved,
    }
}
fn view_allowed(p: &Policy, id: &str) -> bool {
    run_decision(p, id) != Decision::Deny
}
pub(super) fn resolve_access(p: &Policy, s: &mut PodSummary) {
    s.run_allowed = view_allowed(p, &s.id);
    s.browser = s.has_browser && browser_enabled(p, &s.id, s.browser);
    s.internet = s.has_view && s.run_allowed;
    s.personal_data = false;
}

fn validate_fields(fields: &BTreeMap<String, String>) -> Result<()> {
    ensure!(
        fields.len() <= 64
            && fields.iter().all(|(k, v)| !k.is_empty()
                && k.len() <= 128
                && !k.chars().any(char::is_control)
                && v.len() <= 16 * 1024)
            && serde_json::to_vec(&fields)?.len() <= 64 * 1024,
        "invalid or oversized capsule fields"
    );
    Ok(())
}
fn checked_html(out: &Output) -> Result<&str> {
    if let Some(error) = &out.error {
        bail!("capsule failed: {error}")
    }
    let Value::String(html) = &out.result else { bail!("capsule must return an HTML string") };
    unum_proto::runtime::RuntimeFault::check_bytes("CAPSULE_OUTPUT_LIMIT", html.len(), MAX_HTML)?;
    ensure!(!html.contains('\0'), "invalid capsule HTML");
    Ok(html)
}
pub(super) type Files = BTreeMap<String, String>;

fn validate_source(code: &str, files: &Files) -> Result<()> {
    ensure!(code.is_empty() != files.is_empty(), "expected code or files");
    if files.is_empty() {
        unum_proto::runtime::RuntimeFault::check_bytes("CAPSULE_SOURCE_LIMIT", code.len(), SOURCE_BYTES)?;
        ensure!(!code.trim().is_empty() && !code.contains('\0'), "invalid capsule code");
        return Ok(());
    }
    ensure!(files.get("server.js").is_some_and(|s| !s.trim().is_empty()), "expected server.js");
    super::project::check_sources(files)?;
    for path in files.keys() {
        ensure!(
            path.len() <= 200
                && path.split('/').all(|s| !s.is_empty()
                    && !s.starts_with('.')
                    && s.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-.".contains(&b))),
            "invalid capsule path"
        );
        ensure!(
            path == "capsule.json"
                || path == "feeds.json"
                || path.ends_with(".js")
                || (path.starts_with("public/")
                    && [".html", ".txt", ".css", ".json"].iter().any(|ext| path.ends_with(ext))),
            "unsupported file type"
        );
    }
    Ok(())
}

// Mutate a private draft only. A failed edit never reaches put_pod or the viewer.
fn apply_edits(files: &mut Files, edits: &Value) -> Result<()> {
    let edits = edits.as_array().context("expected edits")?;
    ensure!((1..=32).contains(&edits.len()), "expected 1-32 edits");
    for (index, edit) in edits.iter().enumerate() {
        let path = super::field(edit, "path")?;
        let old = super::field(edit, "oldText")?;
        let new = super::field(edit, "newText")?;
        let step = index + 1;
        ensure!(!old.is_empty() && old != new, "edit {step}: empty or unchanged match");
        let text = files.get_mut(path).with_context(|| format!("edit {step}: file not found: {path}"))?;
        let start = text.find(old).with_context(|| format!("edit {step}: no exact match in {path}"))?;
        // rfind also detects overlapping matches such as aa in aaa.
        ensure!(
            text.rfind(old) == Some(start),
            "edit {step}: ambiguous match in {path}; include more context"
        );
        ensure!(text.len() - old.len() + new.len() <= SOURCE_BYTES, "edit {step}: file too large");
        text.replace_range(start..start + old.len(), new);
    }
    Ok(())
}

fn apply_changes(files: &mut Files, changes: &Value) -> Result<()> {
    let changes = changes.as_object().context("expected path to text or null")?;
    ensure!(!changes.is_empty(), "expected at least one change");
    for (path, value) in changes {
        if value.is_null() {
            files.remove(path).context("file not found")?;
        } else {
            files.insert(path.clone(), value.as_str().context("expected file text")?.to_owned());
        }
    }
    Ok(())
}

fn browser_bundle(files: Files, revision: i64, generation: i64) -> Result<PodBrowser> {
    let (html, js, css) = browser_files(&files).context("missing browser files")?;
    Ok(PodBrowser {
        revision,
        generation,
        html: html.into(),
        js: js.into(),
        css: css.into(),
        assets: files
            .into_iter()
            .filter_map(|(path, text)| {
                let name = path.strip_prefix("public/")?;
                (!matches!(name, "app.js" | "app.css") && (name.ends_with(".js") || name.ends_with(".css")))
                    .then(|| (name.to_owned(), text))
            })
            .collect(),
    })
}

fn browser_files(files: &Files) -> Option<(&str, &str, &str)> {
    Some((files.get("public/app.html")?, files.get("public/app.js")?, files.get("public/app.css")?))
}

#[derive(Clone, Copy)]
pub(crate) enum Access<'a> {
    Owner(&'a crate::policy::Policy),
    Browser,
}

enum Action {
    Form(Files),
    Http(PodRequest),
}
impl Action {
    fn read_only(&self) -> bool {
        match self {
            Self::Form(f) => f.is_empty(),
            Self::Http(r) => r.method == "GET",
        }
    }
    fn validate(&self) -> Result<()> {
        let r = match self {
            Self::Form(f) => return validate_fields(f),
            Self::Http(r) => r,
        };
        if let Some(body) = &r.body {
            unum_proto::runtime::RuntimeFault::check_bytes(
                "CAPSULE_INPUT_LIMIT",
                body.len(),
                unum_proto::runtime::CAPSULE_POST_BYTES,
            )?;
        }
        let path = r.path.split('?').next().unwrap_or_default();
        ensure!(
            r.path.len() <= 2048
                && path.starts_with('/')
                && !path.contains("//")
                && !path.split('/').any(|s| matches!(s, "." | ".."))
                && path.bytes().all(|b| b.is_ascii_alphanumeric() || b"/._-~".contains(&b))
                && !r.path.contains('#')
                && !r.path.chars().any(char::is_control),
            "expected local path"
        );
        ensure!(
            match r.method.as_str() {
                "GET" => r.body.is_none() && r.content_type.is_none(),
                "POST" => matches!(r.content_type.as_deref(), None | Some("application/json" | "text/plain")),
                _ => false,
            },
            "invalid capsule request"
        );
        Ok(())
    }
}
fn execution(
    code: String,
    files: Files,
    action: Action,
    storage: BTreeMap<String, Value>,
) -> Result<Execution> {
    validate_source(&code, &files)?;
    action.validate()?;
    let form = matches!(action, Action::Form(_));
    let mut req = Execution {
        pg_host: false,
        policy: Default::default(),
        bindings: None,
        capsule: true,
        live: false,
        code: [BOOTSTRAP, include_str!("capsule_db.js")].concat(),
        modules: Default::default(),
        args: serde_json::json!({}),
        storage,
        inputs: Default::default(),
        responses: Default::default(),
        tool_results: Default::default(),
        tests: String::new(),
    };
    if files.is_empty() {
        let Action::Form(fields) = action else { bail!("HTTP requests require server.js") };
        req.modules.insert("view.js".into(), code);
        req.args["fields"] = serde_json::to_value(fields)?;
        req.code.push_str(LEGACY);
    } else {
        let http = match action {
            Action::Http(r) => r,
            Action::Form(fields) => {
                let post = !fields.is_empty();
                PodRequest {
                    path: "/".into(),
                    method: if post { "POST" } else { "GET" }.into(),
                    body: post.then(|| serde_json::to_string(&fields)).transpose()?,
                    content_type: post.then(|| "application/json".into()),
                }
            }
        };
        let mut assets = Files::new();
        for (path, content) in files {
            if let Some(key) = path.strip_prefix("public/") {
                assets.insert(format!("/{key}"), content);
            } else if path.ends_with(".js") {
                req.modules.insert(path, content);
            }
        }
        req.args["assets"] = serde_json::to_value(assets)?;
        req.args["http"] = serde_json::to_value(http)?;
        req.args["form"] = Value::Bool(form);
        req.code.push_str(include_str!("pod_http.js"));
    }
    Ok(req)
}
fn checked_response(out: &Output) -> Result<PodResponse> {
    if let Some(error) = &out.error {
        bail!("capsule failed: {error}")
    }
    let response: PodResponse = serde_json::from_value(out.result.clone())?;
    unum_proto::runtime::RuntimeFault::check_bytes("CAPSULE_OUTPUT_LIMIT", response.body.len(), MAX_HTML)?;
    ensure!(
        (200..=599).contains(&response.status)
            && response.content_type.len() <= 128
            && !response.content_type.chars().any(char::is_control),
        "invalid response"
    );
    Ok(response)
}
async fn execute(req: Execution, control: &std::sync::Arc<super::Control>) -> Result<Output> {
    let WorkerMessage::Done(out) = Worker::start(req, control).await?.next().await? else {
        bail!("capsule host calls are forbidden")
    };
    if let Some(fault) = out.fault {
        return Err(fault.into());
    }
    Ok(*out)
}

// Tests use no Resources, pod id, persisted data, policy grants or live host callbacks.
pub(super) async fn preview(args: &Value, control: &std::sync::Arc<super::Control>) -> Result<Value> {
    let code = args["code"].as_str().unwrap_or_default();
    let files: Files =
        args.get("files").cloned().map(serde_json::from_value).transpose()?.unwrap_or_default();
    validate_source(code, &files)?;
    let http = args.get("requests").is_some();
    let actions: Vec<Action> = if http {
        ensure!(
            args.get("steps").is_none() && !files.is_empty(),
            "use requests with files only, without steps"
        );
        serde_json::from_value::<Vec<PodRequest>>(args["requests"].clone())?
            .into_iter()
            .map(Action::Http)
            .collect()
    } else {
        let steps: Vec<Files> =
            args.get("steps").cloned().map(serde_json::from_value).transpose()?.unwrap_or_default();
        std::iter::once(Files::new()).chain(steps).map(Action::Form).collect()
    };
    ensure!((1..=6).contains(&actions.len()), "invalid preview length");
    let mut storage = BTreeMap::new();
    let mut views = Vec::new();
    let mut total = 0;
    for action in actions {
        let read_only = action.read_only();
        let result =
            execute(execution(code.into(), files.clone(), action, storage.clone())?, control).await?;
        let (value, success) = if http {
            let response = checked_response(&result)?;
            let success = (200..300).contains(&response.status);
            (serde_json::to_value(response)?, success)
        } else {
            (Value::String(checked_html(&result)?.to_owned()), true)
        };
        total += serde_json::to_vec(&value)?.len();
        unum_proto::runtime::RuntimeFault::check_bytes("CAPSULE_OUTPUT_LIMIT", total, MAX_HTML)?;
        views.push(value);
        if read_only {
            ensure!(result.storage == storage, "GET is read-only");
        } else if success {
            storage = result.storage;
            super::catalog::storage(serde_json::to_vec(&storage)?.len())?;
        }
    }
    Ok(serde_json::json!({(if http {"responses"}else{"views"}):views}))
}
pub(super) const ICONS: &[&str] = &[
    "",
    "blocks",
    "wallet",
    "book",
    "dumbbell",
    "timer",
    "sprout",
    "chart",
    "calendar",
    "check",
    "heart",
    "music",
    "coffee",
    "briefcase",
    "plane",
    "code",
    "star",
    "house",
    "shopping",
    "car",
    "mail",
    "bell",
    "camera",
    "map",
    "globe",
    "cloud",
    "folder",
    "lock",
    "lightbulb",
    "gamepad",
    "utensils",
    "pet",
    "moon",
];
pub(super) const COLORS: &[&str] =
    &["", "blue", "indigo", "violet", "pink", "red", "orange", "emerald", "teal"];

fn check_card(description: Option<&str>, icon: Option<&str>, color: Option<&str>) -> Result<()> {
    let text = description.unwrap_or_default();
    ensure!(
        text.chars().count() <= 120 && !text.chars().any(char::is_control),
        "invalid capsule description"
    );
    ensure!(ICONS.contains(&icon.unwrap_or_default()), "invalid capsule icon");
    ensure!(COLORS.contains(&color.unwrap_or_default()), "invalid capsule color");
    Ok(())
}

// Existing automations may use legacy object names, not valid new view IDs.
fn check_existing_id(id: &str) -> Result<()> {
    super::key("capsules", id)?;
    Ok(())
}

fn card_field(row: &sqlx::any::AnyRow, key: &str) -> Result<Option<String>> {
    let value: String = row.try_get(key)?;
    Ok((!value.is_empty()).then_some(value))
}

fn check_title(title: &str) -> Result<()> {
    ensure!(
        !title.trim().is_empty() && title.chars().count() <= 100 && !title.chars().any(char::is_control),
        "invalid capsule title"
    );
    Ok(())
}

// The refresh fields are provisional until Resources::resolve_refresh.
fn summary(row: sqlx::any::AnyRow) -> Result<PodSummary> {
    let files: Files = serde_json::from_str(row.try_get("files")?)?;
    let has_view = row.try_get::<i64, _>("has_view")? == 1;
    let tools = if !has_view && files.contains_key("script.json") && !files.contains_key("capsule.json") {
        vec!["main".to_owned()]
    } else {
        super::project::manifest(&files).unwrap_or_default().into_keys().collect()
    };
    Ok(PodSummary {
        run_allowed: true,
        has_view,
        has_history: !has_view && row.try_get::<i64, _>("has_history").unwrap_or_default() == 1,
        tools,
        browser: row.try_get::<i64, _>("browser")? == 1,
        has_browser: has_view && browser_files(&files).is_some(),
        internet: false, // Derived from Run and the public fetch transport.
        personal_data: false,
        refresh: false, // resolved against live permissions after releasing the database cursor
        refresh_request: super::refresh::declaration(&files).ok().flatten().map(|d| d.request(&[])),
        id: row.try_get("id")?,
        title: row.try_get("title")?,
        description: card_field(&row, "description")?,
        icon: card_field(&row, "icon")?,
        color: card_field(&row, "color")?,
        revision: row.try_get("revision")?,
        generation: row.try_get("generation")?,
    })
}

pub(super) fn source_files(source: &PodSource) -> Files {
    if source.files.is_empty() && !source.code.is_empty() {
        Files::from([("view.js".into(), source.code.clone())])
    } else {
        source.files.clone()
    }
}

fn source_row(row: sqlx::any::AnyRow) -> Result<PodSource> {
    Ok(PodSource {
        id: row.try_get("id")?,
        title: row.try_get("title")?,
        description: card_field(&row, "description")?,
        icon: card_field(&row, "icon")?,
        color: card_field(&row, "color")?,
        revision: row.try_get("revision")?,
        code: row.try_get("code")?,
        files: serde_json::from_str(row.try_get("files")?)?,
    })
}

async fn create(
    owner: &str,
    conn: &mut sqlx::AnyConnection,
    source: PodSource,
    consent: bool,
) -> Result<PodSummary> {
    check_title(&source.title)?;
    check_card(source.description.as_deref(), source.icon.as_deref(), source.color.as_deref())?;
    validate_source(&source.code, &source.files)?;
    if !super::project::view_tools(&source.files)?.is_empty() {
        ensure!(super::project::ident(&source.id), "use a short capsule name for tools");
    }
    let reserved =
        sqlx::query("INSERT INTO capsule_ids(owner_id,id) VALUES($1,$2) ON CONFLICT(owner_id,id) DO NOTHING")
            .bind(owner)
            .bind(&source.id)
            .execute(&mut *conn)
            .await?;
    ensure!(reserved.rows_affected() == 1, Changed);
    summary(
        sqlx::query(
            "INSERT INTO capsule_projects(owner_id,id,title,code,files,browser,description,icon,color,epoch) VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)
        RETURNING id,title,description,icon,color,revision,generation,internet,browser,files,personal_data,has_view,refresh_digest",
        ).bind(owner)
        .bind(source.id)
        .bind(source.title)
        .bind(source.code)
        .bind(serde_json::to_string(&source.files)?)
        .bind(i64::from(consent && browser_files(&source.files).is_some()))
        .bind(source.description.unwrap_or_default())
        .bind(source.icon.unwrap_or_default())
        .bind(source.color.unwrap_or_default())
        .bind(uuid::Uuid::new_v4().to_string())
        .fetch_one(conn)
        .await?,
    )
}

// Lock the version before snapshotting source. Use a conditional write.
// Agent saves only guard
// revision; management also requires the exact data generation the owner saw.
async fn lock_pod(
    owner: &str,
    conn: &mut sqlx::AnyConnection,
    id: &str,
    revision: i64,
    generation: Option<i64>,
) -> Result<()> {
    ensure!((1..i64::MAX).contains(&revision), "invalid capsule revision");
    let query = if let Some(generation) = generation {
        sqlx::query("UPDATE capsule_projects SET title=title WHERE owner_id=$1 AND id=$2 AND revision=$3 AND generation=$4").bind(owner)
            .bind(id)
            .bind(revision)
            .bind(generation)
    } else {
        sqlx::query("UPDATE capsule_projects SET title=title WHERE owner_id=$1 AND id=$2 AND revision=$3")
            .bind(owner)
            .bind(id)
            .bind(revision)
    };
    let result = query.execute(conn).await?;
    ensure!(result.rows_affected() == 1, Changed);
    Ok(())
}

// Card changes invalidate stale edits without rewriting source or resetting grants.
async fn update_card(
    owner: &str,
    conn: &mut sqlx::AnyConnection,
    id: &str,
    title: String,
    description: Option<String>,
    icon: Option<String>,
    color: Option<String>,
) -> Result<PodSummary> {
    check_title(&title)?;
    check_card(description.as_deref(), icon.as_deref(), color.as_deref())?;
    summary(sqlx::query(
        "UPDATE capsule_projects SET title=$2,description=COALESCE($4,description),
        icon=COALESCE($5,icon),color=COALESCE($6,color),revision=revision+1 WHERE owner_id=$1 AND id=$3
        RETURNING id,title,description,icon,color,revision,generation,internet,browser,files,personal_data,has_view,refresh_digest,
        CASE WHEN has_view=0 AND EXISTS(SELECT 1 FROM capsule_history WHERE owner_id=$1 AND id=$3) THEN 1 ELSE 0 END AS has_history",
    ).bind(owner)
    .bind(title)
    .bind(id)
    .bind(description)
    .bind(icon)
    .bind(color)
    .fetch_one(conn).await?)
}

// Caller holds the current row lock. Only code edits and restores enter history;
// permission and card changes do not consume any of the ten slots.
async fn replace(
    owner: &str,
    conn: &mut sqlx::AnyConnection,
    source: PodSource,
    has_view: bool,
    consent: bool,
) -> Result<PodSummary> {
    check_title(&source.title)?;
    check_card(source.description.as_deref(), source.icon.as_deref(), source.color.as_deref())?;
    if has_view {
        validate_source(&source.code, &source.files)?;
        if !super::project::view_tools(&source.files)?.is_empty() {
            ensure!(super::project::ident(&source.id), "use a short capsule name for tools");
        }
    }
    // A first web revision may extend an existing tool-only capsule.
    // Its automation can only gain a view through a reviewed capsule_save.
    sqlx::query("INSERT INTO capsule_ids(owner_id,id) VALUES($1,$2) ON CONFLICT(owner_id,id) DO NOTHING")
        .bind(owner)
        .bind(&source.id)
        .execute(&mut *conn)
        .await?;
    sqlx::query(
        "INSERT INTO capsule_history(owner_id,id,revision,title,description,icon,color,code,files,has_view)
        SELECT owner_id,id,revision,title,description,icon,color,code,files,has_view FROM capsule_projects WHERE owner_id=$1 AND id=$2",
    ).bind(owner)
    .bind(&source.id)
    .execute(&mut *conn)
    .await?;
    sqlx::query(
        "DELETE FROM capsule_history WHERE owner_id=$1 AND id=$2 AND revision NOT IN
        (SELECT revision FROM capsule_history WHERE owner_id=$1 AND id=$2 ORDER BY revision DESC LIMIT 9)",
    )
    .bind(owner)
    .bind(&source.id)
    .execute(&mut *conn)
    .await?;
    let mut saved = summary(
        sqlx::query(
            "UPDATE capsule_projects SET title=$2,code=$3,files=$4,has_view=$6,description=COALESCE($8,description),icon=COALESCE($9,icon),color=COALESCE($10,color),internet=0,browser=$7,personal_data=0,refresh_digest='',revision=revision+1
        WHERE owner_id=$1 AND id=$5 RETURNING id,title,description,icon,color,revision,generation,internet,browser,files,personal_data,has_view,refresh_digest",
        ).bind(owner)
        .bind(source.title)
        .bind(source.code)
        .bind(serde_json::to_string(&source.files)?)
        .bind(source.id)
        .bind(i64::from(has_view))
        .bind(i64::from(consent && has_view && browser_files(&source.files).is_some()))
        .bind(source.description).bind(source.icon).bind(source.color)
        .fetch_one(&mut *conn)
        .await?,
    )?;
    if super::access::prune(conn, owner, &saved.id).await? {
        saved.generation += 1;
    }
    Ok(saved)
}

/// A read that names no generation asks for the current data. If a commit such as a
/// refresh lands while it runs, read once more instead of failing the view.
async fn current_read<T, F: Future<Output = Result<T>>>(current: bool, read: impl Fn() -> F) -> Result<T> {
    match read().await {
        Err(e) if current && e.is::<Changed>() => read().await,
        result => result,
    }
}

impl Resources {
    pub(crate) async fn pod_source(&self, id: &str) -> Result<PodSource> {
        check_existing_id(id)?;
        source_row(
            sqlx::query("SELECT id,title,description,icon,color,revision,code,files FROM capsule_projects WHERE owner_id=$1 AND id=$2").bind(self.db.owner.to_string())
                .bind(id)
                .fetch_optional(&self.db.pool)
                .await?
                .context("capsule not found")?,
        )
    }

    pub(super) async fn read_pod_files(&self, args: &Value) -> Result<Value> {
        use serde_json::json;
        let source = self.pod_source(super::field(args, "id")?).await?;
        if let Some(rev) = args.get("revision") {
            ensure!(rev.as_i64() == Some(source.revision), Changed);
        }
        let mut result = json!({"capsule":source.id,"title":source.title,"revision":source.revision});
        for (key, value) in
            [("description", &source.description), ("icon", &source.icon), ("color", &source.color)]
        {
            if let Some(value) = value {
                result[key] = json!(value);
            }
        }
        if args["list"] == true {
            ensure!(args.get("path").is_none(), "choose list or path");
            let mut sizes: BTreeMap<_, _> = source.files.iter().map(|(p, t)| (p.as_str(), t.len())).collect();
            if sizes.is_empty() {
                sizes.insert("view.js", source.code.len());
            }
            result["sizes"] = json!(sizes);
        } else if let Some(path) = args.get("path") {
            let path = path.as_str().context("expected file path")?;
            let path = path.strip_prefix("./").unwrap_or(path);
            let text = if source.files.is_empty() && path == "view.js" {
                &source.code
            } else {
                source.files.get(path).context("file not found")?
            };
            let offset = args["offset"].as_u64().unwrap_or_default() as usize;
            let limit = args["limit"].as_u64().unwrap_or(8000) as usize;
            ensure!((1..=16000).contains(&limit) && offset <= text.chars().count(), "invalid range");
            let mut chars = text.chars().skip(offset);
            let content: String = chars.by_ref().take(limit).collect();
            if chars.next().is_some() {
                result["next_offset"] = json!(offset + limit);
            }
            result["path"] = json!(path);
            result["content"] = json!(content);
        } else {
            let mut all = json!(source);
            all["capsule"] = all.as_object_mut().unwrap().remove("id").unwrap();
            return Ok(all);
        }
        Ok(result)
    }

    // Resolve the complete draft once. Never replay an approved patch on a fresh read.
    pub(super) async fn prepare_save(&self, args: &Value) -> Result<(PodSource, Files, Option<String>)> {
        let id = super::field(args, "id")?;
        check_id(id)?;
        let revision = args["revision"].as_i64().context("missing revision")?;
        let mut before = Files::new();
        let mut epoch = None;
        let base = if revision == 0 {
            None
        } else {
            let row=sqlx::query("SELECT id,title,description,icon,color,revision,code,files,epoch FROM capsule_projects WHERE owner_id=$1 AND id=$2").bind(self.db.owner.to_string())
                .bind(id).fetch_optional(&self.db.pool).await?.context(Changed)?;
            epoch = Some(row.try_get("epoch")?);
            let old = source_row(row)?;
            ensure!(revision == old.revision, Changed);
            before = source_files(&old);
            Some(old)
        };
        let source: PodSource = if args.get("changes").is_none() && args.get("edits").is_none() {
            serde_json::from_value(args.clone())?
        } else {
            let mut source = base.context(Changed)?;
            if let Some(title) = args.get("title") {
                source.title = title.as_str().context("expected title")?.to_owned();
            }
            for (key, target) in [
                ("description", &mut source.description),
                ("icon", &mut source.icon),
                ("color", &mut source.color),
            ] {
                if let Some(value) = args.get(key) {
                    *target = Some(value.as_str().context("expected card string")?.to_owned());
                }
            }
            if let Some(edits) = args.get("edits") {
                ensure!(args.get("changes").is_none(), "choose changes or edits");
                if source.files.is_empty() {
                    let mut legacy = Files::from([("view.js".into(), source.code)]);
                    apply_edits(&mut legacy, edits)?;
                    source.code = legacy.remove("view.js").context("missing view.js")?;
                } else {
                    apply_edits(&mut source.files, edits)?;
                }
            } else {
                ensure!(!source.files.is_empty(), "single-module capsules use code or edits");
                apply_changes(&mut source.files, &args["changes"])?;
            }
            source
        };
        validate_source(&source.code, &source.files)?;
        self.check_refresh(&source).await?;
        Ok((source, before, epoch))
    }

    #[cfg(test)]
    async fn save_pod_files(&self, args: &Value, consent: bool) -> Result<PodSummary> {
        let (source, _, epoch) = self.prepare_save(args).await?;
        self.commit_save(source, consent, epoch.as_deref()).await
    }

    pub(crate) async fn put_pod(&self, source: PodSource, consent: bool) -> Result<PodSummary> {
        self.commit_save(source, consent, None).await
    }

    pub(super) async fn commit_save(
        &self,
        source: PodSource,
        consent: bool,
        epoch: Option<&str>,
    ) -> Result<PodSummary> {
        check_id(&source.id)?;
        let owner = self.db.owner.to_string();
        let consent = consent && run_decision(&self.db.policy().await?, &source.id) == Decision::Ask;
        let mut tx = self.db.pool.begin().await?;
        let saved = if source.revision == 0 {
            create(&owner, &mut tx, source, consent).await?
        } else {
            lock_pod(&owner, &mut tx, &source.id, source.revision, None).await?;
            // Tool-only projects may be removed and recreated at the same revision.
            if let Some(expected) = epoch {
                let actual: String =
                    sqlx::query_scalar("SELECT epoch FROM capsule_projects WHERE owner_id=$1 AND id=$2")
                        .bind(&owner)
                        .bind(&source.id)
                        .fetch_one(&mut *tx)
                        .await?;
                ensure!(actual == expected, Changed);
            }
            replace(&owner, &mut tx, source, true, consent).await?
        };
        tx.commit().await?;
        self.changed();
        self.resolve_refresh(saved).await
    }

    pub(crate) async fn manage_pod(
        &self,
        id: &str,
        change: PodManage,
        consent: bool,
    ) -> Result<Option<PodSummary>> {
        check_existing_id(id)?;
        let consent = consent
            && !matches!(change, PodManage::Duplicate { .. })
            && run_decision(&self.db.policy().await?, id) == Decision::Ask;
        let (revision, generation) = match &change {
            PodManage::Metadata { revision, generation, .. }
            | PodManage::Rename { revision, generation, .. }
            | PodManage::Duplicate { revision, generation, .. }
            | PodManage::Delete { revision, generation }
            | PodManage::Restore { revision, generation, .. } => (*revision, *generation),
        };
        let owner = self.db.owner.to_string();
        let mut tx = self.db.pool.begin().await?;
        lock_pod(&owner, &mut tx, id, revision, Some(generation)).await?;
        ensure!(
            matches!(
                &change,
                PodManage::Restore { .. } | PodManage::Metadata { .. } | PodManage::Delete { .. }
            ) || sqlx::query_scalar::<_, i64>(
                "SELECT has_view FROM capsule_projects WHERE owner_id=$1 AND id=$2"
            )
            .bind(&owner)
            .bind(id)
            .fetch_one(&mut *tx)
            .await?
                == 1,
            "use automation settings"
        );
        let result = match change {
            PodManage::Rename { title, .. } => {
                Some(update_card(&owner, &mut tx, id, title, None, None, None).await?)
            }
            PodManage::Metadata { title, description, icon, color, .. } => {
                Some(update_card(&owner, &mut tx, id, title, description, icon, color).await?)
            }
            PodManage::Duplicate { title, .. } => {
                let mut source = source_row(
                    sqlx::query("SELECT id,title,description,icon,color,revision,code,files FROM capsule_projects WHERE owner_id=$1 AND id=$2").bind(&owner)
                        .bind(id)
                        .fetch_one(&mut *tx)
                        .await?,
                )?;
                source.id = new_id();
                if let Some(title) = title {
                    source.title = title;
                }
                Some(create(&owner, &mut tx, source, consent).await?)
            }
            PodManage::Delete { .. } => {
                // Also cover directly seeded rows that bypassed create().
                sqlx::query(
                    "INSERT INTO capsule_ids(owner_id,id) VALUES($1,$2) ON CONFLICT(owner_id,id) DO NOTHING",
                )
                .bind(&owner)
                .bind(id)
                .execute(&mut *tx)
                .await?;
                super::access::clear(&mut tx, &owner, id).await?;
                self.db.clear_capsule_rules(&mut tx, id).await?;
                // Cascades history. The durable reservation contains the ID alone.
                sqlx::query("DELETE FROM capsule_projects WHERE owner_id=$1 AND id=$2")
                    .bind(&owner)
                    .bind(id)
                    .execute(&mut *tx)
                    .await?;
                None
            }
            PodManage::Restore { source_revision, .. } => {
                let row=sqlx::query("SELECT id,title,description,icon,color,revision,code,files,has_view FROM capsule_history WHERE owner_id=$1 AND id=$2 AND revision=$3").bind(&owner)
                    .bind(id).bind(source_revision).fetch_optional(&mut *tx).await?.context(Changed)?;
                let has_view = row.try_get::<i64, _>("has_view")? == 1;
                // Unlike a save patch, a historical snapshot replaces even empty fields.
                let mut source = source_row(row)?;
                source.description.get_or_insert_default();
                source.icon.get_or_insert_default();
                source.color.get_or_insert_default();
                Some(replace(&owner, &mut tx, source, has_view, consent).await?)
            }
        };
        tx.commit().await?;
        if result.is_none() {
            self.db.changed("policy");
            self.db.changed("instructions");
        }
        self.changed();
        Ok(match result {
            Some(summary) => Some(self.resolve_refresh(summary).await?),
            None => None,
        })
    }

    pub(crate) async fn pod_history(&self, id: &str) -> Result<Vec<PodRevision>> {
        check_existing_id(id)?;
        let rows = sqlx::query(
            "SELECT revision,title,description,icon,color FROM capsule_projects WHERE owner_id=$1 AND id=$2 UNION ALL
            SELECT revision,title,description,icon,color FROM capsule_history WHERE owner_id=$1 AND id=$2 ORDER BY revision DESC",
        ).bind(self.db.owner.to_string())
        .bind(id)
        .fetch_all(&self.db.pool)
        .await?;
        ensure!(!rows.is_empty(), "capsule not found");
        rows.into_iter()
            .map(|row| {
                Ok(PodRevision {
                    revision: row.try_get("revision")?,
                    title: row.try_get("title")?,
                    description: card_field(&row, "description")?,
                    icon: card_field(&row, "icon")?,
                    color: card_field(&row, "color")?,
                })
            })
            .collect()
    }

    pub(crate) async fn pod_revision(&self, id: &str, revision: i64) -> Result<PodSource> {
        check_existing_id(id)?;
        source_row(
            sqlx::query(
                "SELECT id,title,description,icon,color,revision,code,files FROM capsule_projects WHERE owner_id=$1 AND id=$2 AND revision=$3 UNION ALL
            SELECT id,title,description,icon,color,revision,code,files FROM capsule_history WHERE owner_id=$1 AND id=$2 AND revision=$3",
            ).bind(self.db.owner.to_string())
            .bind(id)
            .bind(revision)
            .fetch_optional(&self.db.pool)
            .await?
            .context(Changed)?,
        )
    }

    pub(crate) async fn import_pod(&self, export: PodExport, consent: bool) -> Result<PodSummary> {
        let (format, title, description, icon, color, code, files) = match export {
            PodExport::Single { title, description, icon, color, code, format } => {
                (format, title, description, icon, color, code, Files::new())
            }
            PodExport::Project { title, description, icon, color, files, format } => {
                (format, title, description, icon, color, String::new(), files)
            }
        };
        ensure!(matches!(format.as_str(), "unum-capsule-v1" | "unum-pod-v1"), "invalid capsule format");
        self.put_pod(
            PodSource { id: new_id(), revision: 0, title, description, icon, color, code, files },
            consent,
        )
        .await
    }

    // A permission change invalidates outstanding views, approvals and source edits.
    pub(crate) async fn set_pod_permission(
        &self,
        id: &str,
        change: PodPermission,
        policy: &crate::policy::Policy,
    ) -> Result<()> {
        check_id(id)?;
        // Do not persist the retired Internet switch, even from older clients.
        if change.browser == Some(true) {
            ensure!(view_allowed(policy, id), "browser not permitted");
            let source = self.pod_source(id).await?;
            ensure!(source.revision == change.revision, Changed);
            ensure!(browser_files(&source.files).is_some(), "missing browser files");
        }
        // Validate the declaration for older clients. This bit never grants access.
        if change.refresh == Some(true) {
            self.refresh_digest(id, change.revision).await?;
        }
        let result = sqlx::query(
            "UPDATE capsule_projects SET internet=$2,browser=COALESCE($3,browser),personal_data=$4,refresh_digest='',revision=revision+1 WHERE owner_id=$1 AND id=$5 AND revision=$6 AND has_view=1",
        ).bind(self.db.owner.to_string())
        .bind(0_i64)
        .bind(change.browser.map(|yes|i64::from(yes && run_decision(policy,id)==Decision::Ask)))
        .bind(0_i64)
        .bind(id)
        .bind(change.revision)
        .execute(&self.db.pool)
        .await?;
        ensure!(result.rows_affected() == 1, Changed);
        self.changed();
        Ok(())
    }

    pub(crate) async fn pod_browser(&self, id: &str, revision: i64) -> Result<PodBrowser> {
        check_id(id)?;
        // Read consent, versions and exact assets together, without executing server.js.
        let row = sqlx::query(
            "SELECT revision,generation,browser,files FROM capsule_projects WHERE owner_id=$1 AND id=$2",
        )
        .bind(self.db.owner.to_string())
        .bind(id)
        .fetch_one(&self.db.pool)
        .await?;
        ensure!(row.try_get::<i64, _>("revision")? == revision, Changed);
        ensure!(
            browser_enabled(&self.db.policy().await?, id, row.try_get::<i64, _>("browser")? == 1),
            "browser not permitted"
        );
        let files = serde_json::from_str(row.try_get("files")?)?;
        browser_bundle(files, revision, row.try_get("generation")?)
    }

    fn check_scope(&self, app: &crate::UserScope) -> Result<()> {
        ensure!(
            app.is_active()
                && app.owner == self.db.owner
                && app.owner == app.store.db.owner
                && app.owner == app.runtime.db.owner,
            Changed
        );
        Ok(())
    }

    pub(crate) async fn run_pod(
        &self,
        app: &crate::UserScope,
        id: &str,
        input: PodInput,
        policy: &crate::policy::Policy,
    ) -> Result<PodView> {
        self.check_scope(app)?;
        let current = input.generation.is_none() && input.fields.is_empty();
        current_read(current, || async {
            let (mut snapshot, req) = self.prepare_pod_with_policy(id, input.clone(), policy).await?;
            let out = grants::execute(app, id, &mut snapshot, req).await?;
            self.finish_pod(id, snapshot, out).await
        })
        .await
    }

    #[cfg(test)]
    async fn prepare_pod(&self, id: &str, input: PodInput) -> Result<(Snapshot, Execution)> {
        self.prepare_pod_with_policy(id, input, &Default::default()).await
    }

    #[cfg(test)]
    pub(super) async fn prepare_pod_generation(&self, id: &str, input: PodInput) -> Result<i64> {
        Ok(self.prepare_pod(id, input).await?.0.generation)
    }

    async fn prepare_pod_with_policy(
        &self,
        id: &str,
        input: PodInput,
        policy: &crate::policy::Policy,
    ) -> Result<(Snapshot, Execution)> {
        check_id(id)?;
        let PodInput { revision, generation, fields } = input;
        self.prepare_action(id, revision, generation, Action::Form(fields), Access::Owner(policy)).await
    }
    // The browser route is owner-authenticated. Do not execute server.js or
    // advance the local generation for external subresource requests.
    async fn check_internet(&self, id: &str, revision: i64, generation: i64) -> Result<()> {
        let row = sqlx::query(
            "SELECT revision,generation,browser FROM capsule_projects WHERE owner_id=$1 AND id=$2",
        )
        .bind(self.db.owner.to_string())
        .bind(id)
        .fetch_one(&self.db.pool)
        .await?;
        ensure!(
            row.try_get::<i64, _>("revision")? == revision
                && row.try_get::<i64, _>("generation")? == generation,
            Changed
        );
        let p = self.db.policy().await?;
        ensure!(browser_enabled(&p, id, row.try_get::<i64, _>("browser")? == 1), "internet not permitted");
        Ok(())
    }
    pub(crate) async fn pod_http(
        &self,
        app: &crate::UserScope,
        id: &str,
        input: PodHttpInput,
        access: Access<'_>,
    ) -> Result<PodHttpOutput> {
        self.check_scope(app)?;
        check_id(id)?;
        if matches!(access, Access::Browser)
            && (input.request.path.starts_with("https://") || input.request.path.starts_with("http://"))
        {
            let PodHttpInput { revision, generation, request } = input;
            let generation = generation.context("generation required")?;
            ensure!(
                request.method == "GET" && request.body.is_none() && request.content_type.is_none(),
                "GET only"
            );
            self.check_internet(id, revision, generation).await?;
            let origin = reqwest::Url::parse(&request.path)?.origin().ascii_serialization();
            let global = app.store.policy().await?;
            let access = super::access::effective(super::access::load(app, id).await?, &global);
            ensure!(access.network.get(&origin).is_some_and(|d| d == "allow"), "network not permitted");
            let response =
                https::frontend(&request.path, self.control.policy()).await.unwrap_or_else(|error| {
                    let body = if let Some(f) = error.downcast_ref::<unum_proto::runtime::RuntimeFault>() {
                        self.control.report(f);
                        f.message().to_owned()
                    } else {
                        error.to_string()
                    };
                    PodResponse { status: 502, content_type: "text/plain".into(), body }
                });
            self.check_internet(id, revision, generation).await?;
            ensure!(
                app.store.policy().await?.revision == global.revision
                    && super::access::load(app, id).await?.revision == access.revision,
                Changed
            );
            return Ok(PodHttpOutput { revision, generation, response });
        }
        // Reserved bridge routes never fall through to capsule-authored HTTP handlers.
        if input.request.path.starts_with("/api/__unum/") {
            ensure!(
                matches!(access, Access::Browser) && input.request.path == "/api/__unum/call",
                "unknown bridge operation"
            );
            return self.view_call(app, id, input).await;
        }
        Ok(self.local_http(app, id, input, access, None).await?.0)
    }
    pub(crate) async fn browser_http(
        &self,
        app: &crate::UserScope,
        session: uuid::Uuid,
        id: &str,
        input: unum_proto::pods::PodBridgeInput,
    ) -> Result<unum_proto::pods::PodBridgeOutput> {
        use unum_proto::pods::PodBridgeOutput;
        self.check_scope(app)?;
        check_id(id)?;
        let stream = input.stream;
        let input =
            PodHttpInput { revision: input.revision, generation: input.generation, request: input.request };
        if !stream || input.request.path.starts_with("/api/__unum/") {
            return Ok(PodBridgeOutput {
                output: self.pod_http(app, id, input, Access::Browser).await?,
                stream: None,
            });
        }
        if input.request.path.starts_with("http://") || input.request.path.starts_with("https://") {
            let PodHttpInput { revision, generation, request } = input;
            let generation = generation.context("generation required")?;
            ensure!(
                request.method == "GET" && request.body.is_none() && request.content_type.is_none(),
                "GET only"
            );
            self.check_internet(id, revision, generation).await?;
            let origin = https::check_url(&request.path)?.origin().ascii_serialization();
            let policy = app.store.policy().await?;
            let access = super::access::effective(super::access::load(app, id).await?, &policy);
            ensure!(access.network.get(&origin).is_some_and(|v| v == "allow"), "network not permitted");
            let (response, body) = https::frontend_stream(&request.path, self.control.policy()).await?;
            self.check_internet(id, revision, generation).await?;
            super::access::check_stamp(&self.db, id, access.revision, Some(generation)).await?;
            ensure!(app.store.policy().await?.revision == policy.revision, Changed);
            let stream = if matches!(response.status, 204 | 205 | 304) {
                None
            } else {
                Some(
                    self.deliveries
                        .insert(
                            app,
                            session,
                            id,
                            revision,
                            generation,
                            policy.revision,
                            access.revision,
                            body,
                        )
                        .await?,
                )
            };
            return Ok(PodBridgeOutput { output: PodHttpOutput { revision, generation, response }, stream });
        }
        let (output, stream) = self.local_http(app, id, input, Access::Browser, Some(session)).await?;
        Ok(PodBridgeOutput { output, stream })
    }
    async fn local_http(
        &self,
        app: &crate::UserScope,
        id: &str,
        input: PodHttpInput,
        access: Access<'_>,
        session: Option<uuid::Uuid>,
    ) -> Result<(PodHttpOutput, Option<uuid::Uuid>)> {
        let current = input.generation.is_none() && input.request.method == "GET";
        current_read(current, || async {
            let action = Action::Http(input.request.clone());
            let (mut snapshot, req) =
                self.prepare_action(id, input.revision, input.generation, action, access).await?;
            let execution = if session.is_some() {
                Box::pin(grants::browser_response(app, id, &mut snapshot, req)).await
            } else {
                Box::pin(grants::execute(app, id, &mut snapshot, req)).await.map(|out| (out, None))
            };
            let (out, body) = match execution {
                Ok(out) => out,
                Err(e) => {
                    if let Some(fault) = e.downcast_ref::<unum_proto::runtime::RuntimeFault>() {
                        return self.fault_response(id, snapshot, fault).await.map(|v| (v, None));
                    }
                    if snapshot.claimed && !e.is::<Changed>() {
                        return self.uncertain_response(id, snapshot).await.map(|v| (v, None));
                    }
                    return Err(e);
                }
            };
            if let Some(fault) = &out.fault {
                return self.fault_response(id, snapshot, fault).await.map(|v| (v, None));
            }
            let response = match checked_response(&out) {
                Err(e) => {
                    if let Some(f) = e.downcast_ref::<unum_proto::runtime::RuntimeFault>() {
                        self.control.report(f);
                        return self.fault_response(id, snapshot, f).await.map(|v| (v, None));
                    }
                    if snapshot.claimed {
                        return self.uncertain_response(id, snapshot).await.map(|v| (v, None));
                    }
                    return Err(e);
                }
                Ok(response) if !snapshot.read_only && (200..300).contains(&response.status) => {
                    if let Err(f) = super::catalog::storage(serde_json::to_vec(&out.storage)?.len()) {
                        self.control.report(&f);
                        return self.fault_response(id, snapshot, &f).await.map(|v| (v, None));
                    }
                    response
                }
                Ok(response) => response,
            };
            let mut stream = None;
            if let (Some(session), Some(body)) = (session, body) {
                ensure!(response.body.is_empty(), "duplicate response body");
                // Reserve before commit. A handle is disclosed only on success;
                // no network or local POST is replayed if delivery fails.
                let advance = !snapshot.read_only
                    && (200..300).contains(&response.status)
                    && !(snapshot.claimed
                        && !snapshot.pg.as_ref().is_some_and(|pg| pg.dirty())
                        && out.storage == snapshot.storage);
                let generation =
                    snapshot.generation.checked_add(i64::from(advance)).context("generation overflow")?;
                match self
                    .deliveries
                    .insert(
                        app,
                        session,
                        id,
                        snapshot.revision,
                        generation,
                        snapshot.policy_revision,
                        snapshot.access_revision,
                        body,
                    )
                    .await
                {
                    Ok(key) => stream = Some(key),
                    Err(_) if snapshot.claimed => {
                        return self.uncertain_response(id, snapshot).await.map(|v| (v, None));
                    }
                    Err(e) => return Err(e),
                }
            }
            match self.finish_http(id, snapshot, out, response).await {
                Ok(value) => Ok((value, stream)),
                Err(e) => {
                    if let Some(key) = stream {
                        self.deliveries.discard(key);
                    }
                    Err(e)
                }
            }
        })
        .await
    }
    async fn uncertain_response(&self, id: &str, snapshot: Snapshot) -> Result<PodHttpOutput> {
        self.fault_response(
            id,
            snapshot,
            &unum_proto::runtime::RuntimeFault {
                code: "EXTERNAL_ACTION".into(),
                actual: None,
                limit: None,
                unit: None,
            },
        )
        .await
    }
    // A fault is never a write proposal. Recheck grants and generation as for
    // a read. Do not imply an earlier external claim is safe to repeat.
    async fn fault_response(
        &self,
        id: &str,
        mut snapshot: Snapshot,
        fault: &unum_proto::runtime::RuntimeFault,
    ) -> Result<PodHttpOutput> {
        let uncertain = snapshot.claimed;
        snapshot.read_only = true;
        let out = Output {
            fault: None,
            storage: snapshot.storage.clone(),
            tests: vec![],
            trace: vec![],
            log: String::new(),
            result: Value::Null,
            files: Default::default(),
            binary_files: Default::default(),
            error: None,
        };
        let (revision, generation) = self.commit_pod(id, snapshot, out).await?;
        let error = if uncertain { "outcome_unknown" } else { fault.code.as_str() };
        let message =
            if uncertain { "The result of an external action is unknown." } else { fault.message() };
        let body = serde_json::json!({
            "ok": false, "error": error, "cause": fault.code, "message": message, "retryable": false
        })
        .to_string();
        Ok(PodHttpOutput {
            revision,
            generation,
            response: PodResponse { status: 500, content_type: "application/json".into(), body },
        })
    }
    async fn finish_http(
        &self,
        id: &str,
        mut snapshot: Snapshot,
        mut out: Output,
        response: PodResponse,
    ) -> Result<PodHttpOutput> {
        if !snapshot.read_only && !(200..300).contains(&response.status) {
            // Don't hand the bridge a fresh generation for retrying an uncertain write.
            ensure!(!snapshot.claimed, Changed);
            // Discard failed writes, but still check both versions before returning.
            out.storage = snapshot.storage.clone();
            snapshot.read_only = true;
        }
        let (revision, generation) = self.commit_pod(id, snapshot, out).await?;
        Ok(PodHttpOutput { revision, generation, response })
    }
    async fn prepare_action(
        &self,
        id: &str,
        revision: i64,
        generation: Option<i64>,
        action: Action,
        access: Access<'_>,
    ) -> Result<(Snapshot, Execution)> {
        let read_only = action.read_only();
        ensure!(read_only || generation.is_some(), "capsule generation required");
        // A single statement snapshots both versions. Don't hold a connection
        // while the disposable child runs.
        let row = sqlx::query(
            "SELECT epoch,code,files,revision,generation,storage,browser,personal_data FROM capsule_projects WHERE owner_id=$1 AND id=$2 AND has_view=1",
        ).bind(self.db.owner.to_string())
        .bind(id)
        .fetch_optional(&self.db.pool)
        .await?
        .context("capsule not found")?;
        let current: i64 = row.try_get("generation")?;
        ensure!(
            revision == row.try_get::<i64, _>("revision")? && generation.is_none_or(|g| g == current),
            Changed
        );
        let live;
        let p = match access {
            Access::Owner(p) => p,
            Access::Browser => {
                live = self.db.policy().await?;
                &live
            }
        };
        ensure!(view_allowed(p, id), "capsule not permitted");
        let files: Files = serde_json::from_str(row.try_get("files")?)?;
        let pg = if super::pg_store::requested(&files) {
            Some(
                super::pg_store::Session::bind(
                    &self.db,
                    id,
                    read_only,
                    self.control.policy(),
                    &self.control,
                    &format!("{}:{revision}:{current}", row.try_get::<String, _>("epoch")?),
                )
                .await?,
            )
        } else {
            None
        };
        let snapshot = Snapshot {
            pg,
            epoch: row.try_get("epoch")?,
            policy_revision: p.revision,
            access_revision: super::access::load_db(&self.db, id).await?.revision,

            revision,
            generation: current,
            read_only,
            http_post: matches!(&action, Action::Http(r) if r.method == "POST"),
            claimed: false,
            storage: serde_json::from_str(row.try_get("storage")?)?,
        };
        if matches!(access, Access::Browser) {
            ensure!(
                browser_enabled(p, id, row.try_get::<i64, _>("browser")? == 1)
                    && browser_files(&files).is_some(),
                "browser not permitted"
            );
            // Action::validate additionally rejects traversal and nonlocal paths.
            ensure!(matches!(&action, Action::Http(r) if r.path.starts_with("/api/")), "expected API path");
        }
        let manifest = if matches!(&action, Action::Http(r) if r.path == "/api/__unum/call") {
            files.get("capsule.json").cloned()
        } else {
            None
        };
        let mut req = execution(row.try_get("code")?, files, action, snapshot.storage.clone())?;
        if snapshot.pg.is_some() {
            super::pg_store::Session::install(&mut req);
        }
        if let Some(raw) = manifest {
            req.args["view_manifest"] = Value::String(raw);
        }
        Ok((snapshot, req))
    }

    // Commit the claim before dispatch, without holding a connection across host calls.
    // Even cancellation, process exit or a failed local commit must not release it.
    async fn claim_external_write(&self, id: &str, s: &mut Snapshot) -> Result<()> {
        ensure!(!s.read_only, "write not permitted");
        if s.claimed {
            return Ok(());
        }
        let policy = self.db.policy().await?;
        ensure!(
            policy.revision == s.policy_revision
                && view_allowed(&policy, id)
                && super::access::load_db(&self.db, id).await?.revision == s.access_revision,
            Changed
        );
        self.claim_generation(id, s).await
    }

    // Socket traffic and personal writes share the same non-replayable POST claim.
    async fn claim_generation(&self, id: &str, s: &mut Snapshot) -> Result<()> {
        if s.claimed {
            return Ok(());
        }
        let next = s.generation.checked_add(1).context("capsule generation overflow")?;
        let updated = sqlx::query(
            "UPDATE capsule_projects SET generation=$2 WHERE owner_id=$1 AND id=$3 AND revision=$4 AND generation=$5 AND has_view=1",
        ).bind(self.db.owner.to_string())
        .bind(next)
        .bind(id)
        .bind(s.revision)
        .bind(s.generation)
        .execute(&self.db.pool)
        .await?;
        ensure!(updated.rows_affected() == 1, Changed);
        s.generation = next;
        s.claimed = true;
        Ok(())
    }

    async fn finish_pod(&self, id: &str, snapshot: Snapshot, out: Output) -> Result<PodView> {
        let html = checked_html(&out)?.to_owned();
        let (revision, generation) = self.commit_pod(id, snapshot, out).await?;
        Ok(PodView { revision, generation, html })
    }
    async fn commit_pod(&self, id: &str, snapshot: Snapshot, out: Output) -> Result<(i64, i64)> {
        let p = self.db.policy().await?;
        ensure!(snapshot.policy_revision == p.revision && view_allowed(&p, id), Changed);
        ensure!(super::access::load_db(&self.db, id).await?.revision == snapshot.access_revision, Changed);
        let Snapshot { revision, mut generation, read_only, claimed, storage, pg, epoch, .. } = snapshot;
        if !read_only && let Some(pg) = pg {
            if claimed && !pg.dirty() && out.storage == storage {
                let stamp = format!("{epoch}:{revision}:{generation}");
                self.check_capsule_stamp(id, &stamp).await?;
                return Ok((revision, generation));
            }
            pg.finish(&format!("{epoch}:{revision}:{generation}"), p.revision, &out.storage).await?;
            return Ok((revision, generation + 1));
        }
        // A claim already consumed the submission. If local data also changes, advance
        // again: readers and tools could have observed the intermediate generation.
        if read_only || (claimed && out.storage == storage) {
            let current: i64 = sqlx::query_scalar(
                "SELECT COUNT(*) FROM capsule_projects WHERE owner_id=$1 AND id=$2 AND revision=$3 AND generation=$4",
            ).bind(self.db.owner.to_string())
            .bind(id)
            .bind(revision)
            .bind(generation)
            .fetch_one(&self.db.pool)
            .await?;
            ensure!(current == 1, Changed);
            // Even mutating an object returned by get() must not persist.
            ensure!(out.storage == storage, "capsule initial render is read-only");
        } else {
            let data = serde_json::to_string(&out.storage)?;
            super::catalog::storage(data.len())?;
            // Even a local-only no-op must consume the submitted generation.
            let next = generation.checked_add(1).context("capsule generation overflow")?;
            let updated = sqlx::query(
                "UPDATE capsule_projects SET storage=$2,generation=$3 WHERE owner_id=$1 AND id=$4 AND revision=$5 AND generation=$6",
            ).bind(self.db.owner.to_string())
            .bind(data)
            .bind(next)
            .bind(id)
            .bind(revision)
            .bind(generation)
            .execute(&self.db.pool)
            .await?;
            ensure!(updated.rows_affected() == 1, Changed);
            generation = next;
        }
        Ok((revision, generation))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn capsule_icon_choices() {
        let choices: std::collections::HashSet<_> = ICONS.iter().copied().collect();
        assert_eq!(choices.len(), 33); // 32 icons plus automatic selection.
        assert!(choices.contains(""));
        for key in choices {
            assert!(check_card(None, Some(key), None).is_ok(), "{key}");
        }
        assert!(check_card(None, None, None).is_ok());
        assert!(check_card(None, Some("unknown"), None).is_err());
    }

    async fn resources() -> Result<Resources> {
        Resources::memory().await
    }

    #[tokio::test]
    async fn same_id_has_independent_history_state_and_reservations() -> Result<()> {
        let primary = resources().await?;
        let other = primary.test_user().await?;
        primary.put_pod(source("demo"), false).await?;
        assert!(other.pods().await?.is_empty());
        assert!(other.pod_source("demo").await.is_err());
        assert!(other.pod_history("demo").await.is_err());
        assert!(
            other.manage_pod("demo", PodManage::Delete { revision: 1, generation: 0 }, false).await.is_err()
        );
        let mut second = source("demo");
        second.code = "// other".into();
        other.put_pod(second, false).await?;
        for r in [&primary, &other] {
            let mut edit = r.pod_source("demo").await?;
            edit.code = "// changed".into();
            r.put_pod(edit, false).await?;
        }
        assert_eq!(primary.pod_revision("demo", 1).await?.code, source("demo").code);
        assert_eq!(other.pod_revision("demo", 1).await?.code, "// other");
        let snap = other.snapshot("demo").await?;
        other.commit_capsule("demo", &snap.generation, &BTreeMap::from([("k".into(), json!(1))])).await?;
        assert!(primary.snapshot("demo").await?.storage.is_empty());
        primary.manage_pod("demo", PodManage::Delete { revision: 2, generation: 0 }, false).await?;
        assert!(primary.put_pod(source("demo"), false).await.is_err());
        assert_eq!(other.pod_history("demo").await?.len(), 2);
        assert_eq!(other.snapshot("demo").await?.storage["k"], 1);
        Ok(())
    }

    fn source(id: &str) -> PodSource {
        PodSource {
            id: id.into(),
            files: Default::default(),
            title: "Counter".into(),
            description: None,
            icon: None,
            color: None,
            revision: 0,
            code: "export default async () => '<p>0</p>'".into(),
        }
    }

    fn submit(generation: i64) -> PodInput {
        PodInput {
            revision: 1,
            generation: Some(generation),
            fields: BTreeMap::from([("action".into(), "increment".into())]),
        }
    }

    // The unit-test executable is not unum-server. Exercise the parent-side
    // boundary with proposed worker outputs, without embedding QuickJS.
    fn output() -> Output {
        Output {
            fault: None,
            tests: vec![],
            trace: vec![],
            error: None,
            log: String::new(),
            storage: BTreeMap::from([("count".into(), json!(1))]),
            result: json!("<p>1</p>"),
            files: Default::default(),
            binary_files: Default::default(),
        }
    }

    #[test]
    fn native_html_is_bounded_by_bytes_not_angle_brackets() -> Result<()> {
        let mut out = output();
        out.result = json!("<p>x</p>".repeat(MAX_HTML / 8));
        assert_eq!(checked_html(&out)?.len(), MAX_HTML);
        out.result = json!("x".repeat(MAX_HTML + 1));
        assert!(checked_html(&out).is_err());
        out.result = json!("<p>\0</p>");
        assert!(checked_html(&out).is_err());
        Ok(())
    }

    #[test]
    fn source_budget_is_shared_by_single_modules_maps_and_edits() -> Result<()> {
        let mut files = Files::new();
        validate_source(&"x".repeat(SOURCE_BYTES), &files)?;
        assert!(validate_source(&"x".repeat(SOURCE_BYTES + 1), &files).is_err());
        let changes: Files = (0..130).map(|i| (format!("{i}.js"), String::new())).collect();
        apply_changes(&mut files, &json!(changes))?;
        files.insert("server.js".into(), "return 1".into());
        let text = "x".repeat(1024 * 1024 + 1);
        apply_edits(&mut files, &json!([{"path":"server.js","oldText":"1","newText":text}]))?;
        validate_source("", &files)?;
        files.insert("0.js".into(), "x".repeat(1024 * 1024));
        assert!(validate_source("", &files).is_err());
        files.insert("0.js".into(), "\0".into());
        assert!(validate_source("", &files).is_err());
        Ok(())
    }

    #[tokio::test]
    async fn declared_tools_follow_source_across_view_upgrade_and_restore() -> Result<()> {
        let r = resources().await?;
        r.manage("capsule_create", &json!({"capsule":"math"})).await?;
        let manifest =
            json!({"tools":{"sum":{"description":"sum","entry":"op.js","inputSchema":{"type":"object"}}}});
        for (path, content) in
            [("capsule.json", manifest.to_string()), ("op.js", "export default ()=>1".into())]
        {
            r.manage("capsule_write", &json!({"capsule":"math","path":path,"content":content})).await?;
        }
        let digest = r.schedule_digest("math", Some("sum"), &json!({})).await?;
        let original = r.snapshot("math").await?;
        let state = BTreeMap::from([("n".to_owned(), json!(9))]);
        r.commit_capsule("math", &original.generation, &state).await?;
        let stamp = r.snapshot("math").await?.generation;
        let mut src = r.pod_source("math").await?;
        src.files.insert("server.js".into(), "export default {}".into());
        let saved = r.put_pod(src, false).await?;
        assert!(saved.has_view && saved.generation == 1);
        assert_eq!(saved.tools, ["sum"]);
        assert_eq!(r.schedulable_capsules().await?, ["math"]);
        assert!(serde_json::to_value(&saved)?.get("agent_tools").is_none());
        assert!(r.capsule_info("math").await?.get("agent_tools").is_none());
        assert_eq!(r.capsule_specs().await?[0].function.name, "capsule__math__sum");
        assert_eq!(r.isolated_capsule_tools().await?, ["capsule__math__sum"]);
        assert_ne!(r.schedule_digest("math", Some("sum"), &json!({})).await?, digest);
        assert!(r.check_capsule_stamp("math", &stamp).await.is_err());
        assert!(r.commit_capsule("math", &stamp, &state).await.is_err());
        assert!(
            r.manage("capsule_write", &json!({"capsule":"math","path":"op.js","content":"x"})).await.is_err()
        );
        assert!(r.remove_capsule("math", false).await.is_err());
        let revert = PodManage::Restore {
            revision: saved.revision,
            generation: 1,
            source_revision: original.revision,
        };
        let restored = r.manage_pod("math", revert, false).await?.unwrap();
        assert!(!restored.has_view);
        assert!(r.pods().await?[0].has_history);
        let change = serde_json::from_value(
            json!({"op":"metadata","title":"Math tools","description":"계산","icon":"code","color":"teal","revision":restored.revision,"generation":restored.generation}),
        )?;
        let card = r.manage_pod("math", change, false).await?.unwrap();
        assert!(card.has_history && !card.has_view);
        assert_eq!(card.id, "math");
        assert_eq!(card.icon.as_deref(), Some("code"));
        let now = r.snapshot("math").await?;
        assert_eq!(now.storage, state);
        assert_eq!(now.files, original.files);
        assert_eq!(r.schedule_digest("math", Some("sum"), &json!({})).await?, digest);
        r.put_pod(source("view"), false).await?;
        assert_eq!(r.schedulable_capsules().await?, ["math"]);
        assert!(r.schedule_digest("view", None, &json!({})).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn reviewed_save_cannot_follow_recreated_automation() -> Result<()> {
        let r = resources().await?;
        let args = json!({"capsule":"demo"});
        r.manage("capsule_create", &args).await?;
        let save = json!({"id":"demo","revision":1,"title":"New","code":"export default 1"});
        let (draft, before, epoch) = r.prepare_save(&save).await?;
        assert_eq!(before, super::super::project::initial_files());
        assert_eq!(source_files(&draft)["view.js"], "export default 1");
        r.remove_capsule("demo", false).await?;
        r.manage("capsule_create", &args).await?;
        assert!(r.commit_save(draft, true, epoch.as_deref()).await.unwrap_err().is::<Changed>());
        assert!(!r.snapshot("demo").await?.has_view);
        Ok(())
    }

    #[tokio::test]
    async fn cards_round_trip_and_restore_exact_snapshots() -> Result<()> {
        let r = resources().await?;
        let mut args = json!(source("card"));
        args["description"] = json!("한".repeat(120));
        args["icon"] = json!("wallet");
        args["color"] = json!("blue");
        let card = r.save_pod_files(&args, false).await?;
        assert_eq!(card.description.unwrap().chars().count(), 120);
        for read in
            [json!({"id":"card"}), json!({"id":"card","list":true}), json!({"id":"card","path":"view.js"})]
        {
            assert_eq!(r.read_pod_files(&read).await?["icon"], "wallet");
        }
        let renamed = r
            .manage_pod("card", PodManage::Rename { revision: 1, generation: 0, title: "New".into() }, false)
            .await?
            .unwrap();
        assert_eq!(renamed.color.as_deref(), Some("blue"));
        let edit = json!({"id":"card","revision":2,"icon":"","color":"orange","edits":[{"path":"view.js","oldText":"0","newText":"1"}]});
        let updated = r.save_pod_files(&edit, false).await?;
        assert!(updated.icon.is_none());
        assert_eq!(updated.color.as_deref(), Some("orange"));
        assert_eq!(r.pod_history("card").await?[1].icon.as_deref(), Some("wallet"));
        assert_eq!(r.pod_revision("card", 2).await?.color.as_deref(), Some("blue"));
        let full = r.put_pod(PodSource { revision: 3, ..source("card") }, false).await?;
        assert_eq!(full.color.as_deref(), Some("orange"));
        for (revision, source_revision, icon) in [(4, 2, Some("wallet")), (5, 3, None)] {
            let restored = r
                .manage_pod("card", PodManage::Restore { revision, generation: 0, source_revision }, false)
                .await?
                .unwrap();
            assert_eq!(restored.icon.as_deref(), icon);
        }
        Ok(())
    }

    #[tokio::test]
    async fn metadata_guards_and_grants() -> Result<()> {
        let r = resources().await?;
        let portable = json!({"format":"unum-capsule-v1","title":"Example","description":"Demo","color":"violet","icon":"coffee","files":{"server.js":"export default {}","public/app.html":"<p>hi</p>","public/app.js":"// a","public/app.css":""}});
        let export: PodExport = serde_json::from_value(portable.clone())?;
        assert_eq!(json!(export), portable);
        let id = r.import_pod(export, true).await?.id;
        let copy = r
            .manage_pod(&id, PodManage::Duplicate { revision: 1, generation: 0, title: None }, false)
            .await?
            .unwrap();
        assert_eq!(copy.icon.as_deref(), Some("coffee"));
        sqlx::query("UPDATE capsule_projects SET internet=1,personal_data=1 WHERE id=$1")
            .bind(&id)
            .execute(&r.db.pool)
            .await?;
        let change = json!({"op":"metadata","revision":1,"generation":0,"title":"Changed","description":"","icon":"star"});
        for (key, value) in [
            ("revision", json!(2)),
            ("generation", json!(1)),
            ("icon", json!("bad")),
            ("color", json!("black")),
            ("description", json!("한".repeat(121))),
            ("description", json!("a\nb")),
        ] {
            let mut bad = change.clone();
            bad[key] = value;
            assert!(r.manage_pod(&id, serde_json::from_value(bad)?, false).await.is_err());
        }
        let card = r.manage_pod(&id, serde_json::from_value(change)?, false).await?.unwrap();
        assert!(card.browser && card.internet && !card.personal_data);
        assert_eq!(card.color.as_deref(), Some("violet"));
        assert!(json!(card).get("description").is_none());
        assert_eq!(r.pod_browser(&id, 2).await?.js, "// a");
        assert_eq!(r.pod_history(&id).await?.len(), 1);
        Ok(())
    }

    #[tokio::test]
    async fn management_guards_versions_and_permanently_retires_deleted_ids() -> Result<()> {
        let r = resources().await?;
        r.put_pod(source("a"), false).await?;
        let (pending, _) = r.prepare_pod("a", submit(0)).await?;
        let (write, _) = r.prepare_pod("a", submit(0)).await?;
        r.finish_pod("a", write, output()).await?;
        for change in [
            PodManage::Rename { revision: 1, generation: 0, title: "stale".into() },
            PodManage::Duplicate { revision: 1, generation: 0, title: None },
            PodManage::Delete { revision: 1, generation: 0 },
        ] {
            assert!(r.manage_pod("a", change, false).await.unwrap_err().is::<Changed>());
        }
        let rename = PodManage::Rename { revision: 1, generation: 1, title: "new".into() };
        let renamed = r.manage_pod("a", rename.clone(), false).await?.unwrap();
        assert_eq!((renamed.title.as_str(), renamed.revision, renamed.generation), ("new", 2, 1));
        assert!(r.manage_pod("a", rename, false).await.is_err());
        let saved = r.put_pod(r.pod_source("a").await?, false).await?;
        assert_eq!(saved.generation, 1);
        r.set_pod_permission(
            "a",
            PodPermission {
                revision: 3,
                internet: true,
                browser: Some(false),
                personal_data: false,
                refresh: None,
            },
            &Default::default(),
        )
        .await?;
        let copy = r
            .manage_pod(
                "a",
                PodManage::Duplicate { revision: 4, generation: 1, title: Some("copy".into()) },
                false,
            )
            .await?
            .unwrap();
        assert_ne!(copy.id, "a");
        assert_eq!((copy.title.as_str(), copy.revision, copy.generation), ("copy", 1, 0));
        assert!(copy.internet && !copy.personal_data && !copy.browser);
        assert_eq!(r.pod_history(&copy.id).await?.len(), 1);
        assert!(r.prepare_pod(&copy.id, submit(0)).await?.0.storage.is_empty());
        assert_eq!(r.pod_history("a").await?.len(), 2);
        assert!(r.manage_pod("a", PodManage::Delete { revision: 4, generation: 1 }, false).await?.is_none());
        assert!(r.pod_source("a").await.is_err());
        assert!(r.pod_history("a").await.is_err());
        assert!(r.pod_revision("a", 2).await.is_err());
        assert!(r.put_pod(source("a"), false).await.is_err());
        assert!(r.finish_pod("a", pending, output()).await.is_err());
        assert_eq!(r.pods().await?.len(), 1);
        Ok(())
    }

    #[tokio::test]
    async fn restore_rotates_source_only_and_drops_grants() -> Result<()> {
        let r = resources().await?;
        r.put_pod(source("a"), false).await?;
        sqlx::query("UPDATE capsule_projects SET generation=7,storage='{\"k\":1}' WHERE id='a'")
            .execute(&r.db.pool)
            .await?;
        for revision in 1..=11 {
            let mut edit = r.pod_source("a").await?;
            edit.code = format!("// edit {revision}");
            r.put_pod(edit, false).await?;
        }
        let revisions = r.pod_history("a").await?;
        assert_eq!(
            revisions.iter().map(|r| r.revision).collect::<Vec<_>>(),
            (3..=12).rev().collect::<Vec<_>>()
        );
        assert!(r.pod_revision("a", 2).await.is_err());
        assert_eq!(r.pod_revision("a", 3).await?.code, "// edit 2");
        r.set_pod_permission(
            "a",
            PodPermission {
                revision: 12,
                internet: true,
                browser: Some(false),
                personal_data: true,
                refresh: None,
            },
            &Default::default(),
        )
        .await?;
        let restore =
            |generation, source_revision| PodManage::Restore { revision: 13, generation, source_revision };
        assert!(r.manage_pod("a", restore(6, 3), false).await.is_err());
        assert!(r.manage_pod("a", restore(7, 2), false).await.is_err());
        let saved = r.manage_pod("a", restore(7, 3), false).await?.unwrap();
        assert_eq!((saved.revision, saved.generation), (14, 7));
        assert!(saved.internet && !saved.personal_data && !saved.browser);
        assert_eq!(r.pod_source("a").await?.code, "// edit 2");
        assert_eq!(r.pod_revision("a", 13).await?.code, "// edit 11");
        assert!(r.pod_revision("a", 3).await.is_err());
        let row =
            sqlx::query("SELECT storage FROM capsule_projects WHERE id='a'").fetch_one(&r.db.pool).await?;
        assert_eq!(row.try_get::<String, _>("storage")?, r#"{"k":1}"#);
        Ok(())
    }

    #[tokio::test]
    async fn imports_are_strict_source_only_and_inert() -> Result<()> {
        let r = resources().await?;
        let export = json!({"format":"unum-pod-v1","title":"demo","code":"throw Error()"});
        for field in [
            "id",
            "revision",
            "generation",
            "files",
            "storage",
            "db_image",
            "credentials",
            "browser",
            "internet",
            "capsule_tool",
            "capsule_digest",
            "personal_data",
            "grants",
        ] {
            let mut bad = export.clone();
            bad[field] = json!({});
            assert!(serde_json::from_value::<PodExport>(bad).is_err(), "{field}");
        }
        let mut bad = export.clone();
        bad["format"] = json!("unum-pod-v2");
        assert!(r.import_pod(serde_json::from_value(bad)?, false).await.is_err());
        let bad_paths =
            json!({"format":"unum-pod-v1","title":"demo","files":{"server.js":"x","../bad.js":"x"}});
        assert!(r.import_pod(serde_json::from_value(bad_paths)?, false).await.is_err());
        assert!(r.pods().await?.is_empty());
        let export: PodExport = serde_json::from_value(export)?;
        let first = r.import_pod(export.clone(), false).await?;
        let second = r.import_pod(export, false).await?;
        assert_ne!(first.id, second.id);
        assert_eq!(r.pod_source(&first.id).await?.code, "throw Error()");
        assert!(!first.browser && first.internet && !first.personal_data);
        assert!(
            serde_json::from_value::<PodManage>(
                json!({"op":"delete","revision":1,"generation":0,"title":"unexpected"})
            )
            .is_err()
        );
        Ok(())
    }

    #[test]
    fn virtual_paths_and_modules_are_disjoint() -> Result<()> {
        let files = Files::from([
            ("server.js".into(), "export default {}".into()),
            ("public/ui.js".into(), "text".into()),
            ("lib/util.js".into(), "export const n=1".into()),
        ]);
        for path in [
            "/root.js",
            "./a.js",
            "public/../server.js",
            "public//x.txt",
            "public/.secret.txt",
            "lib/x.html",
            "public/x.exe",
            "lib\\foo.js",
        ] {
            let mut broken = files.clone();
            broken.insert(path.into(), String::new());
            assert!(validate_source("", &broken).is_err(), "{path}");
        }
        let req = execution(String::new(), files, Action::Form(Files::new()), Default::default())?;
        assert!(req.capsule && !req.pg_host);
        assert_eq!(req.modules.len(), 2);
        assert!(!req.modules.contains_key("public/ui.js"));
        assert_eq!(req.args["assets"], json!({"/ui.js":"text"}));
        assert_eq!(req.args["http"]["method"], "GET");
        for path in ["https://invalid.example", "//host", "/a/../test", "/a#f", "/a%2Fb", "/a\nb"] {
            assert!(
                Action::Http(PodRequest {
                    method: "GET".into(),
                    path: path.into(),
                    body: None,
                    content_type: None
                })
                .validate()
                .is_err()
            );
        }
        Ok(())
    }

    #[tokio::test]
    async fn legacy_fetch_policy_does_not_control_capsule_access() -> Result<()> {
        let r = resources().await?;
        let src = r.put_pod(source("a"), false).await?;
        assert!(src.internet && !src.personal_data);
        let (old, req) = r.prepare_pod("a", submit(0)).await?;
        assert!(req.args.get("names").is_none());
        let change = PodPermission {
            revision: 1,
            internet: true,
            browser: Some(false),
            personal_data: false,
            refresh: None,
        };
        let mut policy = crate::policy::Policy::default();
        policy.rules.insert("fetch".into(), crate::policy::Decision::Deny);
        r.set_pod_permission("a", change, &policy).await?;
        assert!(r.finish_pod("a", old, output()).await.is_err());
        let input = PodInput { revision: 2, ..submit(0) };
        assert_eq!(
            r.prepare_pod("a", input.clone()).await?.0.access_revision,
            r.prepare_pod_with_policy("a", input, &policy).await?.0.access_revision
        );
        assert!(r.put_pod(r.pod_source("a").await?, false).await?.internet);
        assert!(r.pods().await?[0].internet);
        Ok(())
    }

    #[tokio::test]
    async fn file_edits_preserve_siblings_and_reject_stale_or_invalid_changes() -> Result<()> {
        let r = resources().await?;
        let mut src = source("a");
        src.code.clear();
        src.files = Files::from([
            ("server.js".into(), "export default {}".into()),
            ("public/lib/a.js".into(), "abc한🙂글".into()),
        ]);
        r.put_pod(src.clone(), false).await?;
        let chunk = r
            .read_pod_files(&json!({"id":"a","revision":1,"path":"public/lib/a.js","offset":3,"limit":2}))
            .await?;
        assert_eq!(chunk["content"], "한🙂");
        assert_eq!(chunk["next_offset"], 5);
        let edit = |changes: Value| json!({"id":"a","title":"A","revision":1,"changes":changes});
        for changes in [
            json!({"server.js":null}),
            json!({"../x.js":"x"}),
            json!({"missing.js":null}),
            json!({"a.js":"x".repeat(SOURCE_BYTES)}),
        ] {
            assert!(r.save_pod_files(&edit(changes), false).await.is_err());
        }
        let patch = edit(json!({"public/lib/a.js":null,"public/lib/b.js":"// b"}));
        assert_eq!(r.save_pod_files(&patch, false).await?.revision, 2);
        assert!(r.save_pod_files(&patch, false).await.unwrap_err().is::<Changed>());
        assert!(r.read_pod_files(&json!({"id":"a","revision":1,"list":true})).await.is_err());
        let after = r.pod_source("a").await?;
        assert_eq!(after.files["server.js"], src.files["server.js"]);
        assert!(!after.files.contains_key("public/lib/a.js"));
        assert_eq!(after.files["public/lib/b.js"], "// b");
        assert_eq!(r.pod_revision("a", 1).await?.files, src.files);
        Ok(())
    }

    #[tokio::test]
    async fn exact_edits_are_sequential_atomic_and_revision_bound() -> Result<()> {
        let r = resources().await?;
        let mut src = source("shop");
        src.code.clear();
        src.files = Files::from([
            ("server.js".into(), "export default {}".into()),
            ("public/a.css".into(), "aaa한🙂글".into()),
        ]);
        r.put_pod(src.clone(), false).await?;
        let edit = |old: &str, new: &str| json!({"path":"public/a.css","oldText":old,"newText":new});
        let patch = |second: Value| json!({"id":"shop","revision":1,"edits":[edit("한🙂","새"),second]});
        for bad in [
            edit("aa", ""),
            edit("", "x"),
            edit("한", "x"),
            edit("글", "글"),
            edit("글", &"a".repeat(SOURCE_BYTES)),
            json!({"path":"absent","oldText":"a","newText":"b"}),
        ] {
            assert!(r.save_pod_files(&patch(bad), false).await.is_err());
            let original = r.pod_source("shop").await?;
            assert_eq!(original.revision, 1);
            assert_eq!(original.files, src.files);
        }
        let mut good = patch(edit("새글", ""));
        good["edits"]
            .as_array_mut()
            .unwrap()
            .push(json!({"path":"server.js","oldText":"{}","newText":"{a:1}"}));
        let saved = r.save_pod_files(&good, false).await?;
        assert_eq!(saved.title, src.title);
        assert_eq!(saved.revision, 2);
        assert!(r.save_pod_files(&good, false).await.unwrap_err().is::<Changed>());
        let result = r.pod_source("shop").await?;
        assert_eq!(result.files["public/a.css"], "aaa");
        assert_eq!(result.files["server.js"], "export default {a:1}");
        assert_eq!(r.pod_revision("shop", 1).await?.files, src.files);
        Ok(())
    }

    #[tokio::test]
    async fn legacy_code_edit_keeps_source_format() -> Result<()> {
        let r = resources().await?;
        r.put_pod(source("a"), false).await?;
        r.save_pod_files(&json!({"id":"a","revision":1,"edits":[{"path":"view.js","oldText":"<p>0</p>","newText":"<p>1</p>"}]}),false).await?;
        let updated = r.pod_source("a").await?;
        assert!(updated.files.is_empty() && updated.code.contains("<p>1</p>"));
        Ok(())
    }

    #[tokio::test]
    async fn legacy_feed_file_round_trips_without_entering_execution() -> Result<()> {
        let r = resources().await?;
        let mut original = source("a");
        original.code.clear();
        original.files = Files::from([
            ("server.js".into(), "export default {}".into()),
            ("feeds.json".into(), "opaque legacy data".into()),
        ]);
        r.put_pod(original.clone(), false).await?;
        r.put_pod(PodSource { revision: 1, ..source("a") }, false).await?;
        r.manage_pod("a", PodManage::Restore { revision: 2, generation: 0, source_revision: 1 }, false)
            .await?;
        assert_eq!(r.pod_source("a").await?.files, original.files);
        let (_, req) = r.prepare_pod("a", PodInput { revision: 3, ..submit(0) }).await?;
        assert!(!req.modules.contains_key("feeds.json"));
        assert!(!req.args.to_string().contains("opaque legacy data"));
        assert!(req.args.get("feeds").is_none());
        Ok(())
    }

    #[tokio::test]
    async fn inherited_allow_runs_new_revisions_without_persisting_a_grant() -> Result<()> {
        let r = resources().await?;
        let store = crate::store::Store::new(r.db.clone());
        let mut src = source("site");
        src.code.clear();
        src.files = Files::from([
            ("server.js".into(), "export default {}".into()),
            ("public/app.html".into(), "<main/>".into()),
            ("public/app.js".into(), "// v1".into()),
            ("public/app.css".into(), String::new()),
        ]);
        assert!(r.put_pod(src.clone(), false).await?.browser);
        assert_eq!(r.pod_browser("site", 1).await?.js, "// v1");
        src.revision = 1;
        src.files.insert("public/app.js".into(), "// v2".into());
        assert!(r.put_pod(src, true).await?.browser);
        assert!(r.pod_browser("site", 1).await.is_err());
        assert_eq!(r.pod_browser("site", 2).await?.js, "// v2");
        r.check_internet("site", 2, 0).await?;
        let mut p = store.policy().await?;
        p.rules.insert("capsule:run".into(), Decision::Ask);
        let mut p = store.set_policy(p).await?;
        assert!(!r.pods().await?[0].browser);
        assert!(r.pod_browser("site", 2).await.is_err());
        assert!(r.check_internet("site", 2, 0).await.is_err());
        let grant = PodPermission {
            revision: 2,
            browser: Some(true),
            internet: false,
            personal_data: false,
            refresh: None,
        };
        r.set_pod_permission("site", grant, &p).await?;
        assert!(r.pod_browser("site", 3).await.is_ok());
        r.check_internet("site", 3, 0).await?;
        p.rules.insert("capsule:run:site".into(), Decision::Deny);
        let mut p = store.set_policy(p).await?;
        assert!(!r.pods().await?[0].run_allowed);
        assert!(r.pod_browser("site", 3).await.is_err());
        assert!(
            r.prepare_action(
                "site",
                3,
                Some(0),
                Action::Http(PodRequest {
                    method: "POST".into(),
                    path: "/api/test".into(),
                    body: None,
                    content_type: None
                }),
                Access::Browser
            )
            .await
            .is_err()
        );
        assert!(r.check_internet("site", 3, 0).await.is_err());
        p.rules.insert("capsule:run:site".into(), Decision::Auto);
        let mut p = store.set_policy(p).await?;
        r.pod_browser("site", 3).await?;
        r.check_internet("site", 3, 0).await?;
        p.rules.insert("fetch".into(), Decision::Deny);
        store.set_policy(p).await?;
        r.pod_browser("site", 3).await?;
        r.check_internet("site", 3, 0).await?;
        Ok(())
    }

    #[tokio::test]
    async fn consent_attaches_to_reviewed_source_not_portable_json() -> Result<()> {
        let r = resources().await?;
        let export: PodExport = serde_json::from_value(
            json!({"format":"unum-capsule-v1","title":"Example","files":{"server.js":"export default {}","public/app.html":"<p>hi</p>","public/app.js":"// a","public/app.css":""}}),
        )?;
        let store = crate::store::Store::new(r.db.clone());
        let mut policy = store.policy().await?;
        policy.rules.insert("capsule:run".into(), Decision::Ask);
        store.set_policy(policy).await?;
        let old = r.import_pod(export.clone(), false).await?;
        assert!(!old.browser && r.pod_browser(&old.id, 1).await.is_err());
        let fresh = r.import_pod(export, true).await?;
        assert!(fresh.browser && fresh.internet && !fresh.personal_data);
        let copy = r
            .manage_pod(&fresh.id, PodManage::Duplicate { revision: 1, generation: 0, title: None }, true)
            .await?
            .unwrap();
        assert!(!copy.browser && !copy.personal_data);
        let mut edit = r.pod_source(&fresh.id).await?;
        edit.files.insert("public/app.js".into(), "// b".into());
        let saved = r.put_pod(edit, true).await?;
        assert!(r.pod_browser(&fresh.id, 1).await.is_err());
        assert_eq!(r.pod_browser(&fresh.id, saved.revision).await?.js, "// b");
        let saved = r.put_pod(r.pod_source(&fresh.id).await?, false).await?;
        assert!(!saved.browser);
        Ok(())
    }

    #[tokio::test]
    async fn browser_grants_require_all_assets_and_invalidate_in_flight_requests() -> Result<()> {
        let r = resources().await?;
        let store = crate::store::Store::new(r.db.clone());
        let mut policy = store.policy().await?;
        policy.rules.insert("capsule:run:site".into(), Decision::Ask);
        let policy = store.set_policy(policy).await?;
        let mut src = source("site");
        src.code.clear();
        src.files = Files::from([
            ("server.js".into(), "export default {}".into()),
            ("public/app.html".into(), "<p>test</p>".into()),
            ("public/app.js".into(), "// exact\n".into()),
        ]);
        let mut grant = PodPermission {
            revision: 1,
            internet: true,
            browser: Some(true),
            personal_data: false,
            refresh: None,
        };
        assert!(!r.put_pod(src.clone(), false).await?.has_browser);
        assert!(r.set_pod_permission("site", grant.clone(), &policy).await.is_err());
        src.files.insert("public/app.css".into(), String::new());
        src.revision = 1;
        let saved = r.put_pod(src.clone(), false).await?;
        assert!(saved.has_browser && !saved.browser);
        assert!(r.pod_browser("site", 2).await.is_err());
        assert!(r.set_pod_permission("site", grant.clone(), &policy).await.unwrap_err().is::<Changed>());
        grant.revision = 2;
        grant.personal_data = true;
        r.set_pod_permission("site", grant.clone(), &policy).await?;
        assert!(r.pods().await?[0].browser && !r.pods().await?[0].personal_data);
        assert!(r.pod_browser("site", 2).await.unwrap_err().is::<Changed>());
        assert_eq!(r.pod_browser("site", 3).await?.js, "// exact\n");
        let request = |method: &str, path: &str| {
            Action::Http(PodRequest {
                method: method.into(),
                path: path.into(),
                body: None,
                content_type: None,
            })
        };
        let prepare = |action| r.prepare_action("site", 3, Some(0), action, Access::Browser);
        for path in ["/", "/app.js", "/api/../app.js", "/api/%2e%2e/app.js", "//api/foo"] {
            assert!(prepare(request("GET", path)).await.is_err());
        }
        r.check_internet("site", 3, 0).await?;
        assert!(r.check_internet("site", 3, 1).await.is_err());
        let (read, req) = prepare(request("GET", "/api/info?q=test")).await?;
        assert!(read.read_only);
        assert!(req.args.get("names").is_none());
        let (write, _) = prepare(request("POST", "/api/info")).await?;
        let revoke = serde_json::from_value(json!({"revision":3,"internet":false,"browser":false}))?;
        r.set_pod_permission("site", revoke, &policy).await?;
        for snapshot in [read, write] {
            assert!(r.commit_pod("site", snapshot, output()).await.unwrap_err().is::<Changed>());
        }
        assert!(r.check_internet("site", 3, 0).await.is_err());
        assert!(r.check_internet("site", 4, 0).await.is_err());
        assert!(r.pod_browser("site", 4).await.is_err());
        grant.revision = 4;
        r.set_pod_permission("site", grant, &policy).await?;
        src.revision = 5;
        assert!(!r.put_pod(src, false).await?.browser);
        assert!(!r.pods().await?[0].browser);
        assert!(
            r.prepare_action("site", 6, None, request("GET", "/api/info"), Access::Browser).await.is_err()
        );
        Ok(())
    }

    #[tokio::test]
    async fn source_writes_require_exact_revision() -> Result<()> {
        let r = resources().await?;
        for id in ["", "../a", "a b", "é", &"x".repeat(65)] {
            assert!(r.put_pod(source(id), false).await.is_err());
        }
        assert_eq!(r.put_pod(source("a"), false).await?.revision, 1);
        assert!(r.put_pod(source("a"), false).await.is_err());
        let mut edit = r.pod_source("a").await?;
        edit.title = "Updated".into();
        assert_eq!(r.put_pod(edit.clone(), false).await?.revision, 2);
        assert!(r.put_pod(edit.clone(), false).await.is_err());
        edit.id = "other".into();
        assert!(r.put_pod(edit, false).await.is_err());
        let list = r.pods().await?;
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].title, "Updated");
        Ok(())
    }

    #[tokio::test]
    async fn storage_is_private_and_both_versions_guard_commit() -> Result<()> {
        let r = resources().await?;
        r.put_pod(source("a"), false).await?;
        r.put_pod(source("b"), false).await?;
        let (first, req) = r.prepare_pod("a", submit(0)).await?;
        assert!(
            !req.live && req.inputs.is_empty() && req.responses.is_empty() && req.tool_results.is_empty()
        );
        assert_eq!(req.modules["view.js"], source("a").code);
        let (race, _) = r.prepare_pod("a", submit(0)).await?;
        let view = r.finish_pod("a", first, output()).await?;
        assert_eq!(view.generation, 1);
        assert!(r.finish_pod("a", race, output()).await.is_err());
        assert!(r.prepare_pod("a", submit(0)).await.is_err());
        assert!(r.prepare_pod("b", submit(0)).await?.1.storage.is_empty());
        let (old, _) = r.prepare_pod("a", submit(1)).await?;
        r.put_pod(r.pod_source("a").await?, false).await?;
        assert!(r.finish_pod("a", old, output()).await.is_err());
        assert!(r.prepare_pod("a", submit(1)).await.is_err());
        let (_, req) = r.prepare_pod("a", PodInput { revision: 2, ..submit(1) }).await?;
        assert_eq!(req.storage["count"], 1);
        Ok(())
    }

    async fn personal_site() -> Result<Resources> {
        let r = resources().await?;
        let mut src = source("site");
        src.code.clear();
        src.files = Files::from([
            ("server.js".into(), "export default {}".into()),
            ("public/app.html".into(), "<main/>".into()),
            ("public/app.js".into(), String::new()),
            ("public/app.css".into(), String::new()),
        ]);
        r.put_pod(src, false).await?;
        r.set_pod_permission(
            "site",
            PodPermission {
                revision: 1,
                internet: false,
                browser: Some(true),
                personal_data: false,
                refresh: None,
            },
            &Default::default(),
        )
        .await?;
        Ok(r)
    }

    async fn browser_post(r: &Resources, generation: i64) -> Result<Snapshot> {
        let action = Action::Http(PodRequest {
            method: "POST".into(),
            path: "/api/save".into(),
            body: None,
            content_type: None,
        });
        Ok(r.prepare_action("site", 2, Some(generation), action, Access::Browser).await?.0)
    }

    #[tokio::test]
    async fn form_and_browser_race_for_one_durable_external_write() -> Result<()> {
        let r = personal_site().await?;
        let form = || r.prepare_pod("site", PodInput { revision: 2, ..submit(0) });
        let (mut a, _) = form().await?;
        let mut b = browser_post(&r, 0).await?;
        let (left, right) =
            tokio::join!(r.claim_external_write("site", &mut a), r.claim_external_write("site", &mut b),);
        let (mut winner, loser) = match (left, right) {
            (Ok(()), Err(e)) if e.is::<Changed>() => (a, b),
            (Err(e), Ok(())) if e.is::<Changed>() => (b, a),
            _ => panic!("exactly one submission must reach dispatch"),
        };
        // Additional calls in the winning worker share the claim.
        r.claim_external_write("site", &mut winner).await?;
        assert_eq!(winner.generation, 1);
        assert!(r.commit_pod("site", loser, output()).await.unwrap_err().is::<Changed>());
        let intermediate = browser_post(&r, 1).await?;
        assert_eq!(r.commit_pod("site", winner, output()).await?, (2, 2));
        assert!(r.commit_pod("site", intermediate, output()).await.unwrap_err().is::<Changed>());
        assert!(form().await.is_err());
        assert!(browser_post(&r, 0).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn preview_without_database_keeps_only_successful_kv_writes() -> Result<()> {
        let control = std::sync::Arc::new(crate::runtime::Control::default());
        let input = json!({"files":{"server.js":r#"export default {async fetch(req, {DB, db, storage}) {
            if (DB !== undefined || db !== undefined) throw Error('unexpected database');
            if (req.method === 'POST') await storage.set('path', new URL(req.url).pathname);
            return Response.json(await storage.get('path'), {status:req.url.endsWith('/fail') ? 409 : 200});
        }}"#},"requests":[
            {"method":"POST","path":"/api/save"},
            {"method":"POST","path":"/api/fail"},
            {"method":"GET","path":"/api/read"}
        ]});
        let result = preview(&input, &control).await?;
        let responses = &result["responses"];
        assert_eq!(responses[0]["status"], 200);
        assert_eq!(responses[1]["status"], 409);
        assert_eq!(responses[2]["body"], r#""/api/save""#);
        Ok(())
    }

    #[test]
    fn declared_database_installs_pg_only_for_bound_execution() -> Result<()> {
        let files = Files::from([
            ("capsule.json".into(), json!({"database":true}).to_string()),
            ("server.js".into(), "export default {}".into()),
        ]);
        assert!(super::super::pg_store::requested(&files));
        let mut req = execution(String::new(), files, Action::Form(Files::new()), Default::default())?;
        assert!(req.capsule && !req.pg_host);
        assert!(req.code.contains(include_str!("capsule_db.js")));
        super::super::pg_store::Session::install(&mut req);
        assert!(req.capsule && req.pg_host);
        assert!(req.code.contains(include_str!("pg_db.js")));
        assert!(!req.code.contains(include_str!("capsule_db.js")));
        Ok(())
    }
    #[tokio::test]
    async fn public_fault_does_not_publish_private_details_or_lose_a_claim() -> Result<()> {
        let r = personal_site().await?;
        let fault = unum_proto::runtime::RuntimeFault {
            code: "SQL_CALL_LIMIT".into(),
            actual: Some(33),
            limit: Some(32),
            unit: Some("calls".into()),
        };
        for claimed in [false, true] {
            let mut state = browser_post(&r, 0).await?;
            if claimed {
                r.claim_external_write("site", &mut state).await?;
            }
            let out = r.fault_response("site", state, &fault).await?;
            let body: Value = serde_json::from_str(&out.response.body)?;
            assert_eq!(body["error"], if claimed { "outcome_unknown" } else { "SQL_CALL_LIMIT" });
            assert_eq!(body["retryable"], false);
            assert!(body.get("limit").is_none());
        }
        assert!(browser_post(&r, 0).await.is_err());
        Ok(())
    }
    #[tokio::test]
    async fn external_claim_survives_cancellation_worker_error_and_http_failure() -> Result<()> {
        let r = personal_site().await?;
        let mut cancelled = browser_post(&r, 0).await?;
        r.claim_external_write("site", &mut cancelled).await?;
        drop(cancelled);
        assert!(browser_post(&r, 0).await.is_err());
        let form = || r.prepare_pod("site", PodInput { revision: 2, ..submit(1) });
        let (mut failed, _) = form().await?;
        r.claim_external_write("site", &mut failed).await?;
        let bad = Output { error: Some("failed".into()), ..output() };
        assert!(r.finish_pod("site", failed, bad).await.is_err());
        assert!(form().await.is_err());
        let failure = || Output {
            result: json!({"status":500,"body":"failed","content_type":"text/plain"}),
            ..output()
        };
        // No external call: the ordinary failure response and generation are preserved.
        let plain = r
            .finish_http("site", browser_post(&r, 2).await?, failure(), checked_response(&failure())?)
            .await?;
        assert_eq!((plain.generation, plain.response.status), (2, 500));
        let mut post = browser_post(&r, 2).await?;
        r.claim_external_write("site", &mut post).await?;
        assert!(
            r.finish_http("site", post, failure(), checked_response(&failure())?)
                .await
                .unwrap_err()
                .is::<Changed>()
        );
        assert!(browser_post(&r, 2).await.is_err());
        let state = r.snapshot("site").await?;
        assert!(state.storage.is_empty());
        let mut clean = browser_post(&r, 3).await?;
        r.claim_external_write("site", &mut clean).await?;
        let unchanged = Output { storage: Default::default(), ..output() };
        assert_eq!(r.commit_pod("site", clean, unchanged).await?, (2, 4));
        Ok(())
    }

    #[tokio::test]
    async fn views_share_chat_limits_and_still_need_grants() -> Result<()> {
        let test = crate::test_app::TestApp::new().await?;
        let r = &test.app.runtime;
        let mut src = source("many");
        src.code.clear();
        src.files = Files::from([
            ("capsule.json".into(),json!({"tools":{},"permissions":{"tools":["notes_search"]}}).to_string()),
            ("server.js".into(),"export default {async fetch(r,e){for(let i=0;i<5;i++)await e.UNUM.call('notes_search',{query:'none'});return Response.json(5)}}".into()),
        ]);
        r.put_pod(src, false).await?;
        let request =
            PodRequest { method: "GET".into(), path: "/api/info".into(), body: None, content_type: None };
        let input = || PodHttpInput { revision: 1, generation: Some(0), request: request.clone() };
        let mut access = super::super::access::load(&test.app, "many").await?;
        assert_eq!(access.tools["notes_search"], "inherit");
        assert_eq!(
            r.pod_http(&test.app, "many", input(), Access::Owner(&test.app.store.policy().await?))
                .await?
                .response
                .body,
            "5"
        );
        access.tools.insert("notes_search".into(), "deny".into());
        let mut access = super::super::access::save(&test.app, "many", access).await?;
        assert!(
            r.pod_http(&test.app, "many", input(), Access::Owner(&test.app.store.policy().await?))
                .await
                .is_err()
        );
        access.tools.insert("notes_search".into(), "allow".into());
        super::super::access::save(&test.app, "many", access).await?;
        let policy = test.app.store.policy().await?;
        assert_eq!(r.pod_http(&test.app, "many", input(), Access::Owner(&policy)).await?.response.body, "5");
        let (mut snapshot, _) =
            r.prepare_action("many", 1, Some(0), Action::Http(request), Access::Owner(&policy)).await?;
        grants::assert_shared_limits(&test.app, "many", &mut snapshot).await;
        Ok(())
    }

    #[tokio::test]
    async fn reads_and_failed_actions_never_write() -> Result<()> {
        let r = resources().await?;
        r.put_pod(source("a"), false).await?;
        let read = PodInput { revision: 1, generation: None, fields: BTreeMap::new() };
        let (snapshot, _) = r.prepare_pod("a", read.clone()).await?;
        assert!(r.finish_pod("a", snapshot, output()).await.is_err());
        assert!(r.prepare_pod("a", PodInput { generation: None, ..submit(0) }).await.is_err());
        let mut big = submit(0);
        big.fields.insert("text".into(), "x".repeat(65537));
        assert!(r.prepare_pod("a", big).await.is_err());
        for bad in [
            Output { error: Some("failed".into()), ..output() },
            Output { result: Value::Null, ..output() },
            Output { result: json!("x".repeat(MAX_HTML + 1)), ..output() },
            Output { storage: BTreeMap::from([("x".into(), json!("x".repeat(MAX_STORAGE)))]), ..output() },
        ] {
            let (snapshot, _) = r.prepare_pod("a", submit(0)).await?;
            assert!(r.finish_pod("a", snapshot, bad).await.is_err());
        }
        let (snapshot, req) = r.prepare_pod("a", read).await?;
        assert!(req.storage.is_empty());
        let view = r.finish_pod("a", snapshot, Output { storage: req.storage, ..output() }).await?;
        assert_eq!(view.generation, 0);
        Ok(())
    }
}
