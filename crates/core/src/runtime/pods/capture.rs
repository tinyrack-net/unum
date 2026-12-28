//! Approved development renders never call the installed Pod's execution path.
use super::*;
use crate::agent::{CaptureRenderer, CodeHost, Turn};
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
        let (seq, method, path, body, content_type): (u64, String, String, Option<String>, Option<String>) =
            serde_json::from_str(&packet).context("invalid capture request")?;
        ensure!(self.calls.len() < 8 && seq == self.calls.len() as u64 + 1, "invalid capture sequence");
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

pub(in crate::runtime) async fn check(turn: &Turn<'_>, args: &Value) -> Result<bool> {
    let mut ask = false;
    let p = turn.current_policy().await?;
    let preview = super::super::capsule_operation(&p, "capsule_preview", args, args["id"].as_str(), false);
    ask |= super::super::requires_approval("capsule_preview", preview)?;
    ask |= super::super::allowed(turn, "browser_screenshot").await? == crate::policy::Decision::Ask;
    if let Some(actions) = args["actions"].as_array() {
        for action in actions {
            let name = if action.get("fill").is_some() {
                "browser_type"
            } else if action.get("expectText").is_some() {
                "browser_snapshot"
            } else {
                "browser_click"
            };
            ask |= super::super::allowed(turn, name).await? == crate::policy::Decision::Ask;
        }
    }
    if let Some(id) = args["id"].as_str() {
        let rev: i64 =
            sqlx::query_scalar("SELECT revision FROM capsule_projects WHERE owner_id=$1 AND id=$2")
                .bind(turn.store.db.owner.to_string())
                .bind(id)
                .fetch_one(&turn.store.db.pool)
                .await?;
        ensure!(Some(rev) == args["revision"].as_i64(), Changed);
    }
    Ok(ask)
}

fn offline_bundle(files: &Files, actions: Option<&Value>) -> Result<Value> {
    let mut bundle = json!(browser_bundle(files.clone(), 0, 0)?);
    bundle["internet"] = json!(false);
    if let Some(actions) = actions {
        bundle["actions"] = actions.clone();
    }
    Ok(bundle)
}

pub(in crate::runtime) async fn prepare(turn: &Turn<'_>, args: &Value) -> Result<(String, Files, Files)> {
    let (title, mut files) = if let Some(id) = args["id"].as_str() {
        let source = turn.runtime.pod_source(id).await?;
        ensure!(Some(source.revision) == args["revision"].as_i64(), Changed);
        ensure!(!source.files.is_empty(), "capture requires a browser capsule");
        (source.title, source.files)
    } else {
        ("Capsule".into(), serde_json::from_value(args["files"].clone())?)
    };
    let before = if args.get("changes").is_some() || args.get("edits").is_some() {
        files.clone()
    } else {
        Files::new()
    };
    if let Some(delta) = args.get("changes") {
        apply_changes(&mut files, delta)?;
    }
    if let Some(edits) = args.get("edits") {
        ensure!(args.get("changes").is_none(), "choose changes or edits");
        apply_edits(&mut files, edits)?;
    }
    validate_source("", &files)?;
    Ok((title, before, files))
}

pub(in crate::runtime) async fn run(
    host: &mut CodeHost<'_>,
    turn: &Turn<'_>,
    args: &Value,
    renderer: CaptureRenderer,
    files: Files,
) -> Result<Value> {
    let _slot = SLOTS.try_acquire().context("Capsule capture busy")?;
    check(turn, args).await?;
    let bundle = offline_bundle(&files, args.get("actions"))?;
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
        let callback = move |packet| {
            let backend = backend.clone();
            let sources = sources.clone();
            async move { backend.lock().await.respond(&sources, packet).await }
        };
        let (jpeg, mut info) = match &renderer {
            CaptureRenderer::Cdp => {
                turn.browsers.capture_service()?.pod_capture(bundle.clone(), w, h, dark, callback).await?
            }
            CaptureRenderer::Desktop(target) => {
                turn.devices.capture(target, bundle.clone(), (w, h), dark, callback).await?
            }
        };
        ensure!(info.is_object(), "invalid capture diagnostics");
        info["viewport"] = view.clone();
        info["api"] = json!(state.lock().await.calls);
        diagnostics.push(info);
        let bytes = tokio::task::spawn_blocking(move || validated_jpeg(&jpeg, w, h))
            .await?
            .map_err(|_| anyhow::anyhow!("invalid capture JPEG or viewport size"))?;
        shots.push((format!("capsule-{name}.jpg"), bytes));
    }
    check(turn, args).await?;
    let mut attachments = vec![];
    for (name, bytes) in shots {
        attachments.push(turn.server.attachments.stage(&name, bytes).await?);
    }
    turn.conv.show_attachments(&attachments).await?;
    for file in attachments {
        host.tool_media.push(crate::llm::MediaPart {
            source: Default::default(),
            attachment: file.id,
            mime: file.mime,
            width: file.metadata.width.context("invalid capture")?,
            height: file.metadata.height.context("invalid capture")?,
            data: None,
        });
    }
    Ok(json!({"offline":true,"untrusted_diagnostics":diagnostics}))
}

fn validated_jpeg(jpeg: &str, w: u32, h: u32) -> Result<Vec<u8>> {
    use crate::devices::MAX_CAPTURE_BYTES;
    use image::{ImageDecoder, codecs::jpeg::JpegDecoder};
    ensure!(jpeg.len() <= MAX_CAPTURE_BYTES.div_ceil(3) * 4, "capture too large");
    let bytes = STANDARD.decode(jpeg)?;
    ensure!(bytes.len() <= MAX_CAPTURE_BYTES, "capture too large");
    let decoder = JpegDecoder::new(std::io::Cursor::new(&bytes)).context("invalid capture JPEG")?;
    ensure!(decoder.dimensions() == (w, h), "unexpected capture size");
    image::DynamicImage::from_decoder(decoder).context("invalid capture JPEG")?;
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn offline_bundle_contains_only_public_assets_and_actions() -> Result<()> {
        let files = serde_json::from_value(json!({
            "server.js":"private", "lib/backend.js":"private", "capsule.json":"private",
            "public/app.html":"view", "public/app.css":"style", "public/app.js":"script",
            "public/lib/a.js":"library"
        }))?;
        let actions = json!([{"click":"button"}]);
        assert_eq!(
            offline_bundle(&files, Some(&actions))?,
            json!({
                "html":"view", "css":"style", "js":"script", "assets":{"lib/a.js":"library"},
                "actions":actions,"internet":false,"revision":0,"generation":0
            })
        );
        Ok(())
    }

    #[test]
    fn validates_jpeg_and_exact_viewport_before_staging() -> Result<()> {
        let mut bytes = Vec::new();
        image::codecs::jpeg::JpegEncoder::new(&mut bytes).encode_image(&image::RgbImage::new(3, 5))?;
        let encoded = STANDARD.encode(&bytes);
        assert_eq!(validated_jpeg(&encoded, 3, 5)?, bytes);
        assert!(validated_jpeg(&encoded, 5, 3).is_err());
        assert!(validated_jpeg("not base64", 3, 5).is_err());
        assert!(validated_jpeg(&STANDARD.encode(b"not jpeg"), 3, 5).is_err());
        Ok(())
    }
    #[tokio::test]
    async fn sandbox_rejects_external_and_out_of_order_requests() {
        let mut state = Sandbox::default();
        for packet in
            [json!([1, "GET", "https://example.com", null, null]), json!([2, "GET", "/api/a", null, null])]
        {
            assert!(state.respond(&Files::new(), packet.to_string()).await.is_err());
        }
        assert!(state.calls.is_empty());
    }
}
