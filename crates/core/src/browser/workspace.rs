use super::*;
use crate::policy::{Decision, Policy};
use unum_proto::browser::{BrowserTab, ProfileLogin, Profiles};

#[derive(Clone, Hash, PartialEq, Eq)]
pub(super) struct Slot(pub Uuid, pub Uuid, pub String, pub String);
fn valid(name: &str) -> bool {
    !name.is_empty()
        && name.chars().count() <= 32
        && name.chars().all(|c| c.is_alphanumeric() || matches!(c, '-' | '_'))
}
impl Browsers {
    // Registered for reset, deletion and suspend, but deliberately not indexed
    // by a conversation slot. Only the creating socket holds a strong handle.
    pub(crate) async fn direct(&self, profile: String) -> Result<Arc<Session>> {
        let _guard = self.barrier.lock().await;
        let selected = self.select(&json!({"profile":profile})).await?;
        let services = selected.services().context("browser disabled")?;
        {
            let mut sessions = self.sessions.lock().unwrap();
            anyhow::ensure!(!sessions.suspended.contains(&self.owner), "account disabled");
            sessions.direct.retain(|(_, s)| s.strong_count() != 0);
            anyhow::ensure!(
                sessions.direct.iter().filter(|(o, _)| *o == self.owner).count() < 4,
                "too many viewers"
            );
            sessions.opening = Some(self.owner);
        }
        let opened = tokio::time::timeout(Duration::from_secs(20), Session::open(Arc::new(services))).await;
        let mut sessions = self.sessions.lock().unwrap();
        let valid = sessions.opening.take() == Some(self.owner);
        let session = Arc::new(opened??);
        if !valid {
            tokio::spawn(async move { session.discard().await });
            bail!("account disabled");
        }
        sessions.live.push((self.owner, profile, Arc::downgrade(&session)));
        sessions.direct.push((self.owner, Arc::downgrade(&session)));
        Ok(session)
    }
    pub(super) fn key(&self, conv: Uuid) -> Slot {
        Slot(self.owner, conv, self.profile.clone(), self.tab.clone())
    }
    pub(crate) async fn select(&self, args: &Value) -> Result<Self> {
        let get = |field: &str, default: &str| -> Result<String> {
            let value = match args.get(field) {
                None => default,
                Some(v) => v.as_str().context("expected name")?,
            };
            anyhow::ensure!(valid(value), "invalid name");
            Ok(value.to_owned())
        };
        let profile = get("profile", "default")?;
        let tab = get("tab", "main")?;
        anyhow::ensure!(
            profile == "default" || self.vault.profiles().await?.contains_key(&profile),
            "unknown browser profile"
        );
        Ok(Self { profile, tab, ..self.clone() })
    }
    pub(crate) async fn profiles(&self, add: Option<String>) -> Result<Profiles> {
        let _guard = self.barrier.lock().await;
        let mut map = self.vault.profiles().await?;
        if let Some(name) = add {
            anyhow::ensure!(
                valid(&name) && map.len() < 32 && !map.contains_key(&name),
                "invalid or duplicate browser profile"
            );
            map.insert(name, vec![]);
            self.vault.save_profiles(&map).await?;
        }
        Ok(Profiles { names: map.into_keys().collect(), ..Default::default() })
    }
    pub(crate) async fn profile_settings(&self, vault: &Vault) -> Result<Profiles> {
        let map = self.vault.profiles().await?;
        let mut profiles = Profiles { names: map.keys().cloned().collect(), ..Default::default() };
        if map.values().any(|ids| !ids.is_empty()) {
            let logins = vault.list().await?;
            for (name, ids) in map {
                let linked = logins
                    .iter()
                    .filter(|s| s.kind == SecretKind::Login && ids.contains(&s.id))
                    .map(|s| ProfileLogin { id: s.id, name: s.name.clone(), origin: s.origin.clone() })
                    .collect();
                profiles.logins.insert(name, linked);
            }
        }
        Ok(profiles)
    }
    pub(crate) async fn rename_profile(&self, old: &str, new: &str) -> Result<bool, ::vault::ApiError> {
        let _guard = self.barrier.lock().await;
        // Include detached sessions still saving on close and block new opens through commit.
        if self.sessions.lock().unwrap().live.iter().any(|(owner, name, session)| {
            *owner == self.owner && (name == old || name == new) && session.strong_count() != 0
        }) {
            return Ok(false);
        }
        self.vault.rename_profile(old, new).await?;
        Ok(true)
    }
    pub(crate) async fn unlink_login(&self, name: &str, id: Uuid) -> Result<(), ::vault::ApiError> {
        let _guard = self.barrier.lock().await;
        self.vault.unlink_login(name, id).await
    }
    pub(crate) async fn remove_profile(&self, name: String) -> Result<()> {
        let _guard = self.barrier.lock().await;
        anyhow::ensure!(name != "default" && valid(&name), "protected profile");
        self.discard_profile(&name).await;
        self.vault.remove_profile(&name).await?;
        Ok(())
    }
    pub(crate) async fn reset_profile(&self, name: &str, unlink: bool) -> Result<(), ::vault::ApiError> {
        let _guard = self.barrier.lock().await;
        self.discard_profile(name).await;
        self.vault.reset_profile(name, unlink).await
    }
    async fn discard_profile(&self, name: &str) {
        // Include detached writers; never let an old context repopulate a reused name.
        let live: Vec<_> = {
            let mut state = self.sessions.lock().unwrap();
            let sessions = state
                .live
                .iter()
                .filter(|(owner, profile, _)| *owner == self.owner && profile == name)
                .filter_map(|(_, _, w)| w.upgrade())
                .collect();
            state.active.retain(|k, _| k.0 != self.owner || k.2 != name);
            sessions
        };
        futures::future::join_all(live.iter().map(|s| s.discard())).await;
    }
    fn sessions_for(&self, conv: Uuid) -> Vec<(Slot, Arc<Session>)> {
        self.sessions
            .lock()
            .unwrap()
            .active
            .iter()
            .filter(|(k, s)| k.0 == self.owner && k.1 == conv && !s.disconnected())
            .map(|(k, s)| (k.clone(), s.clone()))
            .collect()
    }
    pub(crate) fn by_id(&self, conv: Uuid, id: Uuid) -> Result<Arc<Session>> {
        self.sessions_for(conv)
            .into_iter()
            .find(|(_, s)| s.id == id)
            .map(|(_, s)| s)
            .context("browser closed")
    }
    pub(crate) async fn controller(&self, conv: &Conversation, request: Uuid) -> Result<Arc<Session>> {
        let key = conv.browser_key(request).context("request ended")?;
        for (_, s) in self.sessions_for(conv.id) {
            if s.control_key().await == Some(key) {
                return Ok(s);
            }
        }
        bail!("browser closed")
    }
    pub(crate) async fn tabs(&self, conv: Uuid) -> Vec<BrowserTab> {
        let mut tabs = vec![];
        for (k, s) in self.sessions_for(conv) {
            let manual = s.control_key().await.is_some();
            let origin = if manual { String::new() } else { s.origin().await.unwrap_or_default() };
            let activity = s.activity();
            tabs.push(BrowserTab { id: s.id, profile: k.2, tab: k.3, origin, manual, activity });
        }
        tabs.sort_by(|a, b| (&a.profile, &a.tab).cmp(&(&b.profile, &b.tab)));
        tabs
    }
    pub(crate) async fn take(&self, conv: Arc<Conversation>, id: Uuid) -> Result<()> {
        let session = self.by_id(conv.id, id)?;
        let h = session.handoff().await?;
        let this = self.clone();
        tokio::spawn(async move {
            let request = RequestKind::BrowserHelp {
                conversation: conv.id,
                origin: h.origin,
                public_key: h.public_key,
            };
            let pending = conv.ask_for(request, true);
            tokio::pin!(pending);
            let answer = loop {
                let left = HANDOFF_IDLE.saturating_sub(session.idle_for());
                tokio::select! {_ = session.wait_closed()=>return,a=&mut pending=>break a,_=tokio::time::sleep(left)=>if session.idle_for()>=HANDOFF_IDLE{break None}}
            };
            if !matches!(answer, Some(Answer::Done)) {
                this.sessions.lock().unwrap().active.retain(|_, s| s.id != id);
                session.discard().await;
            }
        });
        Ok(())
    }
    pub(super) async fn link(
        &self,
        turn: &Turn<'_>,
        session: &Session,
        secret: Uuid,
        origin: &str,
    ) -> Result<()> {
        let conv = turn.conv;
        let info = turn.vault.info(secret).await?;
        anyhow::ensure!(
            info.kind == SecretKind::Login && info.origin == origin,
            "login does not match this site"
        );
        if self.vault.profiles().await?.get(&self.profile).context("unknown profile")?.contains(&secret) {
            return Ok(());
        }
        confirm(
            turn,
            "browser_link",
            "browser_fill_secret",
            format!(
                "Connect Vault login ‘{}’ to browser profile ‘{}’ for {origin}?",
                info.name, self.profile
            ),
            json!({"profile":self.profile,"origin":origin,"login":info.name}),
        )
        .await?;
        let _guard = self.barrier.lock().await;
        anyhow::ensure!(self.existing(conv.id).await?.id == session.id, "session changed");
        let mut map = self.vault.profiles().await?;
        let links = map.get_mut(&self.profile).context("unknown profile")?;
        if !links.contains(&secret) {
            links.push(secret);
            self.vault.save_profiles(&map).await?;
        }
        Ok(())
    }
}
fn approved_once(answer: Option<Answer>, task: Option<Uuid>, current: Option<Uuid>, stopped: bool) -> bool {
    matches!(answer, Some(Answer::Approved)) && task == current && !stopped
}

/// `key` is the permission that governs this effect; `tool` names the card.
pub(super) async fn confirm(
    turn: &Turn<'_>,
    key: &str,
    tool: &str,
    summary: String,
    arguments: Value,
) -> Result<()> {
    let policy = turn.current_policy().await?;
    if !needs_answer(&policy, key)? {
        return Ok(());
    }
    let conv = turn.conv;
    let task = conv.browser_turn();
    let answer = conv
        .ask(RequestKind::Approval {
            tool: tool.into(),
            summary,
            arguments,
            action: None,
            remember_chat: false,
            remember_service: false,
        })
        .await;
    anyhow::ensure!(
        approved_once(answer, task, conv.browser_turn(), *conv.stop_signal().borrow()),
        "browser action not approved"
    );
    anyhow::ensure!(
        turn.current_policy().await? == policy,
        "Permissions changed during approval; request the tool again"
    );
    Ok(())
}

fn needs_answer(policy: &Policy, key: &str) -> Result<bool> {
    match crate::policy::browser_consent(policy, key) {
        Decision::Auto => Ok(false),
        Decision::Ask => Ok(true),
        Decision::Deny => bail!("the user's policy does not allow {key}"),
    }
}
impl Browsers {
    pub(super) async fn access(&self, turn: &Turn<'_>, url: &str) -> Result<()> {
        let parsed = reqwest::Url::parse(url)?;
        anyhow::ensure!(
            matches!(parsed.scheme(), "http" | "https")
                && parsed.username().is_empty()
                && parsed.password().is_none(),
            "invalid browser URL"
        );
        if !browser_hub::sensitive(url) {
            return Ok(());
        }
        // Checked before an earlier grant, so a new block applies at once.
        if !needs_answer(&turn.current_policy().await?, "browser_site")? {
            return Ok(());
        }
        let conv = turn.conv;
        let origin = parsed.origin().ascii_serialization();
        let task = conv.browser_turn();
        let key = format!("browser-access:{task:?}:{}:{origin}", self.profile);
        if task.is_some() && conv.granted(0, &key) {
            return Ok(());
        }
        confirm(
            turn,
            "browser_site",
            "browser_open",
            format!("Allow sensitive site {origin} for this task?"),
            json!({"origin":origin,"profile":self.profile,"scope":"task"}),
        )
        .await?;
        if task.is_some() && task == conv.browser_turn() {
            conv.grant(0, key);
        }
        Ok(())
    }
    pub(crate) async fn transfer(
        &self,
        turn: &crate::agent::Turn<'_>,
        name: &str,
        args: &Value,
        media: &mut Vec<crate::llm::MediaPart>,
    ) -> Result<String> {
        use base64::{Engine, engine::general_purpose::STANDARD};
        let task = turn.conv.browser_turn();
        let active = || task == turn.conv.browser_turn() && !*turn.conv.stop_signal().borrow();
        let selected = self.select(args).await?;
        let session = selected.existing(turn.conv.id).await?;
        let files = &turn.server.attachments;
        let visual = name == "browser_screenshot";
        let r = if visual { None } else { Some(serde_json::from_value::<u32>(args["ref"].clone())?) };
        let target = session.target(r).await?;
        let origin = target.origin()?;
        selected.access(turn, target.url()).await?;
        if name == "browser_download" {
            selected.access(turn, target.download_url()?).await?;
        }
        let mut details = json!({"origin":origin,"profile":selected.profile,"tab":selected.tab,"control":target.description(),"model":visual,"ref":r,"scope":"once"});
        use unum_proto::client::MAX_FILE_BYTES;
        static TRANSFERS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(2);
        if name == "browser_upload" {
            let file = files.published(serde_json::from_value(args["id"].clone())?).await?;
            anyhow::ensure!(file.size <= MAX_FILE_BYTES as u64, "upload too large");
            details["file"] = json!(file.name);
            details["size"] = json!(file.size);
            details["id"] = json!(file.id);
            confirm(turn, name, name, format!("Upload to {origin}?"), details).await?;
            let _permit = TRANSFERS.acquire().await?;
            let current = files.published(file.id).await?;
            anyhow::ensure!(
                active()
                    && file.size == current.size
                    && file.name == current.name
                    && file.mime == current.mime,
                "file changed or task ended"
            );
            let response = files.stream(&file, &Default::default()).await?;
            anyhow::ensure!(response.status().is_success(), "file unavailable");
            let bytes = axum::body::to_bytes(response.into_body(), MAX_FILE_BYTES).await?;
            anyhow::ensure!(
                active()
                    && bytes.len() as u64 == file.size
                    && selected.existing(turn.conv.id).await?.id == session.id,
                "file or tab changed"
            );
            session.upload(r.context("missing ref")?, target, &file.name, &file.mime, &bytes).await?;
            return Ok("File attached; verify outcome before continuing".into());
        }
        let summary = if visual {
            format!("Share a screenshot from {origin} with the model?")
        } else {
            details["authenticated"] = json!(true);
            details["control"] =
                json!(format!("{} · signed-in browser → Files (agent readable)", target.description()));
            format!("Download from {origin} using this tab’s sign-in and publish to Files?")
        };
        confirm(turn, if visual { "browser_share" } else { name }, name, summary, details).await?;
        let _permit = TRANSFERS.acquire().await?;
        anyhow::ensure!(
            active() && selected.existing(turn.conv.id).await?.id == session.id,
            "task or tab changed"
        );
        let (filename, bytes) = if visual {
            ("browser.jpg", STANDARD.decode(session.visual(target).await?.jpeg_base64)?)
        } else {
            ("download.bin", session.download(r.context("missing ref")?, target).await?)
        };
        anyhow::ensure!(
            active() && selected.existing(turn.conv.id).await?.id == session.id,
            "task or tab changed"
        );
        let file = files.stage(filename, bytes).await?;
        turn.conv.show_attachments(std::slice::from_ref(&file)).await?;
        if visual {
            media.push(crate::llm::MediaPart {
                source: Default::default(),
                attachment: file.id,
                mime: file.mime,
                width: file.metadata.width.context("invalid image")?,
                height: file.metadata.height.context("invalid image")?,
                data: None,
            });
        }
        Ok(format!("Published Files id {}", file.id))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn rename_preserves_site_state_and_unlink_revokes_only_one_grant() -> Result<()> {
        use unum_proto::{
            browser::{BrowserState, FillRequest, SiteState},
            vault::PutSecret,
        };
        let dir = tempfile::tempdir()?;
        let (vault, browser) = Vault::open(dir.path().into(), None, None).await?;
        let browsers = Browsers::new(None, browser.clone(), Duration::ZERO);
        let site = "example.org";
        let origin = "https://example.org";
        let login = PutSecret {
            kind: SecretKind::Login,
            name: "Work".into(),
            origin: origin.into(),
            fields: [("username".into(), "fixture".into())].into(),
        };
        let id = vault.create(&login).await?.id;
        let other = vault.create(&PutSecret { name: "Other".into(), ..login }).await?.id;
        let mut map = browser.profiles().await?;
        map.insert("default".into(), vec![id]);
        map.insert("업무_1".into(), vec![id, other]);
        map.insert("업무A1".into(), vec![]);
        browser.save_profiles(&map).await?;
        let state = SiteState {
            site: site.into(),
            state: BrowserState {
                cookies: vec![json!(1)],
                local_storage: [(origin.into(), [("key".into(), "value".into())].into())].into(),
            },
        };
        for name in map.keys() {
            browser.profile(name).put_state(state.clone()).await?;
        }
        for (old, new) in [
            ("default", "New"),
            ("업무_1", "default"),
            ("업무_1", "업무A1"),
            ("업무_1", "bad:name"),
            ("Missing", "New"),
        ] {
            assert!(browsers.rename_profile(old, new).await.is_err());
        }
        assert_eq!(browser.profiles().await?, map);
        assert!(browsers.rename_profile("업무_1", "New").await?);
        assert!(browser.profile("업무_1").get_state(site).await?.cookies.is_empty());
        for name in ["default", "업무A1", "New"] {
            assert_eq!(browser.profile(name).get_state(site).await?.cookies, state.state.cookies);
        }
        let new = browser.profile("New");
        let fill = || FillRequest { secret: id, origin: origin.into() };
        new.fill(fill()).await?;
        assert_eq!(browsers.profile_settings(&vault).await?.logins["New"].len(), 2);
        browsers.unlink_login("New", id).await?;
        assert!(browsers.unlink_login("New", id).await.is_err());
        assert!(new.fill(fill()).await.is_err());
        assert_eq!(browser.profiles().await?["New"], vec![other]);
        assert_eq!(new.get_state(site).await?.local_storage, state.state.local_storage);
        browser.profile("default").fill(fill()).await?;
        browsers.unlink_login("default", id).await?;
        assert!(browser.profile("default").fill(fill()).await.is_err());
        assert_eq!(vault.info(id).await?.name, "Work");
        Ok(())
    }
    #[test]
    fn only_explicit_approval_for_this_pending_operation() {
        let task = Some(Uuid::new_v4());
        assert!(approved_once(Some(Answer::Approved), task, task, false));
        for answer in [
            None,
            Some(Answer::Denied),
            Some(Answer::Dismissed),
            Some(Answer::ApprovedChat),
            Some(Answer::ApprovedService),
            Some(Answer::ApprovedCapsule),
        ] {
            assert!(!approved_once(answer, task, task, false));
        }
        assert!(!approved_once(Some(Answer::Approved), task, None, false));
        assert!(!approved_once(Some(Answer::Approved), task, Some(Uuid::new_v4()), false));
        assert!(!approved_once(Some(Answer::Approved), task, task, true));
    }
    #[test]
    fn names() {
        for n in ["", "..", "x:y", "a/b", "a b", "a\n"] {
            assert!(!valid(n))
        }
        assert!(valid("업무_2"));
    }
}
