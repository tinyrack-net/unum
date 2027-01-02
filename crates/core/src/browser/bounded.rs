//! Browser calls of a capsule refresh, held to the approved sites on both ends.
use super::*;
use unum_proto::{browser::BrowserBlocker, capsules::BlockerRule};

fn approved(layers: &[BrowserBlocker], rules: &[BlockerRule], id: Uuid, reference: u32) -> bool {
    let Some(top) = layers.first() else { return false };
    top.blocking
        && top.kind == "modal"
        && top.id == id
        && rules.iter().any(|rule| {
            if rule.kind != "modal"
                || rule.action != "dismiss"
                || rule.on_resolved.as_deref() != Some("report_error")
                || rule.message.as_deref() != Some(&top.message)
                || top.message.is_empty()
            {
                return false;
            }
            let mut matches = top
                .actions
                .iter()
                .filter(|a| !a.label.is_empty() && rule.button.as_deref() == Some(&a.label));
            matches.next().is_some_and(|a| a.r#ref == reference) && matches.next().is_none()
        })
}

fn wait_limit(rules: &[BlockerRule], requested: Duration) -> Result<Duration> {
    let limit = rules
        .iter()
        .find(|r| r.kind == "loading" && r.action == "wait")
        .and_then(|r| r.timeout_ms)
        .context("no approved loading wait")?;
    Ok(requested.min(Duration::from_millis(limit.into())))
}

pub(super) fn clear_timeout(turn: &Turn<'_>, timeout: Duration) -> Result<Duration> {
    match turn.refresh {
        Some(approval) if approval.blocker_aware() => wait_limit(approval.blocker_rules(), timeout),
        _ => Ok(timeout),
    }
}

/// Check before replacing a document or closing a tab. Inspection can continue
/// while blocked, but a normal click/key must never substitute for resolution.
async fn before(turn: &Turn<'_>, name: &str, args: &Value) -> Result<()> {
    let Some(approval) = turn.refresh else { return Ok(()) };
    if !approval.blocker_aware() || matches!(name, "browser_snapshot" | "browser_blockers" | "browser_wait") {
        return Ok(());
    }
    let browsers = turn.browsers.select(args).await?;
    let session = match browsers.existing(turn.conv.id).await {
        Err(_) if name == "browser_open" => return Ok(()),
        result => result?,
    };
    let layers = browsers.read_blockers(turn, &session).await?;
    let blocked = layers.iter().any(|b| b.blocking);
    approval.set_pending_blockers(session.id, blocked);
    if name == "browser_resolve" {
        let id = blockers::resolve_id(args)?;
        let reference = serde_json::from_value(args["ref"].clone())?;
        anyhow::ensure!(
            approved(&layers, approval.blocker_rules(), id, reference),
            "unapproved browser blocker"
        );
    } else {
        anyhow::ensure!(
            !blocked && !layers.iter().flat_map(|b| &b.actions).any(|a| args["ref"] == a.r#ref),
            "blocked browser action"
        );
    }
    Ok(())
}

/// `access` checks the page, control destination and new address before acting. A
/// click, a selection or a wait can still end elsewhere, so check where the tab
/// really is before anything read from it is returned.
pub(crate) async fn call(turn: &Turn<'_>, name: &str, args: &Value) -> Result<String> {
    let Some(approval) = turn.refresh else { return super::call(turn, name, args).await };
    approval.tool(name)?;
    approval.check_dialogs()?;
    if let Err(e) = before(turn, name, args).await {
        approval.blocker_interrupted();
        approval.check_dialogs()?;
        return Err(e);
    }
    let output = super::call(turn, name, args).await;
    if name == "browser_resolve" || (name == "browser_wait" && args["clear"] == true && output.is_err()) {
        // Include invalid/stale targets and failures before dispatch. A script
        // catching the tool error cannot commit or dispatch a second action.
        approval.blocker_interrupted();
    }
    approval.check_dialogs()?;
    let output = output?;
    if name != "browser_close" {
        let mut tab = args.clone();
        if name == "browser_popup" {
            tab["tab"] = args["destination"].clone();
        }
        let browsers = turn.browsers.select(&tab).await?;
        let session = browsers.existing(turn.conv.id).await?;
        let url = session.agent_url().await?;
        approval.page(browsers.profile, &reqwest::Url::parse(&url)?)?;
        if approval.blocker_aware() {
            let layers = browsers
                .read_blockers(turn, &session)
                .await
                .inspect_err(|_| approval.blocker_interrupted())?;
            approval.set_pending_blockers(session.id, layers.iter().any(|b| b.blocking));
        }
    }
    approval.check_dialogs()?;
    Ok(output)
}

#[cfg(test)]
mod tests {
    use super::*;
    use unum_proto::browser::BlockerAction;

    #[test]
    fn refresh_only_dismisses_one_exact_live_top_modal_button() {
        let id = Uuid::new_v4();
        let ok = BlockerAction { r#ref: 7, label: "OK".into() };
        let mut modal = BrowserBlocker {
            id,
            kind: "modal".into(),
            blocking: true,
            message: "Usage unavailable".into(),
            actions: vec![ok.clone()],
        };
        let mut rules = [BlockerRule {
            kind: "modal".into(),
            action: "dismiss".into(),
            message: Some(modal.message.clone()),
            button: Some(ok.label.clone()),
            on_resolved: Some("report_error".into()),
            timeout_ms: None,
        }];
        let allowed = |layer: &BrowserBlocker| approved(std::slice::from_ref(layer), &rules, id, 7);
        assert!(allowed(&modal));
        let layers = std::slice::from_ref(&modal);
        assert!(!approved(layers, &[], id, 7));
        assert!(!approved(layers, &rules, Uuid::new_v4(), 7));
        assert!(!approved(layers, &rules, id, 8));
        modal.actions.push(BlockerAction { r#ref: 8, ..ok });
        assert!(!allowed(&modal));
        modal.actions.pop();
        modal.kind = "challenge".into();
        assert!(!allowed(&modal));
        modal.kind = "modal".into();
        modal.blocking = false;
        assert!(!allowed(&modal));
        modal.blocking = true;
        let original = modal.clone();
        modal.message.push('!');
        assert!(!allowed(&modal));
        assert!(!approved(&[modal, original.clone()], &rules, id, 7));
        rules[0].button = Some("ok".into());
        assert!(!approved(&[original], &rules, id, 7));
    }

    #[test]
    fn loading_rule_only_shortens_an_explicit_wait() {
        let rules = [BlockerRule {
            kind: "loading".into(),
            action: "wait".into(),
            message: None,
            button: None,
            on_resolved: None,
            timeout_ms: Some(1200),
        }];
        assert!(wait_limit(&[], WAIT_DEFAULT).is_err());
        assert_eq!(wait_limit(&rules, WAIT_DEFAULT).unwrap(), Duration::from_millis(1200));
        assert_eq!(wait_limit(&rules, Duration::ZERO).unwrap(), Duration::ZERO);
    }
}
