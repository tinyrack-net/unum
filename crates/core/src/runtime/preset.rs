use super::*;
use BrowserStep as Step;

pub(super) fn validate(g: &BrowserGrant) -> Result<()> {
    let url = reqwest::Url::parse(&g.url)?;
    ensure!(
        url.domain().is_some()
            && url.port().is_none()
            && url.query().is_none()
            && !url.path().contains("//")
            && in_scope(&Grant { url: g.url.clone(), credential: None }, &url),
        "invalid browser scope: use HTTPS domain and path only"
    );
    ensure!(g.origins.len() + g.cdn.len() <= 8 && g.post.len() <= 8, "too many browser grants");
    for raw in g.origins.iter().chain(&g.cdn) {
        let u = reqwest::Url::parse(raw)?;
        ensure!(
            u.origin() != url.origin()
                && raw == &u.origin().ascii_serialization()
                && u.domain().is_some()
                && u.scheme() == "https"
                && u.port().is_none(),
            "use bare HTTPS origins without trailing slash"
        );
    }
    let endpoint = |dest: &str| -> Result<()> {
        let u = reqwest::Url::parse(dest)?;
        ensure!(
            g.interact
                && u.query().is_none()
                && in_scope(&Grant { url: g.url.clone(), credential: None }, &u),
            "invalid POST grant"
        );
        Ok(())
    };
    for raw in &g.post {
        endpoint(raw)?;
    }
    if let Some(login) = &g.login {
        endpoint(&login.url)?;
        ensure!(
            login.username != login.password
                && !login.username.is_empty()
                && !login.password.is_empty()
                && login.verification.is_some() == login.code.is_some(),
            "invalid login field names"
        );
        if let Some(v) = &login.verification {
            endpoint(v)?;
        }
    }
    Ok(())
}

async fn sign_in(turn: &Turn<'_>, page: &crate::browser::Preset, g: &BrowserGrant) -> Result<Value> {
    let login = g.login.as_ref().context("no account delegated")?;
    let origin = reqwest::Url::parse(&login.url)?.origin().ascii_serialization();
    let account = turn
        .vault
        .list()
        .await?
        .into_iter()
        .find(|a| {
            a.id == login.account && a.origin == origin && a.kind == agent_proto::vault::SecretKind::Login
        })
        .context("login not available for this origin")?;
    approve(turn,"browser_login",json!({"account":account.name,"id":account.id,"destination":login.url,"verification":login.verification})).await?;
    allowed(turn, "browser_login").await?;
    let response = page.transfer(&Step::Login, None).await?;
    if let Some(pk) = response.get("verification") {
        let public_key = serde_json::from_value(pk.clone())?;
        let target = login.verification.as_ref().context("missing verification grant")?;
        let request = RequestKind::Verification {
            origin,
            purpose: format!("Verify {} at {target} for this mini-app only", account.name),
            public_key,
            method: None,
            retry: false,
        };
        let answer = tokio::time::timeout(std::time::Duration::from_secs(175), turn.conv.ask(request))
            .await
            .map_err(|_| {
                turn.conv.cancel_requests();
                anyhow::anyhow!("verification expired")
            })?;
        let Some(Answer::Verification(code)) = answer else { bail!("verification cancelled") };
        allowed(turn, "browser_login").await?;
        return page.transfer(&Step::Verify, Some(STANDARD.encode(code))).await;
    }
    Ok(response)
}

pub(super) struct Run {
    pages: BTreeMap<u8, crate::browser::Preset>,
    pub(super) downloads: BTreeMap<String, String>,
    replay: Option<Vec<Value>>,
    size: usize,
    step: usize,
    pub(super) trace: Vec<Value>,
}
impl Run {
    pub(super) fn new(record: bool) -> Self {
        Self {
            pages: Default::default(),
            downloads: Default::default(),
            replay: record.then(Vec::new),
            size: 0,
            step: 0,
            trace: vec![],
        }
    }
    pub(super) fn finish(self) -> Option<Vec<Value>> {
        self.replay
    }
    pub(super) async fn step(
        &mut self,
        turn: &Turn<'_>,
        script: &Script,
        tab: u8,
        step: &Step,
        sensitive: bool,
    ) -> Result<Value> {
        // Only the enum discriminant, not the guest-supplied selector, URL, value or result.
        let op = serde_json::to_value(step)?["op"].clone();
        let started = std::time::Instant::now();
        let result = self.execute(turn, script, tab, step, sensitive).await;
        self.trace.push(json!({"op":op,"tab":tab,"ms":started.elapsed().as_millis(),"ok":result.is_ok()}));
        result
    }
    async fn execute(
        &mut self,
        turn: &Turn<'_>,
        script: &Script,
        tab: u8,
        step: &Step,
        sensitive: bool,
    ) -> Result<Value> {
        self.step += 1;
        let g = script.browser.as_ref().context("missing browser grant")?;
        ensure!(tab < 4, "at most four tabs");
        if self.replay.is_some() {
            ensure!(
                !matches!(
                    step,
                    Step::Login
                        | Step::Verify
                        | Step::Submit { .. }
                        | Step::Upload { .. }
                        | Step::Download { .. }
                        | Step::Screenshot
                        | Step::Fill { .. }
                        | Step::Select { .. }
                        | Step::Help { .. }
                ),
                "recording excludes screenshots, handoff and form input"
            );
        }
        let tool = match step {
            Step::Login => "browser_login",
            Step::Verify => bail!("verification is host-only"),
            Step::Submit { .. } => "browser_submit",
            Step::Download { .. } => "browser_download",
            Step::Upload { .. } => "browser_upload",
            Step::Help { .. } => "browser_request_help",
            Step::Open { .. } | Step::Goto { .. } | Step::Reload => "browser_open",
            Step::Click { .. } => "browser_click",
            Step::Fill { .. } | Step::Select { .. } => "browser_type",
            Step::Press { .. } => "browser_press",
            Step::Scroll { .. } => "browser_scroll",
            Step::Back => "browser_back",
            Step::Close => "browser_close",
            Step::Screenshot => "browser_screenshot",
            Step::Read { .. }
            | Step::Exists { .. }
            | Step::Extract { .. }
            | Step::Wait { .. }
            | Step::WaitUrl { .. }
            | Step::Snapshot => "browser_snapshot",
        };
        let decision = allowed(turn, tool).await?;
        let page = || self.pages.get(&tab).context("open a page first");
        if matches!(step, Step::Login) {
            return sign_in(turn, page()?, g).await;
        }
        if let Step::Upload { url, .. } | Step::Submit { url, .. } = step {
            ensure!(g.post.contains(url), "POST destination not approved");
        }
        if let Step::Upload { name, field, .. } = step {
            ensure!(script.read.contains(name) && !field.is_empty(), "missing upload grant");
            allowed(turn, "files_read").await?;
            let bytes = turn.runtime.read("files", name).await?;
            ensure!(bytes.len() <= 512 * 1024, "upload too large");
            approve(
                turn,
                tool,
                json!({"request":step,"bytes":bytes.len(),"account":g.login.as_ref().map(|l|l.account)}),
            )
            .await?;
            return page()?.transfer(step, Some(STANDARD.encode(bytes))).await;
        }
        if let Step::Submit { .. } = step {
            ensure!(serde_json::to_vec(step)?.len() <= 16384, "form too large");
            approve(turn, tool, json!({"request":step,"account":g.login.as_ref().map(|l|l.account)})).await?;
            return page()?.transfer(step, None).await;
        }
        if let Step::Download { url, name } = step {
            ensure!(
                script.write.contains(name)
                    && in_scope(&Grant { url: g.url.clone(), credential: None }, &reqwest::Url::parse(url)?),
                "missing download grant"
            );
            allowed(turn, "files_write").await?;
            approve(turn, tool, json!({"request":step,"account":g.login.as_ref().map(|l|l.account)})).await?;
            let data = page()?.transfer(step, None).await?;
            let body = data.as_str().context("missing download")?;
            let bytes = STANDARD.decode(body)?.len();
            ensure!(bytes <= 1024 * 1024, "download too large");
            self.downloads.insert(name.clone(), body.into());
            return Ok(json!({"bytes":bytes}));
        }
        let interaction = matches!(
            step,
            Step::Click { .. }
                | Step::Fill { .. }
                | Step::Select { .. }
                | Step::Press { .. }
                | Step::Help { .. }
                | Step::Scroll { .. }
        );
        ensure!(!interaction || g.interact, "missing browser interaction grant");
        let encoded = serde_json::to_value(step)?;
        ensure!(serde_json::to_vec(step)?.len() <= 16384, "browser command too large");
        if let Step::Open { url } | Step::Goto { url } | Step::WaitUrl { url } = step {
            ensure!(
                std::iter::once(g.url.clone())
                    .chain(g.origins.iter().map(|o| format!("{o}/")))
                    .any(|base| reqwest::Url::parse(url)
                        .is_ok_and(|u| in_scope(&Grant { url: base, credential: None }, &u))),
                "outside approved browser scope"
            );
        }
        let sends =
            matches!(step, Step::Open { .. } | Step::Goto { .. } | Step::Fill { .. } | Step::Select { .. });
        // Interaction is already scoped by the browser grant. Keep the
        // independent approval for transmitting potentially sensitive data.
        if decision == Decision::Ask || (sensitive && sends) {
            approve(turn, tool, json!({"scope":g,"step":step})).await?;
        }
        if matches!(step, Step::Open { .. }) {
            ensure!(!self.pages.contains_key(&tab), "close existing page first");
            self.pages.insert(tab, turn.browsers.preset(g).await?);
        }
        let page = self.pages.get(&tab).context("open a page first")?;
        let value = if let Step::Help { reason, resume } = step {
            page.help(turn.conv, reason, resume).await?
        } else if matches!(step, Step::Close) {
            self.pages.remove(&tab);
            Value::Null
        } else {
            page.step(step)
                .await
                .map_err(|e| anyhow::anyhow!("browser step {} ({}): {e}", self.step, encoded["op"]))?
        };
        if let Some(tape) = &mut self.replay {
            let mut item = json!({"step":encoded,"value":value});
            if tab != 0 {
                item["tab"] = json!(tab);
            }
            self.size += serde_json::to_vec(&item)?.len();
            ensure!(self.size <= 256 * 1024, "browser recording too large");
            tape.push(item);
        }
        Ok(value)
    }
}
