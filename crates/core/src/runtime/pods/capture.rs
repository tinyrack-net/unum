//! Approved development renders never call the installed Pod's execution path.
use super::*;
use crate::agent::{CodeHost, Turn};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde_json::json;
use std::sync::Arc;
use tokio::sync::{Mutex, Semaphore};

static SLOTS: Semaphore = Semaphore::const_new(2);

#[derive(Default, Clone)]
struct Sandbox {
    storage: BTreeMap<String, Value>,
    image: String,
    calls: Vec<Value>,
}
impl Sandbox {
    async fn request(&mut self, files: &Files, request: PodRequest) -> Result<PodResponse> {
        let write = request.method == "POST";
        let run = execution(
            String::new(),
            files.clone(),
            Action::Http(request),
            self.storage.clone(),
            self.image.clone(),
        )?;
        let out = execute(run).await?;
        let response = checked_response(&out)?;
        if !write {
            ensure!(out.pod_db.is_none() && out.storage == self.storage, "GET is read-only");
        } else if (200..300).contains(&response.status) {
            ensure!(serde_json::to_vec(&out.storage)?.len() <= MAX_STORAGE, "Capsule storage too large");
            self.storage = out.storage;
            if let Some(db) = out.pod_db {
                self.image = db;
            }
        }
        Ok(response)
    }
    async fn respond(&mut self, files: &Files, packet: String) -> Result<String> {
        let (_, method, path, body, content_type): (u64, String, String, Option<String>, Option<String>) =
            serde_json::from_str(&packet)?;
        ensure!(path.starts_with("/api/"), "local API only");
        let mut trace = json!({"method":method,"path":path.split('?').next().unwrap_or("").chars().take(160).collect::<String>()});
        let response = match self.request(files, PodRequest { method, path, body, content_type }).await {
            Ok(r) => r,
            Err(e) => {
                trace["error"] = json!(e.to_string().chars().take(300).collect::<String>());
                PodResponse { status: 500, content_type: "text/plain".into(), body: "Preview failed".into() }
            }
        };
        trace["status"] = json!(response.status);
        self.calls.push(trace);
        Ok(json!([response.status, response.content_type, response.body]).to_string())
    }
}

pub(in crate::runtime) async fn check(turn: &Turn<'_>, args: &Value) -> Result<()> {
    for name in ["capsule_capture", "browser_screenshot", "capsule_preview"] {
        super::super::allowed(turn, name).await?;
    }
    if let Some(actions) = args["actions"].as_array() {
        let policy = turn.store.policy().await?;
        for action in actions {
            let name = if action.get("fill").is_some() {
                "browser_type"
            } else if action.get("expectText").is_some() {
                "browser_snapshot"
            } else {
                "browser_click"
            };
            ensure!(
                crate::policy::decide(&policy, name, None, false, false, &Value::Null)
                    != crate::policy::Decision::Deny,
                "policy denies {name}"
            );
        }
    }
    if let Some(id) = args["id"].as_str() {
        super::super::allowed(turn, "capsule_read").await?;
        let rev: i64 = sqlx::query_scalar("SELECT revision FROM capsule_projects WHERE id=$1")
            .bind(id)
            .fetch_one(&turn.store.db.pool)
            .await?;
        ensure!(Some(rev) == args["revision"].as_i64(), Changed);
    }
    Ok(())
}

pub(in crate::runtime) async fn run(host: &mut CodeHost<'_>, turn: &Turn<'_>, args: &Value) -> Result<Value> {
    let _slot = SLOTS.try_acquire().context("Capsule capture busy")?;
    let service = turn.browsers.capture_service()?;
    check(turn, args).await?;
    let mut files: Files = if let Some(id) = args["id"].as_str() {
        let source = turn.runtime.pod_source(id).await?;
        ensure!(Some(source.revision) == args["revision"].as_i64(), Changed);
        ensure!(!source.files.is_empty(), "capture requires a browser capsule");
        source.files
    } else {
        serde_json::from_value(args["files"].clone())?
    };
    if let Some(delta) = args.get("changes") {
        apply_changes(&mut files, delta)?;
    }
    if let Some(edits) = args.get("edits") {
        ensure!(args.get("changes").is_none(), "choose changes or edits");
        apply_edits(&mut files, edits)?;
    }
    validate_source("", &files)?;
    let mut bundle = json!(browser_bundle(files.clone(), 0, 0)?);
    bundle["internet"] = json!(false);
    if let Some(actions) = args.get("actions") {
        bundle["actions"] = actions.clone();
    }
    let files = Arc::new(files);
    let mut seed = Sandbox::default();
    if let Some(requests) = args.get("requests") {
        let requests: Vec<PodRequest> = serde_json::from_value(requests.clone())?;
        ensure!(requests.len() <= 6, "too many seed requests");
        for (i, request) in requests.into_iter().enumerate() {
            let r = seed.request(&files, request).await.with_context(|| format!("seed {} failed", i + 1))?;
            ensure!((200..300).contains(&r.status), "seed {} returned {}", i + 1, r.status);
        }
    }
    let views = args.get("viewports").cloned().unwrap_or_else(|| json!(["mobile"]));
    let dark = args["theme"] == "dark";
    let mut diagnostics = vec![];
    let mut shots = vec![];
    for view in views.as_array().context("viewports required")? {
        let name = view.as_str().context("invalid viewport")?;
        let (w, h) = match name {
            "mobile" => (390, 844),
            "tablet" => (768, 1024),
            "desktop" => (1440, 900),
            _ => bail!("unknown viewport"),
        };
        check(turn, args).await?;
        let state = Arc::new(Mutex::new(seed.clone()));
        let backend = state.clone();
        let sources = files.clone();
        let (jpeg, mut info) = service
            .pod_capture(bundle.clone(), w, h, dark, move |packet| {
                let backend = backend.clone();
                let sources = sources.clone();
                async move { backend.lock().await.respond(&sources, packet).await }
            })
            .await?;
        info["viewport"] = view.clone();
        info["api"] = json!(state.lock().await.calls);
        diagnostics.push(info);
        shots.push((format!("capsule-{name}.jpg"), STANDARD.decode(jpeg)?));
    }
    check(turn, args).await?;
    let mut attachments = vec![];
    for (name, bytes) in shots {
        attachments.push(turn.server.attachments.stage(&name, bytes).await?);
    }
    turn.conv.show_attachments(&attachments).await?;
    for file in attachments {
        host.capture_images.push(crate::llm::ImagePart {
            attachment: file.id,
            mime: file.mime,
            width: file.metadata.width.context("invalid capture")?,
            height: file.metadata.height.context("invalid capture")?,
            data: None,
        });
    }
    Ok(json!({"offline":true,"untrusted_diagnostics":diagnostics}))
}
