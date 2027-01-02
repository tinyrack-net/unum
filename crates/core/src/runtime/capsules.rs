//! A capsule receives only its own snapshot. HTML is untrusted data for the client's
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
    capsules::{
        CapsuleBrowser, CapsuleExport, CapsuleHttpInput, CapsuleHttpOutput, CapsuleInput, CapsuleManage,
        CapsulePermission, CapsuleRequest, CapsuleResponse, CapsuleRevision, CapsuleSource, CapsuleSummary,
        CapsuleView,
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
"#;
const LEGACY: &str = r#"
const render = (await import('./view.js')).default;
if (typeof render !== 'function') throw Error('Expected a default render function');
const html = await render(args.fields, {UNUM});
if (typeof html !== "string") throw Error("Capsule must return an HTML string");
return html;
"#;

struct Snapshot {
    policy_revision: u64,
    access_revision: i64,
    revision: i64,
    read_only: bool,
    http_post: bool,
    claimed: bool,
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
pub(super) fn resolve_access(p: &Policy, s: &mut CapsuleSummary) {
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

// Mutate a private draft only. A failed edit never reaches put_capsule or the viewer.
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

fn browser_bundle(files: Files, revision: i64) -> Result<CapsuleBrowser> {
    super::project::check_sources(&files)?;
    let (html, js, css) = browser_files(&files).context("missing browser files")?;
    Ok(CapsuleBrowser {
        revision,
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
    Http(CapsuleRequest),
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
fn execution(code: String, files: Files, action: Action) -> Result<Execution> {
    validate_source(&code, &files)?;
    action.validate()?;
    let form = matches!(action, Action::Form(_));
    let mut req = Execution {
        policy: Default::default(),
        bindings: None,
        capsule: true,
        live: false,
        code: BOOTSTRAP.into(),
        modules: Default::default(),
        args: serde_json::json!({}),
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
                CapsuleRequest {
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
        req.code.push_str(include_str!("capsule_http.js"));
    }
    Ok(req)
}
fn checked_response(out: &Output) -> Result<CapsuleResponse> {
    if let Some(error) = &out.error {
        bail!("capsule failed: {error}")
    }
    let response: CapsuleResponse = serde_json::from_value(out.result.clone())?;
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

// Tests use no Resources, capsule id, persisted data, policy grants or live host callbacks.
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
        serde_json::from_value::<Vec<CapsuleRequest>>(args["requests"].clone())?
            .into_iter()
            .map(Action::Http)
            .collect()
    } else {
        let steps: Vec<Files> =
            args.get("steps").cloned().map(serde_json::from_value).transpose()?.unwrap_or_default();
        std::iter::once(Files::new()).chain(steps).map(Action::Form).collect()
    };
    ensure!((1..=6).contains(&actions.len()), "invalid preview length");
    let mut views = Vec::new();
    let mut total = 0;
    for action in actions {
        let result = execute(execution(code.into(), files.clone(), action)?, control).await?;
        let value = if http {
            serde_json::to_value(checked_response(&result)?)?
        } else {
            Value::String(checked_html(&result)?.to_owned())
        };
        total += serde_json::to_vec(&value)?.len();
        unum_proto::runtime::RuntimeFault::check_bytes("CAPSULE_OUTPUT_LIMIT", total, MAX_HTML)?;
        views.push(value);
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

fn card_field(row: &sqlx::postgres::PgRow, key: &str) -> Result<Option<String>> {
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
fn summary(row: sqlx::postgres::PgRow) -> Result<CapsuleSummary> {
    let files: Files = serde_json::from_str(row.try_get("files")?)?;
    let has_view = row.try_get::<i64, _>("has_view")? == 1;
    let tools = super::project::manifest(&files).unwrap_or_default().into_keys().collect();
    Ok(CapsuleSummary {
        run_allowed: true,
        has_view,
        has_history: !has_view && row.try_get("has_history")?,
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
    })
}

pub(super) fn source_files(source: &CapsuleSource) -> Files {
    if source.files.is_empty() && !source.code.is_empty() {
        Files::from([("view.js".into(), source.code.clone())])
    } else {
        source.files.clone()
    }
}

fn source_row(row: sqlx::postgres::PgRow) -> Result<CapsuleSource> {
    Ok(CapsuleSource {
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
    conn: &mut sqlx::PgConnection,
    source: CapsuleSource,
    consent: bool,
) -> Result<CapsuleSummary> {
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
        RETURNING id,title,description,icon,color,revision,internet,browser,files,personal_data,has_view,refresh_digest,false AS has_history",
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
async fn lock_capsule(owner: &str, conn: &mut sqlx::PgConnection, id: &str, revision: i64) -> Result<()> {
    ensure!((1..i64::MAX).contains(&revision), "invalid capsule revision");
    let query =
        sqlx::query("UPDATE capsule_projects SET title=title WHERE owner_id=$1 AND id=$2 AND revision=$3")
            .bind(owner)
            .bind(id)
            .bind(revision);
    let result = query.execute(conn).await?;
    ensure!(result.rows_affected() == 1, Changed);
    Ok(())
}

// Card changes invalidate stale edits without rewriting source or resetting grants.
async fn update_card(
    owner: &str,
    conn: &mut sqlx::PgConnection,
    id: &str,
    title: String,
    description: Option<String>,
    icon: Option<String>,
    color: Option<String>,
) -> Result<CapsuleSummary> {
    check_title(&title)?;
    check_card(description.as_deref(), icon.as_deref(), color.as_deref())?;
    summary(sqlx::query(
        "UPDATE capsule_projects SET title=$2,description=COALESCE($4,description),
        icon=COALESCE($5,icon),color=COALESCE($6,color),revision=revision+1 WHERE owner_id=$1 AND id=$3
        RETURNING id,title,description,icon,color,revision,internet,browser,files,personal_data,has_view,refresh_digest,
        has_view=0 AND EXISTS(SELECT 1 FROM capsule_history WHERE owner_id=$1 AND id=$3) AS has_history",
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
    conn: &mut sqlx::PgConnection,
    source: CapsuleSource,
    has_view: bool,
    consent: bool,
) -> Result<CapsuleSummary> {
    check_title(&source.title)?;
    check_card(source.description.as_deref(), source.icon.as_deref(), source.color.as_deref())?;
    if !has_view {
        super::project::check_sources(&source.files)?;
    } else {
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
    let saved = summary(
        sqlx::query(
            "UPDATE capsule_projects SET title=$2,code=$3,files=$4,has_view=$6,description=COALESCE($8,description),icon=COALESCE($9,icon),color=COALESCE($10,color),internet=0,browser=$7,personal_data=0,refresh_digest='',revision=revision+1
        WHERE owner_id=$1 AND id=$5 RETURNING id,title,description,icon,color,revision,internet,browser,files,personal_data,has_view,refresh_digest,EXISTS(SELECT 1 FROM capsule_history WHERE owner_id=$1 AND id=$5) AS has_history",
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
    super::access::prune(conn, owner, &saved.id).await?;
    Ok(saved)
}

impl Resources {
    pub(crate) async fn capsule_source(&self, id: &str) -> Result<CapsuleSource> {
        check_existing_id(id)?;
        source_row(
            sqlx::query("SELECT id,title,description,icon,color,revision,code,files FROM capsule_projects WHERE owner_id=$1 AND id=$2").bind(self.db.owner.to_string())
                .bind(id)
                .fetch_optional(&self.db.pool)
                .await?
                .context("capsule not found")?,
        )
    }

    pub(super) async fn read_capsule_files(&self, args: &Value) -> Result<Value> {
        use serde_json::json;
        let source = self.capsule_source(super::field(args, "id")?).await?;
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
    pub(super) async fn prepare_save(&self, args: &Value) -> Result<(CapsuleSource, Files, Option<String>)> {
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
        let source: CapsuleSource = if args.get("changes").is_none() && args.get("edits").is_none() {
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
    async fn save_capsule_files(&self, args: &Value, consent: bool) -> Result<CapsuleSummary> {
        let (source, _, epoch) = self.prepare_save(args).await?;
        self.commit_save(source, consent, epoch.as_deref()).await
    }

    pub(crate) async fn put_capsule(&self, source: CapsuleSource, consent: bool) -> Result<CapsuleSummary> {
        self.commit_save(source, consent, None).await
    }

    pub(super) async fn commit_save(
        &self,
        source: CapsuleSource,
        consent: bool,
        epoch: Option<&str>,
    ) -> Result<CapsuleSummary> {
        check_id(&source.id)?;
        let owner = self.db.owner.to_string();
        let consent = consent && run_decision(&self.db.policy().await?, &source.id) == Decision::Ask;
        let mut tx = self.db.pool.begin().await?;
        let saved = if source.revision == 0 {
            create(&owner, &mut tx, source, consent).await?
        } else {
            lock_capsule(&owner, &mut tx, &source.id, source.revision).await?;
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

    pub(crate) async fn manage_capsule(
        &self,
        id: &str,
        change: CapsuleManage,
        consent: bool,
    ) -> Result<Option<CapsuleSummary>> {
        check_existing_id(id)?;
        let consent = consent
            && !matches!(change, CapsuleManage::Duplicate { .. })
            && run_decision(&self.db.policy().await?, id) == Decision::Ask;
        let revision = match &change {
            CapsuleManage::Metadata { revision, .. }
            | CapsuleManage::Rename { revision, .. }
            | CapsuleManage::Duplicate { revision, .. }
            | CapsuleManage::Delete { revision }
            | CapsuleManage::Restore { revision, .. } => *revision,
        };
        let owner = self.db.owner.to_string();
        let mut tx = self.db.pool.begin().await?;
        lock_capsule(&owner, &mut tx, id, revision).await?;
        ensure!(
            matches!(
                &change,
                CapsuleManage::Restore { .. } | CapsuleManage::Metadata { .. } | CapsuleManage::Delete { .. }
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
            CapsuleManage::Rename { title, .. } => {
                Some(update_card(&owner, &mut tx, id, title, None, None, None).await?)
            }
            CapsuleManage::Metadata { title, description, icon, color, .. } => {
                Some(update_card(&owner, &mut tx, id, title, description, icon, color).await?)
            }
            CapsuleManage::Duplicate { title, .. } => {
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
            CapsuleManage::Delete { .. } => {
                // Also cover directly seeded rows that bypassed create().
                sqlx::query(
                    "INSERT INTO capsule_ids(owner_id,id) VALUES($1,$2) ON CONFLICT(owner_id,id) DO NOTHING",
                )
                .bind(&owner)
                .bind(id)
                .execute(&mut *tx)
                .await?;
                self.db.clear_capsule_rules(&mut tx, id).await?;
                // Cascades history. The durable reservation contains the ID alone.
                sqlx::query("DELETE FROM capsule_projects WHERE owner_id=$1 AND id=$2")
                    .bind(&owner)
                    .bind(id)
                    .execute(&mut *tx)
                    .await?;
                None
            }
            CapsuleManage::Restore { source_revision, .. } => {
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
            self.refreshes.forget(self.db.owner, id);
            self.db.changed("policy");
            self.db.changed("instructions");
        }
        self.changed();
        Ok(match result {
            Some(summary) => Some(self.resolve_refresh(summary).await?),
            None => None,
        })
    }

    pub(crate) async fn capsule_history(&self, id: &str) -> Result<Vec<CapsuleRevision>> {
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
                Ok(CapsuleRevision {
                    revision: row.try_get("revision")?,
                    title: row.try_get("title")?,
                    description: card_field(&row, "description")?,
                    icon: card_field(&row, "icon")?,
                    color: card_field(&row, "color")?,
                })
            })
            .collect()
    }

    pub(crate) async fn capsule_revision(&self, id: &str, revision: i64) -> Result<CapsuleSource> {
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

    pub(crate) async fn import_capsule(
        &self,
        export: CapsuleExport,
        consent: bool,
    ) -> Result<CapsuleSummary> {
        let (format, title, description, icon, color, code, files) = match export {
            CapsuleExport::Single { title, description, icon, color, code, format } => {
                (format, title, description, icon, color, code, Files::new())
            }
            CapsuleExport::Project { title, description, icon, color, files, format } => {
                (format, title, description, icon, color, String::new(), files)
            }
        };
        ensure!(format == "unum-capsule-v1", "invalid capsule format");
        self.put_capsule(
            CapsuleSource { id: new_id(), revision: 0, title, description, icon, color, code, files },
            consent,
        )
        .await
    }

    // A permission change invalidates outstanding views, approvals and source edits.
    pub(crate) async fn set_capsule_permission(
        &self,
        id: &str,
        change: CapsulePermission,
        policy: &crate::policy::Policy,
    ) -> Result<()> {
        check_id(id)?;
        // Do not persist the retired Internet switch, even from older clients.
        if change.browser == Some(true) {
            ensure!(view_allowed(policy, id), "browser not permitted");
            let source = self.capsule_source(id).await?;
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

    pub(crate) async fn capsule_browser(&self, id: &str, revision: i64) -> Result<CapsuleBrowser> {
        check_id(id)?;
        // Read consent, versions and exact assets together, without executing server.js.
        let row =
            sqlx::query("SELECT revision,browser,files FROM capsule_projects WHERE owner_id=$1 AND id=$2")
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
        browser_bundle(files, revision)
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

    pub(crate) async fn run_capsule(
        &self,
        app: &crate::UserScope,
        id: &str,
        input: CapsuleInput,
        policy: &crate::policy::Policy,
    ) -> Result<CapsuleView> {
        self.check_scope(app)?;
        let (mut snapshot, req) = self.prepare_capsule_with_policy(id, input, policy).await?;
        let out = grants::execute(app, id, &mut snapshot, req).await?;
        self.finish_capsule(id, snapshot, out).await
    }

    #[cfg(test)]
    async fn prepare_capsule(&self, id: &str, input: CapsuleInput) -> Result<(Snapshot, Execution)> {
        self.prepare_capsule_with_policy(id, input, &Default::default()).await
    }

    async fn prepare_capsule_with_policy(
        &self,
        id: &str,
        input: CapsuleInput,
        policy: &crate::policy::Policy,
    ) -> Result<(Snapshot, Execution)> {
        check_id(id)?;
        let CapsuleInput { revision, fields } = input;
        self.prepare_action(id, revision, Action::Form(fields), Access::Owner(policy)).await
    }
    async fn check_internet(&self, id: &str, revision: i64) -> Result<()> {
        let row = sqlx::query("SELECT revision,browser FROM capsule_projects WHERE owner_id=$1 AND id=$2")
            .bind(self.db.owner.to_string())
            .bind(id)
            .fetch_one(&self.db.pool)
            .await?;
        ensure!(row.try_get::<i64, _>("revision")? == revision, Changed);
        let p = self.db.policy().await?;
        ensure!(browser_enabled(&p, id, row.try_get::<i64, _>("browser")? == 1), "internet not permitted");
        Ok(())
    }
    pub(crate) async fn capsule_http(
        &self,
        app: &crate::UserScope,
        id: &str,
        input: CapsuleHttpInput,
        access: Access<'_>,
    ) -> Result<CapsuleHttpOutput> {
        self.check_scope(app)?;
        check_id(id)?;
        if matches!(access, Access::Browser)
            && (input.request.path.starts_with("https://") || input.request.path.starts_with("http://"))
        {
            let CapsuleHttpInput { revision, request } = input;
            ensure!(
                request.method == "GET" && request.body.is_none() && request.content_type.is_none(),
                "GET only"
            );
            self.check_internet(id, revision).await?;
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
                    CapsuleResponse { status: 502, content_type: "text/plain".into(), body }
                });
            self.check_internet(id, revision).await?;
            ensure!(
                app.store.policy().await?.revision == global.revision
                    && super::access::load(app, id).await?.revision == access.revision,
                Changed
            );
            return Ok(CapsuleHttpOutput { revision, response });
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
        input: unum_proto::capsules::CapsuleBridgeInput,
    ) -> Result<unum_proto::capsules::CapsuleBridgeOutput> {
        use unum_proto::capsules::CapsuleBridgeOutput;
        self.check_scope(app)?;
        check_id(id)?;
        let stream = input.stream;
        let input = CapsuleHttpInput { revision: input.revision, request: input.request };
        if !stream || input.request.path.starts_with("/api/__unum/") {
            return Ok(CapsuleBridgeOutput {
                output: self.capsule_http(app, id, input, Access::Browser).await?,
                stream: None,
            });
        }
        if input.request.path.starts_with("http://") || input.request.path.starts_with("https://") {
            let CapsuleHttpInput { revision, request } = input;
            ensure!(
                request.method == "GET" && request.body.is_none() && request.content_type.is_none(),
                "GET only"
            );
            self.check_internet(id, revision).await?;
            let origin = https::check_url(&request.path)?.origin().ascii_serialization();
            let policy = app.store.policy().await?;
            let access = super::access::effective(super::access::load(app, id).await?, &policy);
            ensure!(access.network.get(&origin).is_some_and(|v| v == "allow"), "network not permitted");
            let (response, body) = https::frontend_stream(&request.path, self.control.policy()).await?;
            self.check_internet(id, revision).await?;
            super::access::check_stamp(&self.db, id, access.revision).await?;
            ensure!(app.store.policy().await?.revision == policy.revision, Changed);
            let stream = if matches!(response.status, 204 | 205 | 304) {
                None
            } else {
                Some(
                    self.deliveries
                        .insert(app, session, id, revision, policy.revision, access.revision, body)
                        .await?,
                )
            };
            return Ok(CapsuleBridgeOutput { output: CapsuleHttpOutput { revision, response }, stream });
        }
        let (output, stream) = self.local_http(app, id, input, Access::Browser, Some(session)).await?;
        Ok(CapsuleBridgeOutput { output, stream })
    }
    async fn local_http(
        &self,
        app: &crate::UserScope,
        id: &str,
        input: CapsuleHttpInput,
        access: Access<'_>,
        session: Option<uuid::Uuid>,
    ) -> Result<(CapsuleHttpOutput, Option<uuid::Uuid>)> {
        let action = Action::Http(input.request);
        let (mut snapshot, req) = self.prepare_action(id, input.revision, action, access).await?;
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
            Ok(response) => response,
        };
        let mut stream = None;
        if let (Some(session), Some(body)) = (session, body) {
            ensure!(response.body.is_empty(), "duplicate response body");
            match self
                .deliveries
                .insert(
                    app,
                    session,
                    id,
                    snapshot.revision,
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
        match self.finish_http(id, snapshot, response).await {
            Ok(value) => Ok((value, stream)),
            Err(e) => {
                if let Some(key) = stream {
                    self.deliveries.discard(key);
                }
                Err(e)
            }
        }
    }
    async fn uncertain_response(&self, id: &str, snapshot: Snapshot) -> Result<CapsuleHttpOutput> {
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
    async fn fault_response(
        &self,
        id: &str,
        snapshot: Snapshot,
        fault: &unum_proto::runtime::RuntimeFault,
    ) -> Result<CapsuleHttpOutput> {
        let uncertain = snapshot.claimed;
        let revision = self.revalidate_view(id, &snapshot).await?;
        let error = if uncertain { "outcome_unknown" } else { fault.code.as_str() };
        let message =
            if uncertain { "The result of an external action is unknown." } else { fault.message() };
        let body = serde_json::json!({
            "ok": false, "error": error, "cause": fault.code, "message": message, "retryable": false
        })
        .to_string();
        Ok(CapsuleHttpOutput {
            revision,
            response: CapsuleResponse { status: 500, content_type: "application/json".into(), body },
        })
    }
    async fn finish_http(
        &self,
        id: &str,
        snapshot: Snapshot,
        response: CapsuleResponse,
    ) -> Result<CapsuleHttpOutput> {
        if !snapshot.read_only && !(200..300).contains(&response.status) {
            ensure!(!snapshot.claimed, Changed);
        }
        let revision = self.revalidate_view(id, &snapshot).await?;
        Ok(CapsuleHttpOutput { revision, response })
    }
    async fn prepare_action(
        &self,
        id: &str,
        revision: i64,
        action: Action,
        access: Access<'_>,
    ) -> Result<(Snapshot, Execution)> {
        let read_only = action.read_only();

        let row = sqlx::query(
            "SELECT code,files,revision,browser FROM capsule_projects WHERE owner_id=$1 AND id=$2 AND has_view=1",
        ).bind(self.db.owner.to_string())
        .bind(id)
        .fetch_optional(&self.db.pool)
        .await?
        .context("capsule not found")?;
        ensure!(revision == row.try_get::<i64, _>("revision")?, Changed);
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
        let snapshot = Snapshot {
            policy_revision: p.revision,
            access_revision: {
                let grants = super::access::load_db(&self.db, id).await?;
                ensure!(grants.source_revision == revision, Changed);
                grants.revision
            },

            revision,
            read_only,
            http_post: matches!(&action, Action::Http(r) if r.method == "POST"),
            claimed: false,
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
        let mut req = execution(row.try_get("code")?, files, action)?;
        if let Some(raw) = manifest {
            req.args["view_manifest"] = Value::String(raw);
        }
        Ok((snapshot, req))
    }

    async fn claim_external_write(&self, id: &str, s: &mut Snapshot) -> Result<()> {
        ensure!(!s.read_only, "write not permitted");
        self.revalidate_view(id, s).await?;
        s.claimed = true;
        Ok(())
    }

    async fn finish_capsule(&self, id: &str, snapshot: Snapshot, out: Output) -> Result<CapsuleView> {
        let html = checked_html(&out)?.to_owned();
        let revision = self.revalidate_view(id, &snapshot).await?;
        Ok(CapsuleView { revision, html })
    }
    async fn revalidate_view(&self, id: &str, snapshot: &Snapshot) -> Result<i64> {
        let p = self.db.policy().await?;
        ensure!(snapshot.policy_revision == p.revision && view_allowed(&p, id), Changed);
        super::access::check_stamp(&self.db, id, snapshot.access_revision).await?;
        Ok(snapshot.revision)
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
    async fn same_id_has_independent_history_and_reservations() -> Result<()> {
        let primary = resources().await?;
        let other = primary.test_user().await?;
        primary.put_capsule(source("demo"), false).await?;
        assert!(other.capsules().await?.is_empty());
        assert!(other.capsule_source("demo").await.is_err());
        assert!(other.capsule_history("demo").await.is_err());
        assert!(other.manage_capsule("demo", CapsuleManage::Delete { revision: 1 }, false).await.is_err());
        let mut second = source("demo");
        second.code = "// other".into();
        other.put_capsule(second, false).await?;
        for r in [&primary, &other] {
            let mut edit = r.capsule_source("demo").await?;
            edit.code = "// changed".into();
            r.put_capsule(edit, false).await?;
        }
        assert_eq!(primary.capsule_revision("demo", 1).await?.code, source("demo").code);
        assert_eq!(other.capsule_revision("demo", 1).await?.code, "// other");
        primary.manage_capsule("demo", CapsuleManage::Delete { revision: 2 }, false).await?;
        assert!(primary.put_capsule(source("demo"), false).await.is_err());
        assert_eq!(other.capsule_history("demo").await?.len(), 2);
        Ok(())
    }

    fn source(id: &str) -> CapsuleSource {
        CapsuleSource {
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

    fn submit() -> CapsuleInput {
        CapsuleInput { revision: 1, fields: BTreeMap::from([("action".into(), "increment".into())]) }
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
        let mut src = r.capsule_source("math").await?;
        src.files.insert("server.js".into(), "export default {}".into());
        let saved = r.put_capsule(src, false).await?;
        assert!(saved.has_view);
        assert_eq!(saved.tools, ["sum"]);
        assert_eq!(r.schedulable_capsules().await?, ["math"]);
        assert!(serde_json::to_value(&saved)?.get("agent_tools").is_none());
        assert!(r.capsule_info("math").await?.get("agent_tools").is_none());
        assert_eq!(r.capsule_specs().await?[0].function.name, "capsule__math__sum");
        assert_eq!(r.isolated_capsule_tools().await?, ["capsule__math__sum"]);
        assert_ne!(r.schedule_digest("math", Some("sum"), &json!({})).await?, digest);
        assert!(r.check_capsule_stamp("math", &original.stamp).await.is_err());
        assert!(
            r.manage("capsule_write", &json!({"capsule":"math","path":"op.js","content":"x"})).await.is_err()
        );
        assert!(r.remove_capsule("math").await.is_err());
        let revert = CapsuleManage::Restore { revision: saved.revision, source_revision: original.revision };
        let restored = r.manage_capsule("math", revert, false).await?.unwrap();
        assert!(!restored.has_view);
        assert!(r.capsules().await?[0].has_history);
        let change = serde_json::from_value(
            json!({"op":"metadata","title":"Math tools","description":"계산","icon":"code","color":"teal","revision":restored.revision}),
        )?;
        let card = r.manage_capsule("math", change, false).await?.unwrap();
        assert!(card.has_history && !card.has_view);
        assert_eq!(card.id, "math");
        assert_eq!(card.icon.as_deref(), Some("code"));
        let now = r.snapshot("math").await?;
        assert_eq!(now.files, original.files);
        assert_eq!(r.schedule_digest("math", Some("sum"), &json!({})).await?, digest);
        r.put_capsule(source("view"), false).await?;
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
        r.remove_capsule("demo").await?;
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
        let card = r.save_capsule_files(&args, false).await?;
        assert_eq!(card.description.unwrap().chars().count(), 120);
        for read in
            [json!({"id":"card"}), json!({"id":"card","list":true}), json!({"id":"card","path":"view.js"})]
        {
            assert_eq!(r.read_capsule_files(&read).await?["icon"], "wallet");
        }
        let renamed = r
            .manage_capsule("card", CapsuleManage::Rename { revision: 1, title: "New".into() }, false)
            .await?
            .unwrap();
        assert_eq!(renamed.color.as_deref(), Some("blue"));
        let edit = json!({"id":"card","revision":2,"icon":"","color":"orange","edits":[{"path":"view.js","oldText":"0","newText":"1"}]});
        let updated = r.save_capsule_files(&edit, false).await?;
        assert!(updated.icon.is_none());
        assert_eq!(updated.color.as_deref(), Some("orange"));
        assert_eq!(r.capsule_history("card").await?[1].icon.as_deref(), Some("wallet"));
        assert_eq!(r.capsule_revision("card", 2).await?.color.as_deref(), Some("blue"));
        let full = r.put_capsule(CapsuleSource { revision: 3, ..source("card") }, false).await?;
        assert_eq!(full.color.as_deref(), Some("orange"));
        for (revision, source_revision, icon) in [(4, 2, Some("wallet")), (5, 3, None)] {
            let restored = r
                .manage_capsule("card", CapsuleManage::Restore { revision, source_revision }, false)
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
        let export: CapsuleExport = serde_json::from_value(portable.clone())?;
        assert_eq!(json!(export), portable);
        let id = r.import_capsule(export, true).await?.id;
        let copy = r
            .manage_capsule(&id, CapsuleManage::Duplicate { revision: 1, title: None }, false)
            .await?
            .unwrap();
        assert_eq!(copy.icon.as_deref(), Some("coffee"));
        sqlx::query("UPDATE capsule_projects SET internet=1,personal_data=1 WHERE id=$1")
            .bind(&id)
            .execute(&r.db.pool)
            .await?;
        let change = json!({"op":"metadata","revision":1,"title":"Changed","description":"","icon":"star"});
        for (key, value) in [
            ("revision", json!(2)),
            ("icon", json!("bad")),
            ("color", json!("black")),
            ("description", json!("한".repeat(121))),
            ("description", json!("a\nb")),
        ] {
            let mut bad = change.clone();
            bad[key] = value;
            assert!(r.manage_capsule(&id, serde_json::from_value(bad)?, false).await.is_err());
        }
        let card = r.manage_capsule(&id, serde_json::from_value(change)?, false).await?.unwrap();
        assert!(card.browser && card.internet && !card.personal_data);
        assert_eq!(card.color.as_deref(), Some("violet"));
        assert!(json!(card).get("description").is_none());
        assert_eq!(r.capsule_browser(&id, 2).await?.js, "// a");
        assert_eq!(r.capsule_history(&id).await?.len(), 1);
        Ok(())
    }

    #[tokio::test]
    async fn management_guards_versions_and_permanently_retires_deleted_ids() -> Result<()> {
        let r = resources().await?;
        r.put_capsule(source("a"), false).await?;
        let (pending, _) = r.prepare_capsule("a", submit()).await?;
        let (write, _) = r.prepare_capsule("a", submit()).await?;
        r.finish_capsule("a", write, output()).await?;
        for change in [
            CapsuleManage::Rename { revision: 2, title: "stale".into() },
            CapsuleManage::Duplicate { revision: 2, title: None },
            CapsuleManage::Delete { revision: 2 },
        ] {
            assert!(r.manage_capsule("a", change, false).await.unwrap_err().is::<Changed>());
        }
        let rename = CapsuleManage::Rename { revision: 1, title: "new".into() };
        let renamed = r.manage_capsule("a", rename.clone(), false).await?.unwrap();
        assert_eq!((renamed.title.as_str(), renamed.revision), ("new", 2));
        assert!(r.manage_capsule("a", rename, false).await.is_err());
        let saved = r.put_capsule(r.capsule_source("a").await?, false).await?;
        assert_eq!(saved.revision, 3);
        r.set_capsule_permission(
            "a",
            CapsulePermission {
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
            .manage_capsule("a", CapsuleManage::Duplicate { revision: 4, title: Some("copy".into()) }, false)
            .await?
            .unwrap();
        assert_ne!(copy.id, "a");
        assert_eq!((copy.title.as_str(), copy.revision), ("copy", 1));
        assert!(copy.internet && !copy.personal_data && !copy.browser);
        assert_eq!(r.capsule_history(&copy.id).await?.len(), 1);
        assert_eq!(r.capsule_history("a").await?.len(), 2);
        assert!(r.manage_capsule("a", CapsuleManage::Delete { revision: 4 }, false).await?.is_none());
        assert!(r.capsule_source("a").await.is_err());
        assert!(r.capsule_history("a").await.is_err());
        assert!(r.capsule_revision("a", 2).await.is_err());
        assert!(r.put_capsule(source("a"), false).await.is_err());
        assert!(r.finish_capsule("a", pending, output()).await.is_err());
        assert_eq!(r.capsules().await?.len(), 1);
        Ok(())
    }

    #[tokio::test]
    async fn restore_rotates_source_only_and_drops_grants() -> Result<()> {
        let r = resources().await?;
        r.put_capsule(source("a"), false).await?;
        for revision in 1..=11 {
            let mut edit = r.capsule_source("a").await?;
            edit.code = format!("// edit {revision}");
            r.put_capsule(edit, false).await?;
        }
        let revisions = r.capsule_history("a").await?;
        assert_eq!(
            revisions.iter().map(|r| r.revision).collect::<Vec<_>>(),
            (3..=12).rev().collect::<Vec<_>>()
        );
        assert!(r.capsule_revision("a", 2).await.is_err());
        assert_eq!(r.capsule_revision("a", 3).await?.code, "// edit 2");
        r.set_capsule_permission(
            "a",
            CapsulePermission {
                revision: 12,
                internet: true,
                browser: Some(false),
                personal_data: true,
                refresh: None,
            },
            &Default::default(),
        )
        .await?;
        let restore = |revision, source_revision| CapsuleManage::Restore { revision, source_revision };
        assert!(r.manage_capsule("a", restore(12, 3), false).await.is_err());
        assert!(r.manage_capsule("a", restore(13, 2), false).await.is_err());
        let saved = r.manage_capsule("a", restore(13, 3), false).await?.unwrap();
        assert_eq!(saved.revision, 14);
        assert!(saved.internet && !saved.personal_data && !saved.browser);
        assert_eq!(r.capsule_source("a").await?.code, "// edit 2");
        assert_eq!(r.capsule_revision("a", 13).await?.code, "// edit 11");
        assert!(r.capsule_revision("a", 3).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn imports_are_strict_source_only_and_inert() -> Result<()> {
        let r = resources().await?;
        let export = json!({"format":"unum-capsule-v1","title":"demo","code":"throw Error()"});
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
            assert!(serde_json::from_value::<CapsuleExport>(bad).is_err(), "{field}");
        }
        let mut bad = export.clone();
        bad["format"] = json!("unum-capsule-v2");
        assert!(r.import_capsule(serde_json::from_value(bad)?, false).await.is_err());
        let bad_paths =
            json!({"format":"unum-capsule-v1","title":"demo","files":{"server.js":"x","../bad.js":"x"}});
        assert!(r.import_capsule(serde_json::from_value(bad_paths)?, false).await.is_err());
        assert!(r.capsules().await?.is_empty());
        let export: CapsuleExport = serde_json::from_value(export)?;
        let first = r.import_capsule(export.clone(), false).await?;
        let second = r.import_capsule(export, false).await?;
        assert_ne!(first.id, second.id);
        assert_eq!(r.capsule_source(&first.id).await?.code, "throw Error()");
        assert!(!first.browser && first.internet && !first.personal_data);
        assert!(
            serde_json::from_value::<CapsuleManage>(json!({"op":"delete","revision":1,"title":"unexpected"}))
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
        let req = execution(String::new(), files, Action::Form(Files::new()))?;
        assert!(req.capsule);
        assert_eq!(req.modules.len(), 2);
        assert!(!req.modules.contains_key("public/ui.js"));
        assert_eq!(req.args["assets"], json!({"/ui.js":"text"}));
        assert_eq!(req.args["http"]["method"], "GET");
        for path in ["https://invalid.example", "//host", "/a/../test", "/a#f", "/a%2Fb", "/a\nb"] {
            assert!(
                Action::Http(CapsuleRequest {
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
        let src = r.put_capsule(source("a"), false).await?;
        assert!(src.internet && !src.personal_data);
        let (old, req) = r.prepare_capsule("a", submit()).await?;
        assert!(req.args.get("names").is_none());
        let change = CapsulePermission {
            revision: 1,
            internet: true,
            browser: Some(false),
            personal_data: false,
            refresh: None,
        };
        let mut policy = crate::policy::Policy::default();
        policy.rules.insert("fetch".into(), crate::policy::Decision::Deny);
        r.set_capsule_permission("a", change, &policy).await?;
        assert!(r.finish_capsule("a", old, output()).await.is_err());
        let input = CapsuleInput { revision: 2, ..submit() };
        assert_eq!(
            r.prepare_capsule("a", input.clone()).await?.0.access_revision,
            r.prepare_capsule_with_policy("a", input, &policy).await?.0.access_revision
        );
        assert!(r.put_capsule(r.capsule_source("a").await?, false).await?.internet);
        assert!(r.capsules().await?[0].internet);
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
        r.put_capsule(src.clone(), false).await?;
        let chunk = r
            .read_capsule_files(&json!({"id":"a","revision":1,"path":"public/lib/a.js","offset":3,"limit":2}))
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
            assert!(r.save_capsule_files(&edit(changes), false).await.is_err());
        }
        let patch = edit(json!({"public/lib/a.js":null,"public/lib/b.js":"// b"}));
        assert_eq!(r.save_capsule_files(&patch, false).await?.revision, 2);
        assert!(r.save_capsule_files(&patch, false).await.unwrap_err().is::<Changed>());
        assert!(r.read_capsule_files(&json!({"id":"a","revision":1,"list":true})).await.is_err());
        let after = r.capsule_source("a").await?;
        assert_eq!(after.files["server.js"], src.files["server.js"]);
        assert!(!after.files.contains_key("public/lib/a.js"));
        assert_eq!(after.files["public/lib/b.js"], "// b");
        assert_eq!(r.capsule_revision("a", 1).await?.files, src.files);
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
        r.put_capsule(src.clone(), false).await?;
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
            assert!(r.save_capsule_files(&patch(bad), false).await.is_err());
            let original = r.capsule_source("shop").await?;
            assert_eq!(original.revision, 1);
            assert_eq!(original.files, src.files);
        }
        let mut good = patch(edit("새글", ""));
        good["edits"]
            .as_array_mut()
            .unwrap()
            .push(json!({"path":"server.js","oldText":"{}","newText":"{a:1}"}));
        let saved = r.save_capsule_files(&good, false).await?;
        assert_eq!(saved.title, src.title);
        assert_eq!(saved.revision, 2);
        assert!(r.save_capsule_files(&good, false).await.unwrap_err().is::<Changed>());
        let result = r.capsule_source("shop").await?;
        assert_eq!(result.files["public/a.css"], "aaa");
        assert_eq!(result.files["server.js"], "export default {a:1}");
        assert_eq!(r.capsule_revision("shop", 1).await?.files, src.files);
        Ok(())
    }

    #[tokio::test]
    async fn legacy_code_edit_keeps_source_format() -> Result<()> {
        let r = resources().await?;
        r.put_capsule(source("a"), false).await?;
        r.save_capsule_files(&json!({"id":"a","revision":1,"edits":[{"path":"view.js","oldText":"<p>0</p>","newText":"<p>1</p>"}]}),false).await?;
        let updated = r.capsule_source("a").await?;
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
        r.put_capsule(original.clone(), false).await?;
        r.put_capsule(CapsuleSource { revision: 1, ..source("a") }, false).await?;
        r.manage_capsule("a", CapsuleManage::Restore { revision: 2, source_revision: 1 }, false).await?;
        assert_eq!(r.capsule_source("a").await?.files, original.files);
        let (_, req) = r.prepare_capsule("a", CapsuleInput { revision: 3, ..submit() }).await?;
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
        assert!(r.put_capsule(src.clone(), false).await?.browser);
        assert_eq!(r.capsule_browser("site", 1).await?.js, "// v1");
        src.revision = 1;
        src.files.insert("public/app.js".into(), "// v2".into());
        assert!(r.put_capsule(src, true).await?.browser);
        assert!(r.capsule_browser("site", 1).await.is_err());
        assert_eq!(r.capsule_browser("site", 2).await?.js, "// v2");
        r.check_internet("site", 2).await?;
        let mut p = store.policy().await?;
        p.rules.insert("capsule:run".into(), Decision::Ask);
        let mut p = store.set_policy(p).await?;
        assert!(!r.capsules().await?[0].browser);
        assert!(r.capsule_browser("site", 2).await.is_err());
        assert!(r.check_internet("site", 2).await.is_err());
        let grant = CapsulePermission {
            revision: 2,
            browser: Some(true),
            internet: false,
            personal_data: false,
            refresh: None,
        };
        r.set_capsule_permission("site", grant, &p).await?;
        assert!(r.capsule_browser("site", 3).await.is_ok());
        r.check_internet("site", 3).await?;
        p.rules.insert("capsule:run:site".into(), Decision::Deny);
        let mut p = store.set_policy(p).await?;
        assert!(!r.capsules().await?[0].run_allowed);
        assert!(r.capsule_browser("site", 3).await.is_err());
        assert!(
            r.prepare_action(
                "site",
                3,
                Action::Http(CapsuleRequest {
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
        assert!(r.check_internet("site", 3).await.is_err());
        p.rules.insert("capsule:run:site".into(), Decision::Auto);
        let mut p = store.set_policy(p).await?;
        r.capsule_browser("site", 3).await?;
        r.check_internet("site", 3).await?;
        p.rules.insert("fetch".into(), Decision::Deny);
        store.set_policy(p).await?;
        r.capsule_browser("site", 3).await?;
        r.check_internet("site", 3).await?;
        Ok(())
    }

    #[tokio::test]
    async fn consent_attaches_to_reviewed_source_not_portable_json() -> Result<()> {
        let r = resources().await?;
        let export: CapsuleExport = serde_json::from_value(
            json!({"format":"unum-capsule-v1","title":"Example","files":{"server.js":"export default {}","public/app.html":"<p>hi</p>","public/app.js":"// a","public/app.css":""}}),
        )?;
        let store = crate::store::Store::new(r.db.clone());
        let mut policy = store.policy().await?;
        policy.rules.insert("capsule:run".into(), Decision::Ask);
        store.set_policy(policy).await?;
        let old = r.import_capsule(export.clone(), false).await?;
        assert!(!old.browser && r.capsule_browser(&old.id, 1).await.is_err());
        let fresh = r.import_capsule(export, true).await?;
        assert!(fresh.browser && fresh.internet && !fresh.personal_data);
        let copy = r
            .manage_capsule(&fresh.id, CapsuleManage::Duplicate { revision: 1, title: None }, true)
            .await?
            .unwrap();
        assert!(!copy.browser && !copy.personal_data);
        let mut edit = r.capsule_source(&fresh.id).await?;
        edit.files.insert("public/app.js".into(), "// b".into());
        let saved = r.put_capsule(edit, true).await?;
        assert!(r.capsule_browser(&fresh.id, 1).await.is_err());
        assert_eq!(r.capsule_browser(&fresh.id, saved.revision).await?.js, "// b");
        let saved = r.put_capsule(r.capsule_source(&fresh.id).await?, false).await?;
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
        let mut grant = CapsulePermission {
            revision: 1,
            internet: true,
            browser: Some(true),
            personal_data: false,
            refresh: None,
        };
        assert!(!r.put_capsule(src.clone(), false).await?.has_browser);
        assert!(r.set_capsule_permission("site", grant.clone(), &policy).await.is_err());
        src.files.insert("public/app.css".into(), String::new());
        src.revision = 1;
        let saved = r.put_capsule(src.clone(), false).await?;
        assert!(saved.has_browser && !saved.browser);
        assert!(r.capsule_browser("site", 2).await.is_err());
        assert!(r.set_capsule_permission("site", grant.clone(), &policy).await.unwrap_err().is::<Changed>());
        grant.revision = 2;
        grant.personal_data = true;
        r.set_capsule_permission("site", grant.clone(), &policy).await?;
        assert!(r.capsules().await?[0].browser && !r.capsules().await?[0].personal_data);
        assert!(r.capsule_browser("site", 2).await.unwrap_err().is::<Changed>());
        assert_eq!(r.capsule_browser("site", 3).await?.js, "// exact\n");
        let request = |method: &str, path: &str| {
            Action::Http(CapsuleRequest {
                method: method.into(),
                path: path.into(),
                body: None,
                content_type: None,
            })
        };
        let prepare = |action| r.prepare_action("site", 3, action, Access::Browser);
        for path in ["/", "/app.js", "/api/../app.js", "/api/%2e%2e/app.js", "//api/foo"] {
            assert!(prepare(request("GET", path)).await.is_err());
        }
        r.check_internet("site", 3).await?;
        let (read, req) = prepare(request("GET", "/api/info?q=test")).await?;
        assert!(read.read_only);
        assert!(req.args.get("names").is_none());
        let (write, _) = prepare(request("POST", "/api/info")).await?;
        let revoke = serde_json::from_value(json!({"revision":3,"internet":false,"browser":false}))?;
        r.set_capsule_permission("site", revoke, &policy).await?;
        for snapshot in [read, write] {
            assert!(r.revalidate_view("site", &snapshot).await.unwrap_err().is::<Changed>());
        }
        assert!(r.check_internet("site", 3).await.is_err());
        assert!(r.check_internet("site", 4).await.is_err());
        assert!(r.capsule_browser("site", 4).await.is_err());
        grant.revision = 4;
        r.set_capsule_permission("site", grant, &policy).await?;
        src.revision = 5;
        assert!(!r.put_capsule(src, false).await?.browser);
        assert!(!r.capsules().await?[0].browser);
        assert!(r.prepare_action("site", 6, request("GET", "/api/info"), Access::Browser).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn source_writes_require_exact_revision() -> Result<()> {
        let r = resources().await?;
        for id in ["", "../a", "a b", "é", &"x".repeat(65)] {
            assert!(r.put_capsule(source(id), false).await.is_err());
        }
        assert_eq!(r.put_capsule(source("a"), false).await?.revision, 1);
        assert!(r.put_capsule(source("a"), false).await.is_err());
        let mut edit = r.capsule_source("a").await?;
        edit.title = "Updated".into();
        assert_eq!(r.put_capsule(edit.clone(), false).await?.revision, 2);
        assert!(r.put_capsule(edit.clone(), false).await.is_err());
        edit.id = "other".into();
        assert!(r.put_capsule(edit, false).await.is_err());
        let list = r.capsules().await?;
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].title, "Updated");
        Ok(())
    }

    #[tokio::test]
    async fn parallel_posts_are_stateless_but_source_changes_invalidate_results() -> Result<()> {
        let r = resources().await?;
        r.put_capsule(source("a"), false).await?;
        r.put_capsule(source("b"), false).await?;
        let (first, req) = r.prepare_capsule("a", submit()).await?;
        assert!(
            !req.live && req.inputs.is_empty() && req.responses.is_empty() && req.tool_results.is_empty()
        );
        assert_eq!(req.modules["view.js"], source("a").code);
        let (race, _) = r.prepare_capsule("a", submit()).await?;
        let view = r.finish_capsule("a", first, output()).await?;
        assert_eq!(view.revision, 1);
        assert_eq!(r.finish_capsule("a", race, output()).await?.revision, 1);
        assert!(serde_json::to_value(req)?.get("storage").is_none());
        let (old, _) = r.prepare_capsule("a", submit()).await?;
        r.put_capsule(r.capsule_source("a").await?, false).await?;
        assert!(r.finish_capsule("a", old, output()).await.is_err());
        assert!(r.prepare_capsule("a", submit()).await.is_err());
        let (_, req) = r.prepare_capsule("a", CapsuleInput { revision: 2, ..submit() }).await?;
        assert!(serde_json::to_value(req)?.get("storage").is_none());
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
        r.put_capsule(src, false).await?;
        r.set_capsule_permission(
            "site",
            CapsulePermission {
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

    async fn browser_post(r: &Resources) -> Result<Snapshot> {
        let action = Action::Http(CapsuleRequest {
            method: "POST".into(),
            path: "/api/save".into(),
            body: None,
            content_type: None,
        });
        Ok(r.prepare_action("site", 2, action, Access::Browser).await?.0)
    }

    #[tokio::test]
    async fn stale_external_writes_are_blocked() -> Result<()> {
        let r = personal_site().await?;
        let mut stale = browser_post(&r).await?;
        r.put_capsule(r.capsule_source("site").await?, false).await?;
        assert!(r.claim_external_write("site", &mut stale).await.is_err());
        assert!(!stale.claimed);
        Ok(())
    }

    #[tokio::test]
    async fn preview_requests_are_independent_and_have_no_storage_bindings() -> Result<()> {
        let control = std::sync::Arc::new(crate::runtime::Control::default());
        let input = json!({"files":{"server.js":r#"export default {async fetch(req, env) {
 if (['DB','db','storage'].some(k=>k in env)) throw Error('unexpected binding');
 globalThis.count = (globalThis.count || 0) + 1;
 return Response.json(globalThis.count, {status:req.url.endsWith('/fail') ? 409 : 200});
        }}"#},"requests":[
            {"method":"POST","path":"/api/save"},
            {"method":"POST","path":"/api/fail"},
            {"method":"GET","path":"/api/read"}
        ]});
        let result = preview(&input, &control).await?;
        let responses = &result["responses"];
        assert_eq!(responses[0]["status"], 200);
        assert_eq!(responses[1]["status"], 409);
        assert!(responses.as_array().unwrap().iter().all(|r| r["body"] == "1"));
        Ok(())
    }

    #[test]
    fn database_declaration_blocks_execution() {
        let files = BTreeMap::from([
            ("capsule.json".into(), json!({"database":true,"tools":{}}).to_string()),
            ("server.js".into(), "export default {}".into()),
        ]);
        assert!(
            execution(String::new(), files, Action::Form(Files::new()))
                .unwrap_err()
                .to_string()
                .contains("stateless")
        );
    }
    #[tokio::test]
    async fn public_fault_does_not_publish_private_details_or_lose_a_claim() -> Result<()> {
        let r = personal_site().await?;
        let fault = unum_proto::runtime::RuntimeFault {
            code: "TOOL_CALL_LIMIT".into(),
            actual: Some(33),
            limit: Some(32),
            unit: Some("calls".into()),
        };
        for claimed in [false, true] {
            let mut state = browser_post(&r).await?;
            if claimed {
                r.claim_external_write("site", &mut state).await?;
            }
            let out = r.fault_response("site", state, &fault).await?;
            let body: Value = serde_json::from_str(&out.response.body)?;
            assert_eq!(body["error"], if claimed { "outcome_unknown" } else { "TOOL_CALL_LIMIT" });
            assert_eq!(body["retryable"], false);
            assert!(body.get("limit").is_none());
        }
        Ok(())
    }
    #[tokio::test]
    async fn uncertain_external_failure_is_not_a_normal_http_response() -> Result<()> {
        let r = personal_site().await?;
        let failure =
            || CapsuleResponse { status: 500, content_type: "text/plain".into(), body: String::new() };
        let mut post = browser_post(&r).await?;
        r.claim_external_write("site", &mut post).await?;
        assert!(r.finish_http("site", post, failure()).await.is_err());
        assert_eq!(r.finish_http("site", browser_post(&r).await?, failure()).await?.response.status, 500);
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
        r.put_capsule(src, false).await?;
        let request =
            CapsuleRequest { method: "GET".into(), path: "/api/info".into(), body: None, content_type: None };
        let input = || CapsuleHttpInput { revision: 1, request: request.clone() };
        let mut access = super::super::access::load(&test.app, "many").await?;
        assert_eq!(access.tools["notes_search"], "inherit");
        assert_eq!(
            r.capsule_http(&test.app, "many", input(), Access::Owner(&test.app.store.policy().await?))
                .await?
                .response
                .body,
            "5"
        );
        access.tools.insert("notes_search".into(), "deny".into());
        let mut access = super::super::access::save(&test.app, "many", access).await?;
        assert!(
            r.capsule_http(&test.app, "many", input(), Access::Owner(&test.app.store.policy().await?))
                .await
                .is_err()
        );
        access.tools.insert("notes_search".into(), "allow".into());
        super::super::access::save(&test.app, "many", access).await?;
        let policy = test.app.store.policy().await?;
        assert_eq!(
            r.capsule_http(&test.app, "many", input(), Access::Owner(&policy)).await?.response.body,
            "5"
        );
        let (mut snapshot, _) =
            r.prepare_action("many", 1, Action::Http(request), Access::Owner(&policy)).await?;
        grants::assert_shared_limits(&test.app, "many", &mut snapshot).await;
        Ok(())
    }

    #[tokio::test]
    async fn reads_and_failed_actions_never_write() -> Result<()> {
        let r = resources().await?;
        r.put_capsule(source("a"), false).await?;
        let read = CapsuleInput { revision: 1, fields: BTreeMap::new() };
        let (snapshot, _) = r.prepare_capsule("a", read.clone()).await?;
        assert_eq!(r.finish_capsule("a", snapshot, output()).await?.revision, 1);
        let mut big = submit();
        big.fields.insert("text".into(), "x".repeat(65537));
        assert!(r.prepare_capsule("a", big).await.is_err());
        for bad in [
            Output { error: Some("failed".into()), ..output() },
            Output { result: Value::Null, ..output() },
            Output { result: json!("x".repeat(MAX_HTML + 1)), ..output() },
        ] {
            let (snapshot, _) = r.prepare_capsule("a", submit()).await?;
            assert!(r.finish_capsule("a", snapshot, bad).await.is_err());
        }
        let (snapshot, req) = r.prepare_capsule("a", read).await?;
        assert!(serde_json::to_value(req)?.get("storage").is_none());
        assert_eq!(r.finish_capsule("a", snapshot, output()).await?.revision, 1);
        Ok(())
    }
}
