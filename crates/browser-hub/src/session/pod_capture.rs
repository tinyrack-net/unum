//! One approved view, without Session, sign-in state, bindings or a local HTTP server.
use super::Services;
use anyhow::{Context, Result, ensure};
use cdp::Cdp;
use serde_json::{Value, json};
use std::{future::Future, time::Duration};
use tokio::time::{sleep, timeout};

const HOST: &str = include_str!("../../../../app/web/pod_host.js");
const MOUNT: &str = include_str!("pod_capture.js");
const ACTION: &str = include_str!("../../../../app/web/pod_action.js");
const LAYOUT: &str = include_str!("../../../../app/web/pod_layout.js");

impl Services {
    /// Caller owns per-view consent and scopes the disposable backend callback.
    pub async fn pod_capture<F, Fut>(
        &self,
        bundle: Value,
        width: u32,
        height: u32,
        dark: bool,
        callback: F,
    ) -> Result<(String, Value)>
    where
        F: FnMut(String) -> Fut + Send,
        Fut: Future<Output = Result<String>> + Send,
    {
        ensure!(bundle["internet"] == false, "capture requires an offline Pod");
        ensure!((1..=4096).contains(&width) && (1..=4096).contains(&height), "invalid capture size");
        // The capture uses the configured engine, never a signed-in Session.
        // Dropping the context on cancellation closes the socket or native pipe.
        timeout(Duration::from_secs(10), async {
            let (context, page, reaper) = self.open_page(true).await?;
            let result = capture(&page, bundle, width, height, dark, callback).await;
            context.dispose().await?;
            if let Some(reaper) = reaper {
                reaper.await?;
            }
            result
        })
        .await
        .context("Pod capture timed out")?
    }
}

async fn capture<F, Fut>(
    page: &Cdp,
    bundle: Value,
    width: u32,
    height: u32,
    dark: bool,
    callback: F,
) -> Result<(String, Value)>
where
    F: FnMut(String) -> Fut + Send,
    Fut: Future<Output = Result<String>> + Send,
{
    offline(page, None, dark).await?;
    page.call(
        "Emulation.setDeviceMetricsOverride",
        json!({"width":width,"height":height,"deviceScaleFactor":1,"mobile":false}),
    )
    .await?;
    page.eval(HOST).await?;
    let mut events = page.events();
    // Site-isolated Chromium moves sandboxed srcdoc to a separate renderer.
    // Pause it before any Pod script and install the same network restrictions.
    page.call("Target.setAutoAttach",json!({"autoAttach":true,"flatten":true,"waitForDebuggerOnStart":true,"filter":[{"type":"iframe","exclude":false},{"exclude":true}]})).await?;
    let session = tokio::sync::OnceCell::new();
    let work = render(page, bundle, callback, &session);
    tokio::pin!(work);
    let mut errors = Vec::new();
    let mut warnings = Vec::new();
    let mut child = false;
    loop {
        tokio::select! {
            biased;
            event = events.recv() => {
                let event = event.context("lost Pod browser events")?;
                let p = &event["params"];
                match event["method"].as_str().unwrap_or_default() {
                    "Target.attachedToTarget" => {
                        ensure!(p["targetInfo"]["type"]=="iframe" && session.get().is_none(),"unexpected capture target");
                        let id=p["sessionId"].as_str().context("missing frame session")?;
                        session.set(id.to_owned()).map_err(|_|anyhow::anyhow!("duplicate frame"))?;
                        offline(page,Some(id),dark).await?;
                        page.child_call(id,"Runtime.runIfWaitingForDebugger",json!({})).await?;
                    }
                    "Page.frameDetached" if p["reason"]=="swap" && event.get("sessionId").is_none() && !child => {}
                    "Target.detachedFromTarget"=>anyhow::bail!("Pod frame closed"),
                    "Fetch.requestPaused" => {
                        command(page,event["sessionId"].as_str(),"Fetch.failRequest", json!({"requestId":p["requestId"],"errorReason":"BlockedByClient"})).await?;
                    }
                    "Page.frameNavigated" => {
                        ensure!(!child && p["frame"]["url"] == "about:srcdoc" && (p["frame"]["parentId"].is_string() || event["sessionId"].is_string()), "Pod navigation blocked: unexpected frame, srcdoc={}, child={}",p["frame"]["url"]=="about:srcdoc",child);
                        child = true;
                    }
                    "Page.frameRequestedNavigation" | "Page.frameScheduledNavigation" if p["url"] != "about:srcdoc" => anyhow::bail!("Pod navigation blocked: {} ({})",event["method"],p["reason"]),
                    "Page.frameDetached" | "Page.windowOpen" | "Page.downloadWillBegin" => anyhow::bail!("Pod navigation blocked: {} ({})",event["method"],p["reason"]),
                    "Runtime.exceptionThrown" => {
                        let d = &p["exceptionDetails"];
                        record(&mut errors, d["exception"]["description"].as_str().or(d["text"].as_str()));
                    }
                    "Runtime.consoleAPICalled" if p["type"] == "warning" => {
                        record(&mut warnings,p["args"][0]["value"].as_str());
                    }
                    "Runtime.consoleAPICalled" if p["type"] == "error" => {
                        let arg = &p["args"][0];
                        record(&mut errors, arg["value"].as_str().or(arg["description"].as_str()));
                    }
                    _ => {}
                }
            }
            result = &mut work => {
                let (jpeg, mut summary) = result?;
                summary["errors"] = json!(errors);
                summary["warnings"] = json!(warnings);
                summary["dark"] = json!(dark);
                return Ok((jpeg, summary));
            }
        }
    }
}

fn record(errors: &mut Vec<String>, message: Option<&str>) {
    if errors.len() < 10 {
        errors.push(message.unwrap_or("script error").chars().take(400).collect());
    }
}

pub(super) async fn command(page: &Cdp, session: Option<&str>, method: &str, params: Value) -> Result<Value> {
    match session {
        Some(id) => page.child_call(id, method, params).await,
        None => page.call(method, params).await,
    }
}
pub(super) async fn offline(page: &Cdp, id: Option<&str>, dark: bool) -> Result<()> {
    for method in ["Page.enable", "Runtime.enable", "Network.enable"] {
        command(page, id, method, json!({})).await?;
    }
    command(page, id, "Network.setCacheDisabled", json!({"cacheDisabled":true})).await?;
    command(page, id, "Network.setBypassServiceWorker", json!({"bypass":true})).await?;
    command(
        page,
        id,
        "Network.emulateNetworkConditions",
        json!({"offline":true,"latency":0,"downloadThroughput":0,"uploadThroughput":0}),
    )
    .await?;
    command(
        page,
        id,
        "Network.setBlockedURLs",
        json!({"urls":["http:*","https:*","ws:*","wss:*","file:*","ftp:*"]}),
    )
    .await?;
    command(page, id, "Fetch.enable", json!({"patterns":[{"urlPattern":"*","requestStage":"Request"}]}))
        .await?;
    let scheme = if dark { "dark" } else { "light" };
    command(
        page,
        id,
        "Emulation.setEmulatedMedia",
        json!({"features":[{"name":"prefers-color-scheme","value":scheme}]}),
    )
    .await?;
    Ok(())
}
pub(super) async fn isolated_frame(page: &Cdp, id: Option<&str>) -> Result<i64> {
    let tree = command(page, id, "Page.getFrameTree", json!({})).await?;
    let frame = if id.is_some() {
        &tree["frameTree"]["frame"]
    } else {
        &tree["frameTree"]["childFrames"][0]["frame"]
    };
    ensure!(frame["url"] == "about:srcdoc", "missing Pod frame");
    let world = command(page, id, "Page.createIsolatedWorld", json!({"frameId":frame["id"]})).await?;
    world["executionContextId"].as_i64().context("missing Pod execution context")
}

async fn render<F, Fut>(
    page: &Cdp,
    bundle: Value,
    mut callback: F,
    session: &tokio::sync::OnceCell<String>,
) -> Result<(String, Value)>
where
    F: FnMut(String) -> Fut + Send,
    Fut: Future<Output = Result<String>> + Send,
{
    // Pass both source and replies as CDP values, never as executable text.
    let mut bundle = bundle;
    let actions =
        bundle.as_object_mut().context("invalid bundle")?.remove("actions").unwrap_or_else(|| json!([]));
    let actions = actions.as_array().context("expected actions")?;
    ensure!(actions.len() <= 12, "too many actions");
    let mut steps = Vec::new();
    let mut acted = false;
    let mut waiting = None;
    let mut context = None;
    let top = page.call("Runtime.evaluate", json!({"expression":"window"})).await?;
    let mount = page.call("Runtime.callFunctionOn", json!({"objectId":top["result"]["objectId"],"functionDeclaration":MOUNT,"arguments":[{"value":bundle.to_string()}]})).await?;
    let poll = mount["result"]["objectId"].as_str().context("Pod mount failed")?;
    let mut reply: Option<String> = None;
    let mut calls = 0;
    loop {
        let result = page.call("Runtime.callFunctionOn", json!({"objectId":poll,"functionDeclaration":"function(value,acted){return this(value,acted)}","arguments":[{"value":reply.take()},{"value":std::mem::take(&mut acted)}],"returnByValue":true})).await?;
        ensure!(result.get("exceptionDetails").is_none(), "Pod bridge stopped");
        match &result["result"]["value"] {
            Value::Bool(true) => {
                let Some(action) = actions.get(steps.len()) else { break };
                let id = session.get().map(String::as_str);
                let world = match context {
                    Some(world) => world,
                    None => {
                        let world = isolated_frame(page, id).await?;
                        context = Some(world);
                        world
                    }
                };
                let outcome = command(
                    page,
                    id,
                    "Runtime.callFunctionOn",
                    json!({
                        "executionContextId":world,"functionDeclaration":ACTION,
                        "arguments":[{"value":action}],"returnByValue":true
                    }),
                )
                .await?;
                let value = &outcome["result"]["value"];
                let step = steps.len() + 1;
                if let Some(reason) = value["wait"].as_str() {
                    let start = waiting.get_or_insert_with(tokio::time::Instant::now);
                    if start.elapsed() < Duration::from_millis(800) {
                        sleep(Duration::from_millis(40)).await;
                        continue;
                    }
                    steps.push(json!({"step":step,"error":reason}));
                    break;
                }
                if value["ok"] != true {
                    steps.push(
                        json!({"step":step,"error":value["error"].as_str().unwrap_or("interaction failed")}),
                    );
                    break;
                }
                steps.push(json!({"step":step,"ok":true}));
                waiting = None;
                acted = true;
            }
            Value::String(packet) => {
                let data: Value = serde_json::from_str(packet)?;
                ensure!(
                    calls < 8 && data[2].as_str().is_some_and(|path| path.starts_with("/api/")),
                    "Pod request blocked"
                );
                calls += 1;
                reply = Some(callback(packet.clone()).await?);
            }
            _ => sleep(Duration::from_millis(30)).await,
        }
    }
    let id = session.get().map(String::as_str);
    let context = isolated_frame(page, id).await?;
    let metrics = command(
        page,
        id,
        "Runtime.evaluate",
        json!({"expression":LAYOUT,"contextId":context,"returnByValue":true}),
    )
    .await?;
    let mut summary = metrics["result"]["value"].clone();
    ensure!(summary.is_object(), "Pod layout unavailable");
    summary["requests"] = json!(calls);
    if !actions.is_empty() {
        summary["actionsOk"] =
            json!(steps.len() == actions.len() && steps.iter().all(|step| step["ok"] == true));
        summary["actions"] = json!(steps);
    }
    let image = page
        .call(
            "Page.captureScreenshot",
            json!({"format":"jpeg","quality":85,"fromSurface":true,"captureBeyondViewport":false}),
        )
        .await?;
    Ok((image["data"].as_str().context("missing Pod screenshot")?.to_owned(), summary))
}
