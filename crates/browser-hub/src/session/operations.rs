use super::*;
mod blockers;
use base64::{Engine, engine::general_purpose::STANDARD};
pub use blockers::Obscured;
use unum_proto::client::MAX_FILE_BYTES;

pub(super) fn web_origin(url: &str) -> Result<String> {
    let u = reqwest::Url::parse(url)?;
    anyhow::ensure!(
        matches!(u.scheme(), "http" | "https") && u.username().is_empty() && u.password().is_none(),
        "invalid web address"
    );
    Ok(u.origin().ascii_serialization())
}

// Never install grants while waiting for the owner. The busy lock serializes
// scopes, and cancellation must revoke even a partially dispatched operation.
#[derive(Default)]
pub(super) struct Documents {
    pub(super) id: Uuid,
    origins: HashSet<String>,
    current: Option<String>,
    execution: Option<String>,
    post: bool,
}
pub(super) struct Scope<'a>(&'a StdMutex<Documents>);
impl Drop for Scope<'_> {
    fn drop(&mut self) {
        *self.0.lock().unwrap() = Documents::default();
    }
}
impl Documents {
    pub(super) fn request(&mut self, p: &Value, url: &str) -> Option<Uuid> {
        let origin = web_origin(url).ok()?;
        if !self.origins.contains(&origin) {
            return None;
        }
        // Only a declared destination can receive an agent-triggered document
        // POST. Do not replay even on same-origin 307/308, or reuse a read grant.
        let read = matches!(p["request"]["method"].as_str(), Some("GET" | "HEAD"));
        // The source and a declared link/form can both be approved. That does
        // not authorize a redirect between them or a different initial URL.
        let crossing = self.current.as_ref().is_some_and(|o| o != &origin);
        if !read || crossing {
            if p["redirectedRequestId"].is_string()
                || self.execution.as_deref() != Some(url)
                || (!read && (!self.post || p["request"]["method"] != "POST"))
            {
                return None;
            }
            self.execution = None;
            self.current = Some(origin);
        }
        Some(self.id)
    }
    pub(super) fn permits(&self, url: &str) -> bool {
        web_origin(url).is_ok_and(|o| self.origins.contains(&o))
    }
}
impl Session {
    pub fn blocked_origin(&self) -> Option<String> {
        self.shared.blocked_origin.lock().unwrap().clone()
    }

    pub(super) fn scope<'a>(
        &'a self,
        urls: impl IntoIterator<Item = &'a str>,
        execution: Option<&str>,
        post: bool,
    ) -> Result<Scope<'a>> {
        let mut docs = Documents { id: Uuid::new_v4(), post, ..Default::default() };
        for url in urls {
            let origin = web_origin(url)?;
            docs.current.get_or_insert_with(|| origin.clone());
            docs.origins.insert(origin);
        }
        if let Some(url) = execution {
            let mut parsed = reqwest::Url::parse(url)?;
            parsed.set_fragment(None);
            docs.execution = Some(parsed.to_string());
        }
        *self.shared.allowed.lock().unwrap() = docs;
        Ok(Scope(&self.shared.allowed))
    }
}

#[derive(PartialEq)]
pub struct Target {
    session: Uuid,
    generation: u64,
    pub(super) dialog_revision: u64,
    loader: String,
    url: String,
    clear: bool,
    blocker: Option<Uuid>,
    node: Option<u64>,
    focused: bool,
    edit: bool,
    select: Option<String>,
    description: String,
    details: Value,
}
impl Target {
    /// Opt into refusing actions even when a blocking layer does not cover
    /// the target point. Never grants permission to dismiss a layer.
    pub fn require_clear(mut self) -> Self {
        self.clear = true;
        self
    }
    /// Whether access to this page also covers `url`, as a scope would decide.
    pub(super) fn covers(&self, url: &str) -> bool {
        self.origin().is_ok_and(|o| web_origin(url).is_ok_and(|u| u == o))
    }
    pub(super) fn generation(&self) -> u64 {
        self.generation
    }
    /// Label of the option a select target resolved to.
    pub fn option(&self) -> Option<&str> {
        self.details["option"].as_str()
    }
    pub fn origin(&self) -> Result<String> {
        web_origin(&self.url)
    }
    pub fn url(&self) -> &str {
        &self.url
    }
    pub fn description(&self) -> String {
        self.description.chars().filter(|c| !c.is_control()).take(80).collect()
    }
    pub fn destination(&self) -> Option<&str> {
        self.details["destination"].as_str()
    }
    pub fn download_url(&self) -> Result<&str> {
        anyhow::ensure!(self.details["frameUrl"].is_null(), "downloads require the main document");
        let url = self.details["href"].as_str().context("select a same-origin link")?;
        anyhow::ensure!(web_origin(url)? == self.origin()?, "only same-origin downloads");
        Ok(url)
    }
    pub fn plain_input(&self) -> bool {
        self.details["plain"] == true
    }
}

// A named isolated world has clean builtins even when the page overrides
// fetch, DOM getters or File. Resolve backend nodes in that world only.
struct Remote {
    cdp: Cdp,
    group: String,
    id: String,
}
impl Drop for Remote {
    fn drop(&mut self) {
        let cdp = self.cdp.clone();
        let group = self.group.clone();
        tokio::spawn(async move {
            let _ = cdp.call("Runtime.releaseObjectGroup", json!({"objectGroup":group})).await;
        });
    }
}
impl Remote {
    async fn invoke(&self, body: &str, args: Value) -> Result<Value> {
        let params = json!({
            "objectId":self.id,"functionDeclaration":format!("async function(...args){{{body}}}"),
            "arguments":[{"value":args}],"returnByValue":true,"awaitPromise":true
        });
        let mut result = self
            .cdp
            .call("Runtime.callFunctionOn", params)
            .await
            .map_err(|_| anyhow!("browser operation failed"))?;
        Ok(result.pointer_mut("/result/value").context("browser operation unavailable")?.take())
    }
}
const INSPECT: &str = concat!(include_str!("blockers.js"), "\n", include_str!("inspect.js"));
impl Session {
    pub(super) async fn inspect_node(&self, node: u64, script: &str) -> Result<Value> {
        self.isolated(Some(node)).await?.invoke(script, Value::Null).await
    }
    async fn isolated(&self, node: Option<u64>) -> Result<Remote> {
        let cdp = &self.shared.cdp;
        let frame = match node.and_then(|id| self.scope_frame(id)) {
            Some(frame) => frame,
            None => self.frame_value("id").await?,
        };
        let world = cdp
            .call("Page.createIsolatedWorld", json!({"frameId":frame,"worldName":"unum-operations"}))
            .await?;
        let context = world["executionContextId"].as_i64().context("isolated world unavailable")?;
        let mut remote = Remote { cdp: cdp.clone(), group: Uuid::new_v4().to_string(), id: String::new() };
        let object = if let Some(id) = node {
            cdp.call(
                "DOM.resolveNode",
                json!({"backendNodeId":id,"executionContextId":context,"objectGroup":remote.group}),
            )
            .await?["object"]
                .take()
        } else {
            let expression = r#"(()=>{
                let e=document.activeElement;
                while(e?.shadowRoot?.activeElement)e=e.shadowRoot.activeElement;
                return e;
            })()"#;
            cdp.call(
                "Runtime.evaluate",
                json!({"expression":expression,"contextId":context,"objectGroup":remote.group}),
            )
            .await?["result"]
                .take()
        };
        remote.id = object["objectId"].as_str().context("element unavailable")?.to_owned();
        Ok(remote)
    }
    pub(super) async fn inspect_control(
        &self,
        r: Option<u32>,
        focused: bool,
        edit: bool,
        select: Option<&str>,
    ) -> Result<Target> {
        let mut target = self.inspect_page().await?;
        if r.is_some() || focused {
            let node = match r {
                Some(r) => Some(self.node(r).await?),
                None => None,
            };
            let remote = self.isolated(node).await?;
            let id =
                match node {
                    Some(n) => n,
                    None => {
                        self.shared.cdp.call("DOM.describeNode", json!({"objectId":remote.id})).await?["node"]
                            ["backendNodeId"]
                            .as_u64()
                            .context("no keyboard target")?
                    }
                };
            let args = json!({"url":target.url,"edit":edit,"select":select,"focused":focused});
            let details = remote.invoke(INSPECT, args).await?;
            anyhow::ensure!(details.is_object(), "unavailable target");
            if let Some(error) = details["error"].as_str() {
                bail!("{error}");
            }
            target.node = Some(id);
            target.focused = focused;
            target.details = details;
            target.edit = edit;
            target.select = select.map(str::to_owned);
            target.description = self.mask(target.details["label"].as_str().unwrap_or_default());
            if let Some(option) = target.option() {
                // The choice comes first: approvals shorten long descriptions.
                let option: String = self.mask(option).chars().take(60).collect();
                target.description = format!("{option} · {}", target.description);
            }
            anyhow::ensure!(target.loader == self.frame_value("loaderId").await?, "page changed");
        }
        Ok(target)
    }
    async fn inspect_page(&self) -> Result<Target> {
        let tree = self.shared.cdp.call("Page.getFrameTree", json!({})).await?;
        let frame = &tree["frameTree"]["frame"];
        let url = format!(
            "{}{}",
            frame["url"].as_str().context("missing page")?,
            frame["urlFragment"].as_str().unwrap_or_default()
        );
        Ok(Target {
            session: self.id,
            dialog_revision: self.dialog_revision(),
            generation: self.shared.generation.load(std::sync::atomic::Ordering::Acquire),
            loader: frame["loaderId"].as_str().context("missing document")?.to_owned(),
            url,
            clear: false,
            blocker: None,
            node: None,
            focused: false,
            edit: false,
            select: None,
            description: String::new(),
            details: Value::Null,
        })
    }
    async fn inspect(&self, r: Option<u32>) -> Result<Target> {
        self.inspect_control(r, false, false, None).await
    }
    pub async fn target(&self, r: Option<u32>) -> Result<Target> {
        let _busy = self.agent_lock().await?;
        self.inspect(r).await
    }
    pub async fn edit_target(&self, r: u32) -> Result<Target> {
        let _busy = self.agent_lock().await?;
        self.inspect_control(Some(r), false, true, None).await
    }
    /// The approval covers this option, not just the control.
    pub async fn select_target(&self, r: u32, value: &str) -> Result<Target> {
        let _busy = self.agent_lock().await?;
        self.inspect_select(r, value).await
    }
    pub(super) async fn inspect_select(&self, r: u32, value: &str) -> Result<Target> {
        self.inspect_control(Some(r), false, false, Some(value)).await
    }
    pub async fn keyboard_target(&self) -> Result<Target> {
        let _busy = self.agent_lock().await?;
        self.inspect_control(None, true, false, None).await
    }
    pub async fn validate_page(&self, target: &Target) -> Result<()> {
        let _busy = self.agent_lock().await?;
        anyhow::ensure!(self.inspect_page().await? == *target, "page changed; approval expired");
        Ok(())
    }
    pub async fn open_approved(&self, url: String, source: Target) -> Result<PageView> {
        let _busy = self.agent_lock().await?;
        anyhow::ensure!(self.inspect_page().await? == source, "tab changed; approval expired");
        let _scope = self.scope([url.as_str()], Some(&url), false)?;
        self.act_locked(Action::Navigate { url: url.clone() }).await
    }
    pub async fn perform(&self, action: Action, r: Option<u32>, target: Target) -> Result<PageView> {
        let _busy = self.agent_lock().await?;
        let mut current = if let Some(id) = target.blocker {
            let reference = r.context("blocker action required")?;
            anyhow::ensure!(
                matches!(action,Action::Click{r#ref} if r#ref==reference),
                "blocker click required"
            );
            self.inspect_blocker(id, reference).await?
        } else {
            if matches!(action, Action::Click { .. } | Action::Select { .. }) && target.node.is_some() {
                self.wait_loading(&target).await?;
            }
            self.inspect_control(r, target.focused, target.edit, target.select.as_deref()).await?
        };
        current.clear = target.clear;
        anyhow::ensure!(current == target, "page changed; approval expired");
        self.check_clear(&target).await?;
        let destination = target.destination().filter(|_| {
            matches!(
                action,
                Action::Click { .. }
                    | Action::Select { .. }
                    | Action::Type { submit: true, .. }
                    | Action::Press { .. }
            )
        });
        let post = target.details["method"].as_str().is_some_and(|m| m.eq_ignore_ascii_case("post"));
        let _scope = self.scope(std::iter::once(target.url()).chain(destination), destination, post)?;
        match action {
            Action::Click { .. } => {
                self.activate(&target).await?;
                self.record_action("click");
                self.result().await
            }
            Action::Select { value, .. } => {
                anyhow::ensure!(target.select.as_ref() == Some(&value), "option approval required");
                self.activate(&target).await?;
                self.record_action("select");
                self.result().await
            }
            Action::Type { text, submit, r#ref } => {
                anyhow::ensure!(r == Some(r#ref), "field reference changed");
                self.verification.lock().unwrap().take();
                self.type_plain(r#ref, &target, &text, submit).await?;
                self.settle().await;
                self.record_action("type");
                self.result().await
            }
            Action::Press { .. } if !target.focused => bail!("keyboard approval required"),
            Action::Navigate { .. } => bail!("navigation approval required"),
            _ => self.act_locked(action).await,
        }
    }
    /// Click the inspected control, or choose the inspected option, only if
    /// nothing about it changed.
    pub(super) async fn activate(&self, target: &Target) -> Result<()> {
        self.verification.lock().unwrap().take();
        let remote = self.isolated(target.node).await?;
        let args = json!({"url":target.url,"click":target.details,"select":target.select,
            "clear":target.clear,"binding":target.binding(),"blocker":target.blocker.map(|id|id.simple().to_string())});
        let outcome = remote.invoke(INSPECT, args).await?;
        if outcome == "obscured" {
            return Err(Obscured.into());
        }
        anyhow::ensure!(outcome == true, "target changed, disabled or obscured");
        self.settle().await;
        Ok(())
    }
    async fn check_clear(&self, target: &Target) -> Result<()> {
        if target.clear && self.blockers_locked().await?.iter().any(|b| b.blocking) {
            return Err(Obscured.into());
        }
        Ok(())
    }
    pub(super) async fn type_plain(
        &self,
        reference: u32,
        target: &Target,
        text: &str,
        submit: bool,
    ) -> Result<()> {
        anyhow::ensure!(target.edit && target.plain_input(), "plain field required");
        self.focus(target.node.context("field required")?, "plain", Some(target.url())).await?;
        self.check_focus(reference, target).await?;
        self.shared.cdp.call("Input.insertText", json!({"text":text})).await?;
        if submit {
            self.check_focus(reference, target).await?;
            self.key("Enter").await?;
        }
        Ok(())
    }
    async fn check_focus(&self, reference: u32, target: &Target) -> Result<()> {
        let mut current = self.inspect_control(Some(reference), true, target.edit, None).await?;
        current.focused = false;
        current.clear = target.clear;
        self.check_clear(target).await?;
        anyhow::ensure!(current == *target, "keyboard target changed; verify outcome");
        Ok(())
    }
    pub async fn visual(&self, target: Target) -> Result<Screenshot> {
        let _busy = self.agent_lock().await?;
        anyhow::ensure!(
            self.inspect(None).await? == target
                && target.generation == 0
                && self.secrets.lock().unwrap().is_empty(),
            "protected session"
        );
        anyhow::ensure!(self.isolated(None).await?.invoke(r#"return ![...document.querySelectorAll('*')].some(e=>e.shadowRoot||e.matches('iframe,canvas,video,textarea,[contenteditable],input[type=password],[autocomplete~=one-time-code],[data-unum-filled]')||(e.matches('input')&&e.value))"#,Value::Null).await?==true,"protected content");
        let shot = self.capture(65).await?;
        anyhow::ensure!(self.inspect(None).await? == target, "page changed");
        Ok(shot)
    }
    async fn transfer_stream(&self, target: &Target, download: bool) -> Result<Remote> {
        anyhow::ensure!(target.details["frameUrl"].is_null(), "transfers require the main document");
        let mut remote = self.isolated(target.node).await?;
        let args = json!({"url":target.url,"href":target.details["href"],"download":download,"max":MAX_FILE_BYTES,"chunk":CHUNK});
        let params = json!({
            "objectId":remote.id,"objectGroup":remote.group,"functionDeclaration":include_str!("transfer.js"),
            "arguments":[{"value":args}],"awaitPromise":true
        });
        let result = remote
            .cdp
            .call("Runtime.callFunctionOn", params)
            .await
            .map_err(|_| anyhow!("transfer failed"))?;
        remote.id = result
            .pointer("/result/objectId")
            .and_then(Value::as_str)
            .context("transfer unavailable or too large")?
            .to_owned();
        Ok(remote)
    }
    pub async fn upload(&self, r: u32, target: Target, name: &str, mime: &str, bytes: &[u8]) -> Result<()> {
        let _busy = self.agent_lock().await?;
        anyhow::ensure!(
            bytes.len() <= MAX_FILE_BYTES && self.inspect(Some(r)).await? == target,
            "page changed or upload too large"
        );
        tokio::time::timeout(Duration::from_secs(90), async {
            let stream = self.transfer_stream(&target, false).await?;
            for chunk in bytes.chunks(CHUNK) {
                anyhow::ensure!(
                    stream.invoke("return this.write(args[0])", json!(STANDARD.encode(chunk))).await? == true,
                    "upload failed"
                );
            }
            self.mark_private().await?;
            anyhow::ensure!(self.inspect(Some(r)).await? == target, "file input changed");
            anyhow::ensure!(
                stream
                    .invoke(
                        "return this.finish(args[0])",
                        json!({"name":name,"mime":mime,"size":bytes.len(),"action":target.details["action"]})
                    )
                    .await?
                    == true,
                "file input unavailable"
            );
            Ok(())
        })
        .await
        .map_err(|_| anyhow!("upload timed out; verify outcome"))?
    }
    async fn cookie_values(&self, url: &str) -> Result<Vec<String>> {
        let response = self
            .shared
            .cdp
            .call("Network.getCookies", json!({"urls":[url]}))
            .await
            .map_err(|_| anyhow!("download protection unavailable"))?;
        response["cookies"]
            .as_array()
            .context("missing browser state")?
            .iter()
            .map(|c| Ok(c["value"].as_str().context("invalid cookie")?.to_owned()))
            .collect()
    }
    pub async fn download(&self, r: u32, target: Target) -> Result<Vec<u8>> {
        let _busy = self.agent_lock().await?;
        let url = target.download_url()?;
        tokio::time::timeout(Duration::from_secs(90), async {
            let mut private = self.cookie_values(url).await?;
            anyhow::ensure!(self.inspect(Some(r)).await? == target, "page changed or stale link");
            let stream = self.transfer_stream(&target, true).await?;
            let mut bytes = Vec::new();
            loop {
                let value = stream.invoke("return this.read()", Value::Null).await?;
                if value == false {
                    break;
                }
                let encoded = value.as_str().context("download failed or too large")?;
                anyhow::ensure!(
                    !encoded.is_empty() && encoded.len() <= CHUNK.div_ceil(3) * 4,
                    "invalid download chunk"
                );
                let chunk = STANDARD.decode(encoded)?;
                anyhow::ensure!(
                    chunk.len() <= CHUNK && chunk.len() <= MAX_FILE_BYTES - bytes.len(),
                    "download too large"
                );
                // Cap Vec growth too: doubling 192 KiB chunks would allocate 48 MiB.
                if bytes.len() + chunk.len() > bytes.capacity() {
                    let capacity = (bytes.capacity() * 2).clamp(CHUNK, MAX_FILE_BYTES);
                    bytes.try_reserve_exact(capacity - bytes.len()).context("download allocation failed")?;
                }
                bytes.extend_from_slice(&chunk);
            }
            private.extend(self.cookie_values(url).await?);
            private.extend(self.secrets.lock().unwrap().iter().cloned());
            reject_echo(&private, &bytes)?;
            anyhow::ensure!(self.inspect(Some(r)).await? == target, "page changed during download");
            Ok(bytes)
        })
        .await
        .map_err(|_| anyhow!("download timed out"))?
    }
}
const CHUNK: usize = 192 * 1024;
fn reject_echo(private: &[String], bytes: &[u8]) -> Result<()> {
    let patterns = private.iter().filter(|s| !s.is_empty());
    anyhow::ensure!(
        patterns.clone().map(|s| s.len()).sum::<usize>() <= 1024 * 1024,
        "too much private state"
    );
    let matcher = aho_corasick::AhoCorasick::builder()
        .kind(Some(aho_corasick::AhoCorasickKind::ContiguousNFA))
        .build(patterns)
        .map_err(|_| anyhow!("download protection unavailable"))?;
    anyhow::ensure!(!matcher.is_match(bytes), "protected download");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn approvals_are_scoped_and_revoked() {
        let docs = StdMutex::new(Documents::default());
        let scope = Scope(&docs);
        let url = "https://example.org/%63heckout";
        let mut state = docs.lock().unwrap();
        state.origins.insert("https://example.org".into());
        assert!(state.permits("https://example.org/read"));
        assert!(state.permits(url));
        assert!(state.request(&json!({"request":{"method":"GET"}}), "https://example.org/pay").is_some());
        let post = json!({"request":{"method":"POST"}});
        let dest = "https://example.org/post";
        assert!(state.request(&post, dest).is_none());
        state.execution = Some(dest.to_owned());
        assert!(state.request(&post, dest).is_none());
        state.post = true;
        assert!(state.request(&post, "https://example.org/other").is_none());
        assert!(state.request(&post, dest).is_some());
        assert!(state.request(&post, dest).is_none());
        assert!(
            state.request(&json!({"redirectedRequestId":"old","request":{"method":"POST"}}), url).is_none()
        );
        for other in [
            "https://example.org:444/",
            "https://user@example.org/",
            "blob:https://example.org/file",
            "https://other.example.org/",
            "http://example.org/",
        ] {
            assert!(!state.permits(other));
        }
        drop(state);
        drop(scope);
        assert!(!docs.lock().unwrap().permits(url));
    }
    #[test]
    fn approved_origins_are_not_redirect_grants() {
        let source = "https://a.example";
        let dest = "https://b.example";
        let url = "https://b.example/go";
        let mut docs = Documents {
            origins: HashSet::from([source.into(), dest.into()]),
            current: Some(source.into()),
            execution: Some(url.into()),
            ..Default::default()
        };
        let get = json!({"request":{"method":"GET"}});
        let redirect = json!({"redirectedRequestId":"old","request":{"method":"GET"}});
        assert!(docs.request(&redirect, url).is_none());
        assert!(docs.request(&get, "https://b.example/other").is_none());
        assert!(docs.request(&get, url).is_some());
        assert!(docs.request(&redirect, "https://b.example/pay").is_some());
        assert!(docs.request(&redirect, "https://a.example/return").is_none());
    }

    #[test]
    fn no_literal_echo_across_chunks() -> Result<()> {
        let mut file = vec![b'x'; CHUNK - 2];
        file.extend_from_slice(b"example-secret");
        reject_echo(&[], &file)?;
        assert!(reject_echo(&["example-secret".into()], &file).is_err());
        Ok(())
    }

    #[tokio::test]
    #[ignore = "requires dedicated Chrome TEST_CDP"]
    async fn chromium_operations() -> Result<()> {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let base = format!("http://{}", listener.local_addr()?);
        let hits = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let blocked = hits.clone();
        tokio::spawn(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                let counter = blocked.clone();
                tokio::spawn(async move {
                    let mut buf = [0; 8192];
                    let mut n = 0;
                    while n < buf.len() && !buf[..n].windows(4).any(|w| w == b"\r\n\r\n") {
                        let Ok(len) = stream.read(&mut buf[n..]).await else { return };
                        if len == 0 {
                            return;
                        }
                        n += len;
                    }
                    let request = String::from_utf8_lossy(&buf[..n]);
                    let path = request.split_whitespace().nth(1).unwrap_or_default();
                    let mut headers = "200 OK\r\nContent-Type: application/octet-stream".to_owned();
                    let body = match path {
                        "/" => {
                            headers="200 OK\r\nContent-Type: text/html\r\nSet-Cookie: sid=synthetic-session; Path=/; HttpOnly".into();
                            br#"<a download href='/large'>Report</a><input type=file><form action='/save'><button name=method>Save</button><input type=text></form><a href='/doc' target='_blank'>Popup</a><script>window.fetch=()=>{throw Error()}; window.atob=()=>{throw Error()};</script>"#.to_vec()
                        }
                        "/large"
                            if request.contains("sid=synthetic-session")
                                && !request.to_lowercase().contains("referer:") =>
                        {
                            vec![42; MAX_FILE_BYTES]
                        }
                        "/over" => vec![42; MAX_FILE_BYTES + 1],
                        "/declared" => {
                            headers.push_str(&format!("\r\nContent-Length: {}", MAX_FILE_BYTES + 1));
                            vec![]
                        }
                        "/echo" => b"body synthetic-session".to_vec(),
                        "/redirect" => {
                            headers = "302 Found\r\nLocation: /checkout".into();
                            vec![]
                        }
                        "/save" if request.starts_with("POST ") => {
                            headers = "200 OK\r\nContent-Type: text/html".into();
                            b"<body>Saved</body>".to_vec()
                        }
                        "/checkout" => {
                            headers = "200 OK\r\nContent-Type: text/html".into();
                            b"<body>Same origin</body>".to_vec()
                        }
                        "/cross" => {
                            headers = format!(
                                "302 Found\r\nLocation: http://localhost:{}/private?token=synthetic",
                                stream.local_addr().unwrap().port()
                            );
                            vec![]
                        }
                        "/private?token=synthetic" => {
                            counter.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                            vec![]
                        }
                        _ => {
                            headers = "403 Forbidden".into();
                            vec![]
                        }
                    };
                    let _ = stream
                        .write_all(format!("HTTP/1.1 {headers}\r\nConnection: close\r\n\r\n").as_bytes())
                        .await;
                    let _ = stream.write_all(&body).await;
                });
            }
        });
        let dir = tempfile::tempdir()?;
        let (_, vault) = vault::Vault::open(dir.path().into(), None, None).await?;
        let vault = vault.profile(uuid::Uuid::from_u128(1));
        let s = Session::open(Arc::new(Services::new(std::env::var("TEST_CDP")?, vault))).await?;
        let blank = s.target(None).await?;
        assert_eq!(blank.url(), "about:blank");
        let view = s.open_approved(format!("{base}/"), blank).await?;
        let link = view.elements[0].r#ref;
        let file = view.elements[1].r#ref;
        let button = view.elements.iter().find(|e| e.name == "Save").context("save button")?.r#ref;
        let popup = view.elements.iter().find(|e| e.name == "Popup").context("popup link")?.r#ref;
        s.mark_private().await?;
        let bytes = s.download(link, s.target(Some(link)).await?).await.context("authenticated download")?;
        assert_eq!(bytes.len(), MAX_FILE_BYTES);
        assert!(bytes.iter().all(|b| *b == 42));
        s.upload(file, s.target(Some(file)).await?, "data.bin", "application/octet-stream", &bytes).await?;
        assert_eq!(s.shared.cdp.eval("document.querySelector('input').files[0].size").await?, MAX_FILE_BYTES);
        let mut oversized = bytes;
        oversized.push(0);
        assert!(
            s.upload(
                file,
                s.target(Some(file)).await?,
                "oversize.bin",
                "application/octet-stream",
                &oversized
            )
            .await
            .is_err()
        );
        drop(oversized);
        let cd = &s.shared.cdp;
        let stale = s.target(Some(link)).await?;
        for path in ["/over", "/declared", "/echo", "/redirect", "/denied", "https://other.invalid/file"] {
            cd.eval(&format!("document.querySelector('a').href='{path}';true")).await?;
            assert!(s.download(link, s.target(Some(link)).await?).await.is_err(), "{path}");
        }
        assert!(s.download(link, stale).await.is_err());
        let old = s.target(Some(button)).await?;
        cd.eval("document.querySelector('input[type=text]').value='changed';true").await?;
        assert!(s.perform(Action::Click { r#ref: button }, Some(button), old).await.is_err());
        let old = s.target(Some(button)).await?;
        cd.eval("document.querySelector('button').formAction='/checkout';true").await?;
        assert!(s.perform(Action::Click { r#ref: button }, Some(button), old).await.is_err());
        cd.eval("document.querySelector('button').focus();true").await?;
        let key = s.keyboard_target().await?;
        cd.eval("document.querySelector('input[type=text]').focus();true").await?;
        assert!(s.perform(Action::Press { key: "Enter".into() }, None, key).await.is_err());
        let field = view.elements.iter().find(|e| e.role == "textbox").context("text field")?.r#ref;
        s.perform(
            Action::Type { r#ref: field, text: "plain".into(), submit: false },
            Some(field),
            s.edit_target(field).await?,
        )
        .await?;
        assert_eq!(cd.eval("document.querySelector('input[type=text]').value").await?, "plain");
        cd.eval("document.querySelector('input[type=text]').oninput=()=>document.querySelector('button').focus();true").await?;
        assert!(
            s.perform(
                Action::Type { r#ref: field, text: "test".into(), submit: true },
                Some(field),
                s.edit_target(field).await?
            )
            .await
            .is_err()
        );
        assert_eq!(cd.eval("document.querySelector('input[type=text]').value").await?, "test");
        s.perform(Action::Click { r#ref: popup }, Some(popup), s.target(Some(popup)).await?).await?;
        assert_eq!(s.popup().await?, format!("{base}/doc"));
        assert!(s.popup().await.is_err());
        cd.eval("document.querySelector('button').removeAttribute('formaction');document.querySelector('form').method='post';true").await?;
        let result =
            s.perform(Action::Click { r#ref: button }, Some(button), s.target(Some(button)).await?).await?;
        assert!(result.text.contains("Saved"));
        let view = s.open_approved(format!("{base}/redirect"), s.target(None).await?).await?;
        assert!(view.text.contains("Same origin"));
        assert_eq!(s.blocked_origin(), None);
        assert!(s.open_approved(format!("{base}/cross"), s.target(None).await?).await.is_err());
        assert_eq!(s.blocked_origin(), Some(base.replace("127.0.0.1", "localhost")));
        assert_eq!(hits.load(std::sync::atomic::Ordering::Relaxed), 0);
        s.discard().await;
        Ok(())
    }
}
