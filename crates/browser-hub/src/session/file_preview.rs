//! Inert Files previews. Never enter a browsing profile, grant a host binding,
//! or interpolate a file (even Markdown) into JavaScript.
use super::{
    Services,
    pod_capture::{command, isolated_frame, offline},
};
use anyhow::{Context, Result, bail, ensure};
use cdp::Cdp;
use pulldown_cmark::{Event, Options, Parser, html};
use serde_json::{Value, json};
use std::time::Duration;
use tokio::{sync::OnceCell, time::timeout};

const MOUNT: &str = include_str!("file_preview.js");
const RUN: &str = include_str!("file_run.js");
const ACTION: &str = include_str!("../../../../app/web/pod_action.js");
const LAYOUT: &str = include_str!("../../../../app/web/pod_layout.js");
// Peer connections bypass CSP and request interception. Installed before any
// file script, in every frame of the target.
const NO_RTC: &str = "for (const name of ['RTCPeerConnection','webkitRTCPeerConnection','RTCIceTransport']) { try { Object.defineProperty(window, name, {value: undefined, configurable: false}); } catch (_) {} }";
const MAX_ACTIONS: usize = 12;
const MAX_CONSOLE: usize = 20;
const MEASURE: &str = r#"async function(y) {
    await document.fonts.ready;
    window.scrollTo({top:y, behavior:'instant'});
    await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)));
    const root = document.documentElement;
    return {scroll_y:window.scrollY, scroll_width:root.scrollWidth, scroll_height:root.scrollHeight};
}"#;

pub struct FileViewport {
    pub width: u32,
    pub height: u32,
    pub dark: bool,
    pub scroll_y: u32,
    pub open_details: Vec<u32>,
    /// Run the file's own scripts, then these actions. The caller owns consent.
    pub script: Option<Vec<Value>>,
}

impl FileViewport {
    pub const MAX_BYTES: usize = 2 * 1024 * 1024;

    pub fn validate(&self) -> Result<()> {
        ensure!(
            (128..=2048).contains(&self.width) && (128..=2048).contains(&self.height),
            "viewport must be 128..2048 pixels per side"
        );
        ensure!(self.scroll_y <= 1_000_000, "scroll_y exceeds 1000000");
        ensure!(
            self.open_details.len() <= 32 && self.open_details.iter().all(|&n| n > 0),
            "expected up to 32 one-based details indices"
        );
        if let Some(actions) = &self.script {
            ensure!(self.open_details.is_empty(), "use a click action instead of open_details");
            ensure!(actions.len() <= MAX_ACTIONS, "expected up to {MAX_ACTIONS} actions");
        }
        Ok(())
    }
}

fn markdown(source: &str) -> Result<String> {
    // Raw HTML in Markdown is literal, not a second source of styles or markup.
    let parser = Parser::new_ext(source, Options::ENABLE_TABLES | Options::ENABLE_STRIKETHROUGH);
    let mut output = String::from(
        "<style>body{font:16px/1.55 system-ui,sans-serif;max-width:52rem;margin:auto;padding:24px}pre,code,th{background:#8882}pre,th,td{padding:8px}pre{white-space:pre-wrap}table{border-collapse:collapse}td,th{border:1px solid #8888}blockquote{margin:0;padding-left:16px;border-left:4px solid #8888}a{color:#4084dc}</style>",
    );
    let events = parser.map(|event| match event {
        Event::Html(text) | Event::InlineHtml(text) => Event::Text(text),
        other => other,
    });
    // Bound expansion (e.g. sparse tables) before sending any markup to CDP.
    let mut writer = vec![0u8; 4 * FileViewport::MAX_BYTES];
    let mut buf = std::io::Cursor::new(writer.as_mut_slice());
    html::write_html_io(&mut buf, events).context("Markdown preview too large")?;
    let len = buf.position() as usize;
    output.push_str(std::str::from_utf8(&writer[..len])?);
    Ok(output)
}

impl Services {
    pub async fn file_preview(
        &self,
        source: String,
        is_markdown: bool,
        view: FileViewport,
    ) -> Result<(String, Value)> {
        view.validate()?;
        ensure!(source.len() <= FileViewport::MAX_BYTES, "preview exceeds 2 MiB");
        ensure!(!is_markdown || view.script.is_none(), "Markdown has no scripts to run");
        let limit = if view.script.is_some() { 20 } else { 10 };
        let source =
            if is_markdown { tokio::task::spawn_blocking(move || markdown(&source)).await?? } else { source };
        // On cancellation, dropping the context closes the socket (Chrome
        // disposeOnDetach) or private pipe (embedded reaper owns the child).
        timeout(Duration::from_secs(limit), async {
            let (context, page, reaper) = self.open_page(true).await?;
            let result = capture(&page, source, view).await;
            context.dispose().await?;
            if let Some(reaper) = reaper {
                reaper.await?;
            }
            result
        })
        .await
        .context("File preview timed out; look for an endless loop in the file")?
    }
}

async fn capture(page: &Cdp, source: String, view: FileViewport) -> Result<(String, Value)> {
    offline(page, None, view.dark).await?;
    page.call(
        "Emulation.setDeviceMetricsOverride",
        json!({"width":view.width,"height":view.height,"deviceScaleFactor":1,"mobile":false}),
    )
    .await?;
    let scripted = view.script.is_some();
    if scripted {
        prepare_scripts(page, None).await?;
    }
    let mut events = page.events();
    // A sandboxed iframe can be a separate target. Never resume that target
    // until the same fail-closed network settings have been installed there.
    page.call("Target.setAutoAttach",json!({"autoAttach":true,"flatten":true,"waitForDebuggerOnStart":true,"filter":[{"type":"iframe","exclude":false},{"exclude":true}]})).await?;
    let session = OnceCell::new();
    let work = render(page, source, &view, &session);
    tokio::pin!(work);
    let mut loaded = false;
    let mut console = Vec::new();
    loop {
        tokio::select! {
            biased;
            event = events.recv() => {
                let event = event.context("lost preview browser events")?;
                let p = &event["params"];
                match event["method"].as_str().unwrap_or_default() {
                    "Target.attachedToTarget" => {
                        ensure!(p["targetInfo"]["type"] == "iframe", "unexpected preview target");
                        let id = p["sessionId"].as_str().context("missing frame session")?;
                        session.set(id.to_owned()).map_err(|_| anyhow::anyhow!("unexpected nested frame"))?;
                        offline(page, Some(id), view.dark).await?;
                        if scripted {
                            prepare_scripts(page, Some(id)).await?;
                        }
                        page.child_call(id, "Runtime.runIfWaitingForDebugger", json!({})).await?;
                    }
                    "Fetch.requestPaused" => {
                        command(page, event["sessionId"].as_str(), "Fetch.failRequest", json!({"requestId":p["requestId"],"errorReason":"BlockedByClient"})).await?;
                    }
                    "Page.frameNavigated" => {
                        ensure!(!loaded && p["frame"]["url"] == "about:srcdoc" && (p["frame"]["parentId"].is_string() || event["sessionId"].is_string()), "preview navigation blocked");
                        loaded = true;
                    }
                    "Page.frameDetached" if p["reason"] == "swap" && event.get("sessionId").is_none() && !loaded => {}
                    "Page.frameRequestedNavigation" | "Page.frameScheduledNavigation" if p["url"] == "about:srcdoc" => {}
                    "Page.frameRequestedNavigation" | "Page.frameScheduledNavigation" | "Page.windowOpen" | "Page.downloadWillBegin" | "Page.frameDetached" | "Target.detachedFromTarget" => bail!("preview navigation blocked"),
                    method if scripted && console.len() < MAX_CONSOLE => console.extend(diagnostic(method, p)),
                    _ => {}
                }
            }
            result = &mut work => {
                let (image, mut summary) = result?;
                if scripted {
                    summary["console"] = json!(console);
                }
                return Ok((image, summary));
            }
        }
    }
}

async fn prepare_scripts(page: &Cdp, id: Option<&str>) -> Result<()> {
    command(page, id, "Page.addScriptToEvaluateOnNewDocument", json!({"source":NO_RTC})).await?;
    // CSP and blocked resource messages are only reported here.
    command(page, id, "Log.enable", json!({})).await?;
    Ok(())
}

/// Untrusted page output, bounded per message.
fn diagnostic(method: &str, p: &Value) -> Option<Value> {
    let (level, text) = match method {
        "Runtime.exceptionThrown" => {
            let d = &p["exceptionDetails"];
            let text =
                d["exception"]["description"].as_str().or(d["text"].as_str()).unwrap_or("script error");
            ("exception", text.to_owned())
        }
        "Runtime.consoleAPICalled" => {
            let args = p["args"].as_array()?;
            let text = args.iter().map(|arg| match (&arg["value"], arg["description"].as_str()) {
                (Value::String(text), _) => text.clone(),
                (Value::Null, Some(text)) => text.to_owned(),
                (value, _) => value.to_string(),
            });
            (p["type"].as_str()?, text.collect::<Vec<_>>().join(" "))
        }
        "Log.entryAdded" if p["entry"]["level"] == "error" => {
            ("blocked", p["entry"]["text"].as_str()?.to_owned())
        }
        _ => return None,
    };
    Some(json!({"level":level,"text":text.chars().take(400).collect::<String>()}))
}

async fn act(page: &Cdp, id: Option<&str>, world: i64, actions: &[Value]) -> Result<Vec<Value>> {
    let mut steps = Vec::new();
    for (index, action) in actions.iter().enumerate() {
        let start = tokio::time::Instant::now();
        let error = loop {
            let outcome = command(
                page,
                id,
                "Runtime.callFunctionOn",
                json!({"executionContextId":world,"functionDeclaration":ACTION,"arguments":[{"value":action}],"returnByValue":true}),
            )
            .await?;
            let value = &outcome["result"]["value"];
            if value["ok"] == true {
                break None;
            }
            match value["wait"].as_str() {
                Some(_) if start.elapsed() < Duration::from_millis(800) => {
                    tokio::time::sleep(Duration::from_millis(40)).await;
                }
                Some(reason) => break Some(reason.to_owned()),
                None => break Some(value["error"].as_str().unwrap_or("interaction failed").to_owned()),
            }
        };
        let failed = error.is_some();
        steps.push(match error {
            Some(error) => json!({"step":index + 1,"error":error}),
            None => json!({"step":index + 1,"ok":true}),
        });
        if failed {
            break;
        }
    }
    Ok(steps)
}

async fn render(
    page: &Cdp,
    source: String,
    view: &FileViewport,
    session: &OnceCell<String>,
) -> Result<(String, Value)> {
    let top = page.call("Runtime.evaluate", json!({"expression":"window"})).await?;
    let mount = page.call("Runtime.callFunctionOn", json!({
        "objectId":top["result"]["objectId"], "functionDeclaration":if view.script.is_some() { RUN } else { MOUNT },
        "arguments":[{"value":source},{"value":view.open_details}], "awaitPromise":true,"returnByValue":true
    })).await?;
    let count = mount["result"]["value"]
        .as_u64()
        .context("Could not prepare static document; check markup size and nesting")?;
    ensure!(
        view.open_details.iter().all(|&n| u64::from(n) <= count),
        "document has only {count} details elements"
    );
    let id = session.get().map(String::as_str);
    let world = isolated_frame(page, id).await?;
    let mut steps = Vec::new();
    if let Some(actions) = &view.script {
        steps = act(page, id, world, actions).await?;
        // Let short transitions and timers started by the last action finish.
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    let measurement = command(
        page,
        id,
        "Runtime.callFunctionOn",
        json!({
            "executionContextId":world, "functionDeclaration":MEASURE, "arguments":[{"value":view.scroll_y}],
            "awaitPromise":true, "returnByValue":true
        }),
    )
    .await?;
    let mut summary = measurement["result"]["value"].clone();
    ensure!(summary.is_object(), "preview layout unavailable");
    if let Some(actions) = &view.script {
        let layout = command(
            page,
            id,
            "Runtime.evaluate",
            json!({"expression":LAYOUT,"contextId":world,"returnByValue":true}),
        )
        .await?;
        for key in ["text", "overflowX", "overflow"] {
            summary[key] = layout["result"]["value"][key].clone();
        }
        if !actions.is_empty() {
            let ok = steps.len() == actions.len() && steps.iter().all(|step| step["ok"] == true);
            summary["actions_ok"] = json!(ok);
            summary["actions"] = json!(steps);
        }
    } else {
        summary["details_count"] = json!(count);
    }
    summary["dark"] = json!(view.dark);
    let shot = page
        .call(
            "Page.captureScreenshot",
            json!({"format":"jpeg","quality":88,"fromSurface":true,"captureBeyondViewport":false}),
        )
        .await?;
    Ok((shot["data"].as_str().context("missing preview image")?.to_owned(), summary))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn markdown_is_formatted_but_raw_html_is_text() -> Result<()> {
        let html = markdown(
            "# Heading\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\n<script>alert(1)</script>\n\n**OK** <img onerror=alert(1)>",
        )?;
        assert!(html.contains("<h1>Heading</h1>") && html.contains("<table>"));
        assert!(html.contains("<strong>OK</strong>"));
        assert!(!html.contains("<script") && !html.contains("<img"));
        assert!(html.contains("&lt;script"));
        Ok(())
    }

    #[tokio::test]
    #[ignore = "requires dedicated Chrome TEST_CDP"]
    async fn chromium_preview_is_inert_and_offline() -> Result<()> {
        let site = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let url = format!("http://{}/", site.local_addr()?);
        let dir = tempfile::tempdir()?;
        let (_, vault) = vault::Vault::open(dir.path().into(), None, None).await?;
        let services = Services::new(std::env::var("TEST_CDP")?, vault);
        let source = format!(
            r#"<meta http-equiv="refresh" content="0;url={url}">
            <style>@import '{url}';body{{background:url({url})}}</style>
            <script>document.body.remove()</script><iframe src="{url}"></iframe>
            <img src="{url}" onerror="document.body.remove()">
            <details><summary>Expand</summary><div style="height:1600px"></div></details>"#
        );
        let view = FileViewport {
            width: 500,
            height: 420,
            dark: false,
            scroll_y: 201,
            open_details: vec![1],
            script: None,
        };
        let (image, layout) = services.file_preview(source, false, view).await?;
        assert!(image.starts_with("/9j/"));
        assert_eq!(layout["details_count"], 1);
        assert_eq!(layout["scroll_y"], 201);
        assert!(layout["scroll_height"].as_u64().unwrap() >= 1600);
        assert!(timeout(Duration::from_millis(50), site.accept()).await.is_err());
        Ok(())
    }

    fn running(actions: Value) -> FileViewport {
        let script = Some(actions.as_array().unwrap().clone());
        FileViewport { width: 500, height: 420, dark: false, scroll_y: 0, open_details: vec![], script }
    }

    #[tokio::test]
    #[ignore = "requires dedicated Chrome TEST_CDP"]
    async fn chromium_runs_and_operates_a_file_offline() -> Result<()> {
        let site = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let url = format!("http://{}/", site.local_addr()?);
        let dir = tempfile::tempdir()?;
        let (_, vault) = vault::Vault::open(dir.path().into(), None, None).await?;
        let services = Services::new(std::env::var("TEST_CDP")?, vault);
        let source = format!(
            r#"<!doctype html><input id="name"><button id="go">Go</button><button id="bad">Bad</button><p id="out"></p>
            <p id="env"></p><img src="{url}img"><script>
            const out = document.getElementById('out');
            document.getElementById('go').onclick = () => setTimeout(() => {{ out.textContent = 'Hi ' + document.getElementById('name').value; }}, 100);
            document.getElementById('bad').onclick = () => {{ throw new Error('broken handler'); }};
            let storage = 'open'; try {{ localStorage.length; }} catch (_) {{ storage = 'blocked'; }}
            document.getElementById('env').textContent = [typeof RTCPeerConnection, origin, storage].join(' ');
            console.log('ready', 1);
            fetch('{url}fetch').catch(() => console.warn('no network'));
            navigator.sendBeacon('{url}beacon'); new WebSocket('{url}'.replace('http', 'ws')); new Image().src = '{url}pixel';
            </script>"#
        );
        let actions = json!([{"fill":"#name","value":"Unum"},{"click":"#go"},{"expectText":"#out","value":"Hi Unum"},{"click":"#bad"}]);
        let (image, info) = services.file_preview(source.clone(), false, running(actions)).await?;
        assert!(image.starts_with("/9j/"));
        assert_eq!(info["actions_ok"], true, "{info}");
        let text = info["text"].as_str().unwrap();
        assert!(text.contains("Hi Unum") && text.contains("undefined null blocked"), "{text}");
        let console = info["console"].to_string();
        for expected in ["ready 1", "no network", "broken handler", "blocked"] {
            assert!(console.contains(expected), "{expected}: {console}");
        }
        // The first failure stops the sequence but still returns the screen.
        let actions = json!([{"click":"#missing"},{"click":"#go"}]);
        let (_, info) = services.file_preview(source, false, running(actions)).await?;
        assert_eq!(info["actions_ok"], false);
        assert_eq!(info["actions"], json!([{"step":1,"error":"no match"}]));
        for escape in ["location = 'URL'", "document.body.innerHTML = '<iframe srcdoc=\"x\"></iframe>'"] {
            let source = format!("<p>x</p><script>{}</script>", escape.replace("URL", &url));
            let result = services.file_preview(source, false, running(json!([]))).await;
            if let Ok((_, info)) = result {
                assert!(info["console"].to_string().contains("blocked"), "{escape}: {info}");
            }
        }
        assert!(timeout(Duration::from_millis(100), site.accept()).await.is_err());
        // An endless loop ends with its browser context, not the service.
        let hang = "<script>while (true) {}</script>".to_owned();
        assert!(services.file_preview(hang, false, running(json!([]))).await.is_err());
        services.file_preview("<p>after</p>".into(), false, running(json!([]))).await?;
        Ok(())
    }
}
