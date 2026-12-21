//! A pod receives only its own snapshot. HTML is untrusted data for the client's
//! native renderer or isolated browser, never a document on the Unum origin.
use super::{Resources, Worker};
use anyhow::{Context, Result, bail, ensure};
use serde_json::Value;
use sqlx::Row;
use std::collections::BTreeMap;
use unum_proto::{
    pods::{
        PodBrowser, PodHttpInput, PodHttpOutput, PodInput, PodPermission, PodRequest, PodResponse, PodSource,
        PodSummary, PodView,
    },
    runtime::{Execution, Output, WorkerMessage},
};

#[derive(Debug)]
pub(crate) struct Changed;
impl std::fmt::Display for Changed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("pod changed; reload")
    }
}
impl std::error::Error for Changed {}

const MAX_STORAGE: usize = 256 * 1024;
const MAX_HTML: usize = 128 * 1024;

fn check_id(id: &str) -> Result<()> {
    ensure!(
        !id.is_empty()
            && id.len() <= 64
            && id.as_bytes()[0].is_ascii_alphanumeric()
            && id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_')),
        "invalid pod id"
    );
    Ok(())
}

// Only this fixed bootstrap runs in the worker's lexical scope. The supplied
// module has no access to bootstrap locals (including files, fetch and tools).
const BOOTSTRAP: &str = r#"
const kv = (args.http ? args.http.method === "POST" : Object.keys(args.fields).length > 0) ? storage : {
    get: storage.get,
    set() { throw Error('Pod storage is read-only on initial render'); }
};
const DB = {prepare(sql) {
    function statement(params) {
        async function execute() {
            const raw = podSql(sql, JSON.stringify(params));
            if (!raw) throw Error('Pod SQL failed');
            return JSON.parse(raw);
        }
        return { bind: (...values) => statement(values), all: execute, run: execute,
            async first() { return (await execute()).results[0] ?? null; } };
    }
    return statement([]);
}};
"#;
const LEGACY: &str = r#"
const render = (await import('./pod.js')).default;
if (typeof render !== 'function') throw Error('Expected a default render function');
const html = await render(args.fields, {DB, storage: kv, capsuleNames: args.names});
if (typeof html !== "string") throw Error("Pod must return an HTML string");
return html;
"#;

struct Snapshot {
    revision: i64,
    generation: i64,
    read_only: bool,
    storage: BTreeMap<String, Value>,
}

fn can_list(policy: &crate::policy::Policy) -> bool {
    crate::policy::decide(policy, "capsule_list", None, false, false, &Value::Null)
        == crate::policy::Decision::Auto
}

fn validate_fields(fields: &BTreeMap<String, String>) -> Result<()> {
    ensure!(
        fields.len() <= 64
            && fields.iter().all(|(k, v)| !k.is_empty()
                && k.len() <= 128
                && !k.chars().any(char::is_control)
                && v.len() <= 16 * 1024)
            && serde_json::to_vec(&fields)?.len() <= 64 * 1024,
        "invalid or oversized pod fields"
    );
    Ok(())
}
fn checked_html(out: &Output) -> Result<&str> {
    if let Some(error) = &out.error {
        bail!("pod failed: {error}")
    }
    let Value::String(html) = &out.result else { bail!("pod must return an HTML string") };
    ensure!(
        html.len() <= MAX_HTML && html.matches('<').count() <= 1024 && !html.contains('\0'),
        "invalid or oversized pod HTML"
    );
    Ok(html)
}
type Files = BTreeMap<String, String>;

fn validate_source(code: &str, files: &Files) -> Result<()> {
    ensure!(code.is_empty() != files.is_empty(), "expected code or files");
    if files.is_empty() {
        ensure!(
            code.len() <= 128 * 1024 && !code.trim().is_empty() && !code.contains('\0'),
            "invalid pod code"
        );
        return Ok(());
    }
    ensure!(
        files.get("server.js").is_some_and(|s| !s.trim().is_empty())
            && files.len() <= 64
            && serde_json::to_vec(files)?.len() <= 256 * 1024,
        "expected server.js, up to 64 files and 256 KiB"
    );
    for (path, text) in files {
        ensure!(
            path.len() <= 200
                && path.split('/').all(|s| !s.is_empty()
                    && !s.starts_with('.')
                    && s.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-.".contains(&b))),
            "invalid pod path"
        );
        ensure!(text.len() <= 128 * 1024 && !text.contains('\0'), "invalid file");
        ensure!(
            path.ends_with(".js")
                || (path.starts_with("public/")
                    && [".html", ".txt", ".css", ".json"].iter().any(|ext| path.ends_with(ext))),
            "unsupported file type"
        );
    }
    Ok(())
}

fn browser_files(files: &Files) -> Option<(&str, &str, &str)> {
    Some((files.get("public/app.html")?, files.get("public/app.js")?, files.get("public/app.css")?))
}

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
                "POST" =>
                    r.body.as_ref().is_none_or(|body| body.len() <= 65536)
                        && matches!(r.content_type.as_deref(), None | Some("application/json" | "text/plain")),
                _ => false,
            },
            "invalid pod request"
        );
        Ok(())
    }
}
fn execution(
    code: String,
    files: Files,
    action: Action,
    names: Option<Vec<String>>,
    storage: BTreeMap<String, Value>,
    image: String,
) -> Result<Execution> {
    validate_source(&code, &files)?;
    action.validate()?;
    let form = matches!(action, Action::Form(_));
    let mut req = Execution {
        pod_db: Some(image),
        live: false,
        code: BOOTSTRAP.to_owned(),
        modules: Default::default(),
        args: serde_json::json!({"names":names}),
        storage,
        inputs: Default::default(),
        responses: Default::default(),
        tool_results: Default::default(),
        tests: String::new(),
    };
    if files.is_empty() {
        let Action::Form(fields) = action else { bail!("HTTP requests require server.js") };
        req.modules.insert("pod.js".into(), code);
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
            } else {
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
        bail!("pod failed: {error}")
    }
    let response: PodResponse = serde_json::from_value(out.result.clone())?;
    ensure!(
        (200..=599).contains(&response.status)
            && response.body.len() <= MAX_HTML
            && response.content_type.len() <= 128
            && !response.content_type.chars().any(char::is_control),
        "invalid response"
    );
    Ok(response)
}
async fn execute(req: Execution) -> Result<Output> {
    let WorkerMessage::Done(out) = Worker::start(req).await?.next().await? else {
        bail!("pod host calls are forbidden")
    };
    Ok(*out)
}

// Tests use no Resources, pod id, persisted data, policy grants or live host callbacks.
pub(super) async fn preview(args: &Value) -> Result<Value> {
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
    let mut image = String::new();
    let mut storage = BTreeMap::new();
    let mut views = Vec::new();
    let mut total = 0;
    for action in actions {
        let read_only = action.read_only();
        let result =
            execute(execution(code.into(), files.clone(), action, None, storage.clone(), image.clone())?)
                .await?;
        let (value, success) = if http {
            let response = checked_response(&result)?;
            let success = (200..300).contains(&response.status);
            (serde_json::to_value(response)?, success)
        } else {
            (Value::String(checked_html(&result)?.to_owned()), true)
        };
        total += serde_json::to_vec(&value)?.len();
        ensure!(total <= MAX_HTML, "preview too large");
        views.push(value);
        if read_only {
            ensure!(result.pod_db.is_none() && result.storage == storage, "GET is read-only");
        } else if success {
            storage = result.storage;
            ensure!(serde_json::to_vec(&storage)?.len() <= MAX_STORAGE, "pod storage too large");
            if let Some(next) = result.pod_db {
                image = next;
            }
        }
    }
    Ok(serde_json::json!({(if http {"responses"}else{"views"}):views}))
}
impl Resources {
    pub(crate) async fn pods(&self) -> Result<Vec<PodSummary>> {
        sqlx::query("SELECT id,title,revision,capsule_names,browser,files FROM pods ORDER BY title,id")
            .fetch_all(&self.db.pool)
            .await?
            .into_iter()
            .map(|row| {
                let files = serde_json::from_str(row.try_get("files")?)?;
                Ok(PodSummary {
                    browser: row.try_get::<i64, _>("browser")? == 1,
                    has_browser: browser_files(&files).is_some(),
                    capsule_names: row.try_get::<i64, _>("capsule_names")? == 1,
                    id: row.try_get("id")?,
                    title: row.try_get("title")?,
                    revision: row.try_get("revision")?,
                })
            })
            .collect()
    }

    pub(crate) async fn pod_source(&self, id: &str) -> Result<PodSource> {
        check_id(id)?;
        let row = sqlx::query("SELECT title,revision,code,files FROM pods WHERE id=$1")
            .bind(id)
            .fetch_optional(&self.db.pool)
            .await?
            .context("pod not found")?;
        Ok(PodSource {
            id: id.to_owned(),
            title: row.try_get("title")?,
            revision: row.try_get("revision")?,
            code: row.try_get("code")?,
            files: serde_json::from_str(row.try_get("files")?)?,
        })
    }

    pub(crate) async fn put_pod(&self, source: PodSource) -> Result<PodSummary> {
        let PodSource { id, title, code, files, revision } = source;
        check_id(&id)?;
        ensure!(
            !title.trim().is_empty() && title.chars().count() <= 100 && !title.chars().any(char::is_control),
            "invalid pod title"
        );
        validate_source(&code, &files)?;
        let has_browser = browser_files(&files).is_some();
        let files = serde_json::to_string(&files)?;
        ensure!((0..i64::MAX).contains(&revision), "invalid pod revision");
        let query = if revision == 0 {
            sqlx::query(
                "INSERT INTO pods(id,title,code,files) VALUES($1,$2,$3,$4) ON CONFLICT(id) DO NOTHING",
            )
            .bind(&id)
            .bind(&title)
            .bind(code)
            .bind(files)
        } else {
            sqlx::query("UPDATE pods SET title=$1,code=$2,files=$3,capsule_names=0,browser=0,revision=revision+1 WHERE id=$4 AND revision=$5")
                .bind(&title)
                .bind(code)
                .bind(files)
                .bind(&id)
                .bind(revision)
        };
        ensure!(query.execute(&self.db.pool).await?.rows_affected() == 1, "pod revision conflict");
        Ok(PodSummary {
            id,
            title,
            capsule_names: false,
            browser: false,
            has_browser,
            revision: revision + 1,
        })
    }

    // A permission change invalidates outstanding views, approvals and source edits.
    pub(crate) async fn set_pod_permission(
        &self,
        id: &str,
        change: PodPermission,
        policy: &crate::policy::Policy,
    ) -> Result<()> {
        check_id(id)?;
        if change.browser {
            ensure!(!change.capsule_names, "incompatible pod grants");
            let source = self.pod_source(id).await?;
            ensure!(source.revision == change.revision, Changed);
            ensure!(browser_files(&source.files).is_some(), "missing browser files");
        }
        ensure!(!change.capsule_names || can_list(policy), "capsule_list is not auto-approved");
        let result = sqlx::query(
            "UPDATE pods SET capsule_names=$1,browser=$2,revision=revision+1 WHERE id=$3 AND revision=$4",
        )
        .bind(i64::from(change.capsule_names))
        .bind(i64::from(change.browser))
        .bind(id)
        .bind(change.revision)
        .execute(&self.db.pool)
        .await?;
        ensure!(result.rows_affected() == 1, Changed);
        Ok(())
    }

    pub(crate) async fn pod_browser(&self, id: &str, revision: i64) -> Result<PodBrowser> {
        check_id(id)?;
        // Read consent, versions and exact assets together, without executing server.js.
        let row = sqlx::query("SELECT revision,generation,browser,capsule_names,files FROM pods WHERE id=$1")
            .bind(id)
            .fetch_one(&self.db.pool)
            .await?;
        ensure!(row.try_get::<i64, _>("revision")? == revision, Changed);
        ensure!(
            row.try_get::<i64, _>("browser")? == 1 && row.try_get::<i64, _>("capsule_names")? == 0,
            "browser not permitted"
        );
        let files = serde_json::from_str(row.try_get("files")?)?;
        let (html, js, css) = browser_files(&files).context("missing browser files")?;
        Ok(PodBrowser {
            revision,
            generation: row.try_get("generation")?,
            html: html.into(),
            js: js.into(),
            css: css.into(),
        })
    }

    pub(crate) async fn run_pod(
        &self,
        id: &str,
        input: PodInput,
        policy: &crate::policy::Policy,
    ) -> Result<PodView> {
        let (snapshot, req) = self.prepare_pod_with_policy(id, input, policy).await?;
        let out = execute(req).await?;
        self.finish_pod(id, snapshot, out).await
    }

    #[cfg(test)]
    async fn prepare_pod(&self, id: &str, input: PodInput) -> Result<(Snapshot, Execution)> {
        self.prepare_pod_with_policy(id, input, &Default::default()).await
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
    pub(crate) async fn pod_http(
        &self,
        id: &str,
        input: PodHttpInput,
        access: Access<'_>,
    ) -> Result<PodHttpOutput> {
        check_id(id)?;
        let (mut snapshot, req) = self
            .prepare_action(id, input.revision, input.generation, Action::Http(input.request), access)
            .await?;
        let mut out = execute(req).await?;
        let response = checked_response(&out)?;
        if !snapshot.read_only && !(200..300).contains(&response.status) {
            // Discard failed writes, but still check both versions before returning.
            out.storage = snapshot.storage.clone();
            out.pod_db = None;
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
        ensure!(read_only || generation.is_some(), "pod generation required");
        // A single statement snapshots both versions. Don't hold a connection
        // while the disposable child runs.
        let row = sqlx::query(
            "SELECT code,files,revision,generation,storage,capsule_names,browser,db_image FROM pods WHERE id=$1",
        )
        .bind(id)
        .fetch_optional(&self.db.pool)
        .await?
        .context("pod not found")?;
        let current: i64 = row.try_get("generation")?;
        ensure!(
            revision == row.try_get::<i64, _>("revision")? && generation.is_none_or(|g| g == current),
            Changed
        );
        let snapshot = Snapshot {
            revision,
            generation: current,
            read_only,
            storage: serde_json::from_str(row.try_get("storage")?)?,
        };
        let files = serde_json::from_str(row.try_get("files")?)?;
        let capsules = row.try_get::<i64, _>("capsule_names")?;
        let names = match access {
            Access::Browser => {
                ensure!(
                    row.try_get::<i64, _>("browser")? == 1
                        && capsules == 0
                        && browser_files(&files).is_some(),
                    "browser not permitted"
                );
                // Action::validate additionally rejects traversal and nonlocal paths.
                ensure!(
                    matches!(&action, Action::Http(r) if r.path.starts_with("/api/")),
                    "expected API path"
                );
                None
            }
            Access::Owner(policy) if capsules == 1 && can_list(policy) => Some(self.capsule_names().await?),
            Access::Owner(_) => None,
        };
        let req = execution(
            row.try_get("code")?,
            files,
            action,
            names,
            snapshot.storage.clone(),
            row.try_get("db_image")?,
        )?;
        Ok((snapshot, req))
    }

    async fn finish_pod(&self, id: &str, snapshot: Snapshot, out: Output) -> Result<PodView> {
        let html = checked_html(&out)?.to_owned();
        let (revision, generation) = self.commit_pod(id, snapshot, out).await?;
        Ok(PodView { revision, generation, html })
    }
    async fn commit_pod(&self, id: &str, snapshot: Snapshot, out: Output) -> Result<(i64, i64)> {
        let Snapshot { revision, mut generation, read_only, storage } = snapshot;
        if read_only {
            let current: i64 =
                sqlx::query_scalar("SELECT COUNT(*) FROM pods WHERE id=$1 AND revision=$2 AND generation=$3")
                    .bind(id)
                    .bind(revision)
                    .bind(generation)
                    .fetch_one(&self.db.pool)
                    .await?;
            ensure!(current == 1, Changed);
            // Even mutating an object returned by get() must not persist.
            ensure!(out.pod_db.is_none() && out.storage == storage, "pod initial render is read-only");
        } else {
            ensure!(out.pod_db.as_ref().is_none_or(|d| d.len() <= 349528), "oversized DB image");
            let data = serde_json::to_string(&out.storage)?;
            ensure!(data.len() <= MAX_STORAGE, "pod storage too large");
            // Consume each submitted generation once, even on a no-op action.
            let next = generation.checked_add(1).context("pod generation overflow")?;
            let updated = sqlx::query(
                "UPDATE pods SET storage=$1,generation=$2,db_image=COALESCE($3,db_image) WHERE id=$4 AND revision=$5 AND generation=$6",
            )
            .bind(data)
            .bind(next)
            .bind(out.pod_db)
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
    use std::sync::Arc;

    async fn resources() -> Result<Resources> {
        Ok(Resources {
            db: crate::db::Db::connect("sqlite::memory:").await?,
            store: Arc::new(object_store::memory::InMemory::new()),
        })
    }

    fn source(id: &str) -> PodSource {
        PodSource {
            id: id.into(),
            files: Default::default(),
            title: "Counter".into(),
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
            pod_db: None,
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
        let req = execution(
            String::new(),
            files,
            Action::Form(Files::new()),
            None,
            Default::default(),
            String::new(),
        )?;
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
    async fn grants_are_owner_only_and_scoped_to_one_revision() -> Result<()> {
        let r = resources().await?;
        let src = r.put_pod(source("a")).await?;
        assert!(!src.capsule_names);
        let (old, req) = r.prepare_pod("a", submit(0)).await?;
        assert!(req.args["names"].is_null());
        let change = PodPermission { revision: 1, capsule_names: true, browser: false };
        let mut policy = crate::policy::Policy::default();
        policy.rules.insert("capsule_list".into(), crate::policy::Decision::Deny);
        assert!(r.set_pod_permission("a", change.clone(), &policy).await.is_err());
        r.set_pod_permission("a", change, &Default::default()).await?;
        assert!(r.finish_pod("a", old, output()).await.is_err());
        let (_, req) = r.prepare_pod("a", PodInput { revision: 2, ..submit(0) }).await?;
        assert_eq!(req.args["names"], json!([]));
        assert!(!r.put_pod(r.pod_source("a").await?).await?.capsule_names);
        assert!(!r.pods().await?[0].capsule_names);
        Ok(())
    }

    #[tokio::test]
    async fn browser_grants_require_all_assets_and_invalidate_in_flight_requests() -> Result<()> {
        let r = resources().await?;
        let policy = Default::default();
        let mut src = source("site");
        src.code.clear();
        src.files = Files::from([
            ("server.js".into(), "export default {}".into()),
            ("public/app.html".into(), "<p>test</p>".into()),
            ("public/app.js".into(), "// exact\n".into()),
        ]);
        let mut grant = PodPermission { revision: 1, capsule_names: false, browser: true };
        assert!(!r.put_pod(src.clone()).await?.has_browser);
        assert!(r.set_pod_permission("site", grant.clone(), &policy).await.is_err());
        src.files.insert("public/app.css".into(), String::new());
        src.revision = 1;
        let saved = r.put_pod(src.clone()).await?;
        assert!(saved.has_browser && !saved.browser);
        assert!(r.pod_browser("site", 2).await.is_err());
        assert!(r.set_pod_permission("site", grant.clone(), &policy).await.unwrap_err().is::<Changed>());
        grant.revision = 2;
        let both = PodPermission { capsule_names: true, ..grant.clone() };
        assert!(r.set_pod_permission("site", both, &policy).await.is_err());
        r.set_pod_permission("site", grant.clone(), &policy).await?;
        assert!(r.pods().await?[0].browser);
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
        let (read, req) = prepare(request("GET", "/api/info?q=test")).await?;
        assert!(req.args["names"].is_null());
        let (write, _) = prepare(request("POST", "/api/info")).await?;
        let revoke = serde_json::from_value(json!({"revision":3,"capsule_names":false}))?;
        r.set_pod_permission("site", revoke, &policy).await?;
        for snapshot in [read, write] {
            assert!(r.commit_pod("site", snapshot, output()).await.unwrap_err().is::<Changed>());
        }
        assert!(r.pod_browser("site", 4).await.is_err());
        grant.revision = 4;
        r.set_pod_permission("site", grant, &policy).await?;
        src.revision = 5;
        assert!(!r.put_pod(src).await?.browser);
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
            assert!(r.put_pod(source(id)).await.is_err());
        }
        assert_eq!(r.put_pod(source("a")).await?.revision, 1);
        assert!(r.put_pod(source("a")).await.is_err());
        let mut edit = r.pod_source("a").await?;
        edit.title = "Updated".into();
        assert_eq!(r.put_pod(edit.clone()).await?.revision, 2);
        assert!(r.put_pod(edit.clone()).await.is_err());
        edit.id = "other".into();
        assert!(r.put_pod(edit).await.is_err());
        let list = r.pods().await?;
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].title, "Updated");
        Ok(())
    }

    #[tokio::test]
    async fn storage_is_private_and_both_versions_guard_commit() -> Result<()> {
        let r = resources().await?;
        r.put_pod(source("a")).await?;
        r.put_pod(source("b")).await?;
        let (first, req) = r.prepare_pod("a", submit(0)).await?;
        assert!(
            !req.live && req.inputs.is_empty() && req.responses.is_empty() && req.tool_results.is_empty()
        );
        assert_eq!(req.modules["pod.js"], source("a").code);
        let (race, _) = r.prepare_pod("a", submit(0)).await?;
        let view = r.finish_pod("a", first, output()).await?;
        assert_eq!(view.generation, 1);
        assert!(r.finish_pod("a", race, output()).await.is_err());
        assert!(r.prepare_pod("a", submit(0)).await.is_err());
        assert!(r.prepare_pod("b", submit(0)).await?.1.storage.is_empty());
        let (old, _) = r.prepare_pod("a", submit(1)).await?;
        r.put_pod(r.pod_source("a").await?).await?;
        assert!(r.finish_pod("a", old, output()).await.is_err());
        assert!(r.prepare_pod("a", submit(1)).await.is_err());
        let (_, req) = r.prepare_pod("a", PodInput { revision: 2, ..submit(1) }).await?;
        assert_eq!(req.storage["count"], 1);
        Ok(())
    }

    #[tokio::test]
    async fn reads_and_failed_actions_never_write() -> Result<()> {
        let r = resources().await?;
        r.put_pod(source("a")).await?;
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
