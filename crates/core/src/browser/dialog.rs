//! A modal interrupts the action, not just its final read. Never replay the
//! action or attach its possibly stale view. Only the viewer gets dialog text.
use super::*;
use anyhow::ensure;
use unum_proto::browser::BrowserDialog;

#[derive(Debug)]
pub(crate) struct Interrupted(Value);
impl std::fmt::Display for Interrupted {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.0.fmt(f)
    }
}
impl std::error::Error for Interrupted {}
impl Interrupted {
    pub(super) fn pending(&self) -> Option<&Value> {
        (self.0["pending"] == true).then_some(&self.0["dialog"])
    }
}

#[derive(Default, Deserialize, PartialEq, Debug)]
#[serde(rename_all = "lowercase")]
enum Response {
    #[default]
    Status,
    Accept,
    Dismiss,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    #[serde(rename = "profile")]
    _profile: Uuid,
    #[serde(rename = "tab")]
    _tab: Option<String>,
    #[serde(default)]
    action: Response,
    id: Option<Uuid>,
}
impl Request {
    fn validate(&self, pending: Option<&BrowserDialog>) -> Result<()> {
        if self.action != Response::Status || self.id.is_some() {
            let dialog = pending.context("no pending dialog; verify the page, do not retry")?;
            ensure!(self.id == Some(dialog.id), "expected matching dialog id; check browser_dialog status");
            ensure!(
                self.action != Response::Accept || dialog.kind != "prompt",
                "prompt input requires browser_request_help"
            );
        }
        Ok(())
    }
}

// No URL paths, non-web principals or unknown kinds in the transcript/card.
fn valid(dialog: &BrowserDialog, url: &str) -> bool {
    matches!(dialog.kind.as_str(), "alert" | "confirm" | "prompt" | "beforeunload")
        && reqwest::Url::parse(url).is_ok_and(|page| {
            matches!(page.scheme(), "http" | "https")
                && page.username().is_empty()
                && page.password().is_none()
                && page.origin().ascii_serialization() == dialog.origin
        })
}

fn interrupted(tab: &str, pending: bool, dialog: Option<&BrowserDialog>, alert_closed: bool) -> Interrupted {
    let next = if pending {
        "Check browser_dialog status or use browser_request_help for private control."
    } else {
        "Check browser_snapshot for the current state."
    };
    Interrupted(json!({"interrupted":true,"tab":tab,"pending":pending,"dialog":dialog,
        "alert_dismissed":alert_closed,
        "next":format!("{}Outcome unknown. Do not retry the action or claim success. {next}",
            if alert_closed { "An alert was dismissed. " } else { "" })}))
}

fn resolved(dialog: &BrowserDialog, action: &str) -> String {
    let alert = dialog.kind == "alert";
    let notice = if alert { "An alert was dismissed. " } else { "" };
    json!({"id":dialog.id,"action":action,"pending":false,"alert_dismissed":alert,
        "next":format!("{notice}Verify with browser_snapshot. The original action's outcome is unknown; do not retry it or claim success.")}).to_string()
}

impl Browsers {
    pub(super) async fn watch_dialog(
        &self,
        turn: &Turn<'_>,
        name: &str,
        action: impl Future<Output = Result<String>>,
    ) -> Result<String> {
        // New tabs are watched from revision zero at their creation site.
        let Ok(session) = self.existing(turn.conv.id).await else { return action.await };
        let revision = session.dialog_revision();
        let pending = session.dialog();
        if name != "browser_request_help" {
            self.check_dialog(turn, &session, revision, pending.as_ref()).await?;
        }
        // Preserve cancellation, expiry and access failures on a handoff.
        // For other actions an error can itself be caused by a new modal.
        let result = match action.await {
            Err(error) if name == "browser_request_help" => return Err(error),
            result => result,
        };
        if name == "browser_request_help" {
            // Handing control back is not evidence about the interrupted action.
            if let Some(d) = &pending
                && session.dialog_revision() == revision
                && session.dialog().is_none()
            {
                return Ok(resolved(d, "control_returned"));
            }
        }
        self.check_dialog(turn, &session, revision, pending.as_ref()).await?;
        result
    }

    pub(super) async fn check_dialog(
        &self,
        turn: &Turn<'_>,
        session: &Session,
        revision: u64,
        before: Option<&BrowserDialog>,
    ) -> Result<()> {
        if before.is_none() && session.dialog_revision() == revision && session.dialog().is_none() {
            return Ok(());
        }
        if let Some(approval) = turn.refresh {
            approval.check_dialogs()?;
            bail!("browser dialog interrupted refresh");
        }
        // No metadata from a private handoff, another site, or a blocked page.
        let url = session.agent_url().await?;
        self.access(turn, &url).await?;
        let pending = session.dialog();
        let last = pending.clone().or_else(|| session.last_dialog());
        let closed = |d: &BrowserDialog| d.kind == "alert" && pending.as_ref() != Some(d);
        let alert_closed = before.is_some_and(closed) || last.as_ref().is_some_and(closed);
        Err(interrupted(&self.tab, pending.is_some(), last.as_ref().filter(|d| valid(d, &url)), alert_closed)
            .into())
    }

    async fn confirm_dialog(&self, turn: &Turn<'_>, d: &BrowserDialog, action: &str) -> Result<()> {
        confirm(
            turn,
            "browser_dialog",
            "browser_dialog",
            format!(
                "Allow {action} once? Untrusted website dialog: {} at {}. This may change site data.",
                d.kind, d.origin
            ),
            json!({"action":action,"origin":d.origin,"kind":d.kind,"scope":"once","id":d.id,
                "profile":self.profile_name,"tab":self.tab}),
        )
        .await
    }

    pub(super) async fn dialog(&self, turn: &Turn<'_>, args: &Value) -> Result<String> {
        let conv = turn.conv;
        ensure!(
            turn.session.is_some()
                && turn.refresh.is_none()
                && !conv.unattended()
                && turn.policy.delegated_by.is_none(),
            "dialog requires interactive owner"
        );
        let task = conv.browser_turn().context("no foreground task")?;
        let req: Request =
            serde_json::from_value(args.clone()).map_err(|_| anyhow::anyhow!("invalid dialog arguments"))?;
        let session = self.existing(conv.id).await?;
        let revision = session.dialog_revision();
        let url = session.agent_url().await?;
        self.access(turn, &url).await?;
        let pending = session.dialog();
        ensure!(
            pending.as_ref().is_none_or(|d| valid(d, &url)),
            "unverified dialog origin; use browser_request_help"
        );
        req.validate(pending.as_ref())?;
        let unchanged = || {
            session.dialog_revision() == revision
                && session.dialog() == pending
                && conv.browser_turn() == Some(task)
                && !*conv.stop_signal().borrow()
        };
        ensure!(unchanged(), "dialog changed; check browser_dialog status");
        let accept = match req.action {
            Response::Status => return Ok(json!({"pending":pending.is_some(),"dialog":pending}).to_string()),
            Response::Accept => true,
            Response::Dismiss => false,
        };
        let d = pending.as_ref().context("no pending dialog")?;
        let action = if accept { "accept" } else { "dismiss" };
        self.confirm_dialog(turn, d, action).await?;
        ensure!(
            self.existing(conv.id).await?.id == session.id
                && session.agent_url().await? == url
                && unchanged(),
            "dialog or page changed; check browser_dialog status"
        );
        // The hub checks the id again under the operation lock. Never return
        // browser errors or a post-answer page (which may now be elsewhere).
        let answer = session.answer_dialog(d.id, accept).await;
        if session.dialog_revision() != revision
            || session.dialog().is_some()
            || (answer.is_err() && d.kind == "alert")
        {
            self.check_dialog(turn, &session, revision, Some(d)).await?;
        }
        answer.map_err(|_| {
            anyhow::anyhow!("dialog outcome unknown; do not retry; check browser_dialog status")
        })?;
        Ok(resolved(d, action))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn allow_all_skips_dialog_cards_unless_an_exception_requires_one() -> Result<()> {
        use unum_proto::client::{CoreToClient, RequestResponse, TurnModel};
        let test = crate::test_app::TestApp::new().await?;
        let app = &test.app;
        app.store
            .set_policy(crate::policy::Policy { mode: crate::policy::Mode::Auto, ..Default::default() })
            .await?;
        let conv = app.conversations.create("dialog", None).await?;
        let route = TurnModel {
            agent_id: None,
            provider: Uuid::nil(),
            model: "mock".into(),
            context_window: None,
            effort: None,
        };
        crate::chat::prepare_turn(&conv, "test".into(), None, route, false, vec![]).await?;
        let deps = crate::api::turn_deps(app, &conv, crate::llm::LlmClient::unconfigured(), None).await?;
        let turn = deps.turn(&conv);
        let d = BrowserDialog { id: Uuid::new_v4(), kind: "confirm".into(), origin: "https://a.test".into() };
        tokio::time::timeout(Duration::from_secs(2), app.browsers.confirm_dialog(&turn, &d, "dismiss"))
            .await??;
        let mut policy = app.store.policy().await?;
        policy.rules.insert("browser_dialog".into(), crate::policy::Decision::Ask);
        app.store.set_policy(policy).await?;
        let deps = crate::api::turn_deps(app, &conv, crate::llm::LlmClient::unconfigured(), None).await?;
        let turn = deps.turn(&conv);
        for approve in [true, false] {
            let mut events = conv.open().events;
            let ask = app.browsers.confirm_dialog(&turn, &d, "dismiss");
            tokio::pin!(ask);
            let event = tokio::select! {
                result = &mut ask => panic!("did not ask: {result:?}"),
                event = events.recv() => event?,
            };
            let CoreToClient::Request {
                id,
                request:
                    RequestKind::Approval { arguments, remember_chat: false, remember_service: false, .. },
            } = event
            else {
                panic!("expected one-time approval")
            };
            assert_eq!(
                arguments,
                json!({"action":"dismiss","origin":d.origin,"kind":"confirm","id":d.id,"scope":"once","profile":"","tab":"main"})
            );
            assert!(conv.respond(&app.vault, id, RequestResponse::ApproveChat).await.is_err());
            let response = if approve { RequestResponse::Approve } else { RequestResponse::Deny };
            let (sent, result) = tokio::join!(conv.respond(&app.vault, id, response), ask);
            sent?;
            assert_eq!(result.is_ok(), approve);
        }
        Ok(())
    }

    #[test]
    fn exact_dialog_only_and_no_prompt_input() -> Result<()> {
        let profile = Uuid::new_v4();
        let mut d =
            BrowserDialog { id: Uuid::new_v4(), kind: "confirm".into(), origin: "https://a.test".into() };
        let status: Request = serde_json::from_value(json!({"profile":profile}))?;
        assert_eq!(status.action, Response::Status);
        status.validate(None)?;
        let mut args = json!({"profile":profile,"action":"accept"});
        assert!(serde_json::from_value::<Request>(args.clone())?.validate(Some(&d)).is_err());
        args["id"] = json!(d.id);
        let accept: Request = serde_json::from_value(args.clone())?;
        accept.validate(Some(&d))?;
        assert!(accept.validate(None).is_err());
        assert!(valid(&d, "https://a.test/private"));
        assert!(!valid(&d, "https://a.test.other/"));
        assert!(!valid(&d, "http://a.test/"));
        d.kind = "prompt".into();
        assert!(accept.validate(Some(&d)).is_err());
        args["action"] = json!("dismiss");
        let dismiss: Request = serde_json::from_value(args.clone())?;
        dismiss.validate(Some(&d))?;
        d.id = Uuid::new_v4();
        assert!(dismiss.validate(Some(&d)).is_err());
        args["text"] = json!("arbitrary");
        assert!(serde_json::from_value::<Request>(args).is_err());
        d.kind = "alert".into();
        for action in ["dismiss", "control_returned"] {
            let resolved: Value = serde_json::from_str(&resolved(&d, action))?;
            assert_eq!(resolved["pending"], false);
            assert_eq!(resolved["alert_dismissed"], true);
            assert!(resolved["next"].as_str().unwrap().contains("alert was dismissed"));
            assert!(resolved.get("interrupted").is_none());
        }
        let result = interrupted("main", false, None, true).0;
        assert!(result["next"].as_str().unwrap().contains("alert was dismissed"));
        assert_eq!(result["interrupted"], true);
        Ok(())
    }
}
