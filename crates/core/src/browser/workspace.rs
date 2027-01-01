use super::*;
use crate::policy::{Decision, Policy};
use ::vault::{Profile, Profiles};
use unum_proto::browser::{BrowserTab, NewProfile, ProfileInfo, ProfileLogin, UpdateProfile};

#[derive(Clone, Hash, PartialEq, Eq)]
pub(super) struct Slot(pub Uuid, pub Uuid, pub Option<Uuid>, pub String);
fn valid(name: &str) -> bool {
    !name.is_empty()
        && name.chars().count() <= 32
        && name.chars().all(|c| c.is_alphanumeric() || matches!(c, '-' | '_'))
}
pub(super) fn by_name(map: &Profiles) -> Vec<(&Uuid, &Profile)> {
    let mut all: Vec<_> = map.iter().collect();
    all.sort_by(|a, b| a.1.name.cmp(&b.1.name));
    all
}
/// One line per profile, for the model: ID, name and the user's note.
fn listing(map: &Profiles) -> String {
    if map.is_empty() {
        return "(none; the user can create one in Settings → Browser)".into();
    }
    let flat = |text: &str| text.split_whitespace().collect::<Vec<_>>().join(" ");
    let line = |(id, p): (&Uuid, &Profile)| {
        let (name, text) = (flat(&p.name), flat(&p.description));
        if text.is_empty() { format!("- {id} · {name}") } else { format!("- {id} · {name} · {text}") }
    };
    by_name(map).into_iter().map(line).collect::<Vec<_>>().join("\n")
}
impl Browsers {
    pub(crate) async fn profile_list(&self) -> Result<String> {
        Ok(listing(&self.vault.profiles().await?))
    }
    // Registered for reset, deletion and suspend, but deliberately not indexed
    // by a conversation slot. Only the creating socket holds a strong handle.
    pub(super) async fn direct(&self, profile: Uuid) -> Result<Arc<Session>> {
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
        sessions.live.push((self.owner, Some(profile), Arc::downgrade(&session)));
        sessions.direct.push((self.owner, Arc::downgrade(&session)));
        Ok(session)
    }
    pub(super) fn key(&self, conv: Uuid) -> Slot {
        Slot(self.owner, conv, self.profile, self.tab.clone())
    }
    pub(crate) async fn select(&self, args: &Value) -> Result<Self> {
        let tab = match args.get("tab") {
            None => "main",
            Some(v) => v.as_str().context("expected name")?,
        };
        anyhow::ensure!(valid(tab), "invalid name");
        // Never substitute a profile, even when only one exists.
        let map = self.vault.profiles().await?;
        let given = args.get("profile").and_then(Value::as_str);
        let Some((id, profile)) =
            given.and_then(|v| v.parse().ok()).and_then(|id: Uuid| map.get_key_value(&id))
        else {
            let problem = if given.is_some() { "unknown browser profile ID" } else { "profile is required" };
            bail!("{problem}. Browser profiles (ID · name · when to use):\n{}", listing(&map));
        };
        Ok(Self {
            profile: Some(*id),
            profile_name: profile.name.clone(),
            tab: tab.to_owned(),
            ..self.clone()
        })
    }
    pub(crate) async fn add_profile(&self, req: NewProfile) -> Result<ProfileInfo, ::vault::ApiError> {
        let _guard = self.barrier.lock().await;
        let (id, p) = self.vault.add_profile(&req).await?;
        Ok(ProfileInfo { id, name: p.name, description: p.description, logins: vec![] })
    }
    pub(crate) async fn profile_settings(&self, vault: &Vault) -> Result<Vec<ProfileInfo>> {
        let map = self.vault.profiles().await?;
        let linked = map.values().any(|p| !p.logins.is_empty());
        let logins = if linked { vault.list().await? } else { vec![] };
        let info = |(id, p): (&Uuid, &Profile)| ProfileInfo {
            id: *id,
            name: p.name.clone(),
            description: p.description.clone(),
            logins: logins
                .iter()
                .filter(|s| s.kind == SecretKind::Login && p.logins.contains(&s.id))
                .map(|s| ProfileLogin { id: s.id, name: s.name.clone(), origins: s.origins.clone() })
                .collect(),
        };
        Ok(by_name(&map).into_iter().map(info).collect())
    }
    pub(crate) async fn update_profile(
        &self,
        id: Uuid,
        req: &UpdateProfile,
    ) -> Result<(), ::vault::ApiError> {
        let _guard = self.barrier.lock().await;
        self.vault.update_profile(id, req).await
    }
    pub(crate) async fn unlink_login(&self, profile: Uuid, id: Uuid) -> Result<(), ::vault::ApiError> {
        let _guard = self.barrier.lock().await;
        self.vault.unlink_login(profile, id).await
    }
    pub(crate) async fn remove_profile(&self, id: Uuid) -> Result<(), ::vault::ApiError> {
        let _guard = self.barrier.lock().await;
        self.discard_profile(id).await;
        self.vault.remove_profile(id).await
    }
    pub(crate) async fn reset_profile(&self, id: Uuid, unlink: bool) -> Result<(), ::vault::ApiError> {
        let _guard = self.barrier.lock().await;
        self.discard_profile(id).await;
        self.vault.reset_profile(id, unlink).await
    }
    async fn discard_profile(&self, id: Uuid) {
        // Include detached writers; never let an old context restore cleared data.
        let live: Vec<_> = {
            let mut state = self.sessions.lock().unwrap();
            let sessions = state
                .live
                .iter()
                .filter(|(owner, profile, _)| *owner == self.owner && *profile == Some(id))
                .filter_map(|(_, _, w)| w.upgrade())
                .collect();
            state.active.retain(|k, _| k.0 != self.owner || k.2 != Some(id));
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
        let map = self.vault.profiles().await.unwrap_or_default();
        for (k, s) in self.sessions_for(conv) {
            let Some(profile) = k.2 else { continue };
            let profile_name = map.get(&profile).map(|p| p.name.clone()).unwrap_or_default();
            let manual = s.control_key().await.is_some();
            let origin = if manual { String::new() } else { s.origin().await.unwrap_or_default() };
            let activity = s.activity();
            let blocked_origin = if manual { None } else { s.blocked_origin() };
            tabs.push(BrowserTab {
                id: s.id,
                profile,
                profile_name,
                tab: k.3,
                origin,
                manual,
                activity,
                blocked_origin,
            });
        }
        tabs.sort_by(|a, b| (&a.profile_name, a.profile, &a.tab).cmp(&(&b.profile_name, b.profile, &b.tab)));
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
        anyhow::ensure!(registered_login(turn.vault, &info, origin).await?, "login does not match this site");
        let id = self.profile.context("no profile selected")?;
        if self.vault.profiles().await?.get(&id).context("unknown profile")?.logins.contains(&secret) {
            return Ok(());
        }
        confirm(
            turn,
            super::LINK,
            "browser_fill_secret",
            format!(
                "Connect Vault login ‘{}’ to browser profile ‘{}’ for {origin}?",
                info.name, self.profile_name
            ),
            json!({"profile":self.profile_name,"origin":origin,"login":info.name}),
        )
        .await?;
        let _guard = self.barrier.lock().await;
        anyhow::ensure!(self.existing(conv.id).await?.id == session.id, "session changed");
        let mut map = self.vault.profiles().await?;
        let links = &mut map.get_mut(&id).context("unknown profile")?.logins;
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
    ask_effect(turn, &policy, tool, summary, arguments).await
}

async fn ask_effect(
    turn: &Turn<'_>,
    policy: &Policy,
    tool: &str,
    summary: String,
    arguments: Value,
) -> Result<()> {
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
            subject: None,
            remember_tool: false,
        })
        .await;
    anyhow::ensure!(
        approved_once(answer, task, conv.browser_turn(), *conv.stop_signal().borrow()),
        "browser action not approved"
    );
    anyhow::ensure!(
        &turn.current_policy().await? == policy,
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
    // Discovery must not prompt for every embedded origin. Only standing or
    // already confirmed grants for this exact profile and task are reusable.
    pub(super) fn scope_access(&self, turn: &Turn<'_>, policy: &Policy, url: &str) -> bool {
        let Ok(parsed) = reqwest::Url::parse(url) else { return false };
        if !matches!(parsed.scheme(), "http" | "https")
            || !parsed.username().is_empty()
            || parsed.password().is_some()
            || turn.refresh.is_some_and(|a| a.page(self.profile, &parsed).is_err())
        {
            return false;
        }
        let task = turn.conv.browser_turn();
        let origin = parsed.origin().ascii_serialization();
        let key = turn.grant_key(policy, &format!("browser-access:{task:?}:{:?}:{origin}", self.profile));
        match needs_answer(policy, super::SITE) {
            Ok(false) => true,
            Ok(true) => task.is_some() && turn.conv.granted(policy.revision, &key),
            Err(_) => false,
        }
    }
    pub(super) async fn access(&self, turn: &Turn<'_>, url: &str) -> Result<()> {
        self.authorize_url(turn, url, false).await
    }

    pub(super) async fn authorize_url(&self, turn: &Turn<'_>, url: &str, opening: bool) -> Result<()> {
        let parsed = reqwest::Url::parse(url)?;
        anyhow::ensure!(
            matches!(parsed.scheme(), "http" | "https")
                && parsed.username().is_empty()
                && parsed.password().is_none(),
            "invalid browser URL"
        );
        if let Some(approval) = turn.refresh {
            approval.page(self.profile, &parsed)?;
        }
        // Evaluate both effects against the same snapshot before prompting.
        // Only site access is reusable. A policy revision invalidates the grant.
        let policy = turn.current_policy().await?;
        let conv = turn.conv;
        let origin = parsed.origin().ascii_serialization();
        let task = conv.browser_turn();
        let key = turn.grant_key(&policy, &format!("browser-access:{task:?}:{:?}:{origin}", self.profile));
        let site =
            needs_answer(&policy, super::SITE)? && !(task.is_some() && conv.granted(policy.revision, &key));
        let navigation = opening && needs_answer(&policy, super::ACTION_URL)?;
        let summary = match (site, navigation) {
            (false, false) => return Ok(()),
            (true, false) => format!("Allow access to {origin} for this task?"),
            (false, true) => format!("Open one URL on {origin}?"),
            (true, true) => format!("Allow access to {origin} for this task and open this URL once?"),
        };
        ask_effect(
            turn,
            &policy,
            "browser_open",
            summary,
            json!({"origin":origin,"profile":self.profile_name,"tab":self.tab,
                "scope":if site {"task"} else {"once"},"navigation":navigation}),
        )
        .await?;
        if site && task.is_some() && task == conv.browser_turn() {
            conv.grant(policy.revision, key);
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
        let selected = self.select(args).await?;
        selected.watch_dialog(turn, name, selected.transfer_page(turn, name, args, media)).await
    }
    async fn transfer_page(
        &self,
        turn: &Turn<'_>,
        name: &str,
        args: &Value,
        media: &mut Vec<crate::llm::MediaPart>,
    ) -> Result<String> {
        use base64::{Engine, engine::general_purpose::STANDARD};
        let selected = self;
        let task = turn.conv.browser_turn();
        let active = || task == turn.conv.browser_turn() && !*turn.conv.stop_signal().borrow();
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
        let mut details = json!({"origin":origin,"profile":selected.profile_name,"tab":selected.tab,"control":target.description(),"model":visual,"ref":r,"scope":"once"});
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
        confirm(turn, if visual { super::SHARE } else { name }, name, summary, details).await?;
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
            origins: vec!["https://other.example".into()],
            fields: [("username".into(), "fixture".into())].into(),
        };
        let id = vault.browser_logins().create_login(&login, origin).await?.id;
        let other = vault
            .browser_logins()
            .create_login(&PutSecret { name: "Other".into(), ..login }, origin)
            .await?
            .id;
        let [first, work, empty] = [1, 2, 3].map(Uuid::from_u128);
        let labelled = |name: &str, logins| Profile { name: name.into(), description: "note".into(), logins };
        let mut map = Profiles::from([
            (first, labelled("Home", vec![id])),
            (work, labelled("업무 1", vec![id, other])),
            (empty, labelled("업무 2", vec![])),
        ]);
        browser.save_profiles(&map).await?;
        let state = SiteState {
            site: site.into(),
            state: BrowserState {
                cookies: vec![json!(1)],
                local_storage: [(origin.into(), [("key".into(), "value".into())].into())].into(),
            },
        };
        for id in map.keys() {
            browser.profile(*id).put_state(state.clone()).await?;
        }
        let rename = |old: &str, new: &str| UpdateProfile {
            name: new.into(),
            description: "note".into(),
            previous_name: old.into(),
            previous_description: "note".into(),
        };
        for (id, old, new) in [
            (work, "업무 1", " Home "),
            (work, "업무 1", "a\nb"),
            (work, "업무 1", "  "),
            (work, "Stale", "New"),
            (Uuid::new_v4(), "업무 1", "New"),
        ] {
            assert!(browsers.update_profile(id, &rename(old, new)).await.is_err(), "{new}");
        }
        assert_eq!(browser.profiles().await?, map);
        browsers.update_profile(work, &rename("업무 1", " Company work ")).await?;
        map.get_mut(&work).unwrap().name = "Company work".into();
        assert_eq!(browser.profiles().await?, map);
        for id in map.keys() {
            assert_eq!(browser.profile(*id).get_state(site).await?.cookies, state.state.cookies);
        }
        let renamed = browser.profile(work);
        let fill = || FillRequest { secret: id, origin: origin.into() };
        renamed.fill(fill()).await?;
        let settings = browsers.profile_settings(&vault).await?;
        assert_eq!(settings.iter().map(|p| p.logins.len()).collect::<Vec<_>>(), [2, 1, 0]);
        assert_eq!(settings[1].logins[0].origins, ["https://other.example"]);
        browsers.unlink_login(work, id).await?;
        assert!(browsers.unlink_login(work, id).await.is_err());
        assert!(renamed.fill(fill()).await.is_err());
        assert_eq!(browser.profiles().await?[&work].logins, vec![other]);
        assert_eq!(renamed.get_state(site).await?.local_storage, state.state.local_storage);
        browser.profile(first).fill(fill()).await?;
        browsers.unlink_login(first, id).await?;
        assert!(browser.profile(first).fill(fill()).await.is_err());
        assert_eq!(vault.info(id).await?.name, "Work");
        Ok(())
    }
    #[tokio::test]
    async fn profiles_are_chosen_by_id_and_all_can_be_deleted() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let (_, vault) = Vault::open(dir.path().into(), None, None).await?;
        let browsers = Browsers::new(None, vault.clone(), Duration::ZERO);
        // A new account starts with one ordinary profile, still never implied.
        let map = vault.profiles().await?;
        let first = *map.keys().next().unwrap();
        assert_eq!((map.len(), map[&first].name.as_str()), (1, "Browser"));
        let error = browsers.select(&json!({})).await.err().unwrap().to_string();
        let line = format!("- {first} · Browser");
        assert!(error.contains("profile is required") && error.contains(&line), "{error}");
        let add = |name: &str, text: &str| NewProfile { name: name.into(), description: text.into() };
        let work = browsers.add_profile(add(" My work ", "  Company\n sites ")).await?.id;
        assert!(browsers.add_profile(add("Long", &"가".repeat(1001))).await.is_err());
        let listed = format!("{line}\n- {work} · My work · Company sites");
        assert_eq!(browsers.profile_list().await?, listed);
        // A name is never an identifier.
        for unknown in ["My work", "Browser", &Uuid::new_v4().to_string()] {
            let error = browsers.select(&json!({"profile":unknown})).await.err().unwrap().to_string();
            assert!(error.contains("unknown browser profile ID") && error.contains(&listed), "{error}");
        }
        let selected = browsers.select(&json!({"profile":work})).await?;
        assert_eq!((selected.profile, selected.profile_name.as_str()), (Some(work), "My work"));
        for id in [first, work] {
            browsers.remove_profile(id).await?;
        }
        assert!(vault.profiles().await?.is_empty());
        assert!(browsers.profile_list().await?.contains("none"));
        assert!(browsers.select(&json!({"profile":first})).await.is_err());
        for n in 0..32 {
            browsers.add_profile(add(&format!("P {n}"), "")).await?;
        }
        assert!(browsers.add_profile(add("One more", "")).await.is_err());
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
