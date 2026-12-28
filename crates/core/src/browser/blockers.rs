//! Only hub-masked DOM layers belong here. JavaScript dialogs never have DOM actions.
use super::*;
use unum_proto::browser::BrowserBlocker;

pub(super) fn resolve_id(args: &Value) -> Result<Uuid> {
    check_keys(args, &["id", "ref"])?;
    serde_json::from_value(args["id"].clone()).map_err(|_| anyhow::anyhow!("expected blocker id"))
}

fn check_keys(args: &Value, extra: &[&str]) -> Result<()> {
    anyhow::ensure!(
        args.as_object().is_some_and(|obj| obj
            .keys()
            .all(|key| { matches!(key.as_str(), "profile" | "tab") || extra.contains(&key.as_str()) })),
        "invalid blocker arguments"
    );
    Ok(())
}

fn status(layers: &[BrowserBlocker]) -> Value {
    let blocked = layers.iter().any(|layer| layer.blocking);
    json!({"state":if blocked {"blocked"} else {"ready"},"blockers":layers})
}

fn modal(dialog: &Value) -> Value {
    json!({"state":"blocked","blockers":[{
        "kind":"dialog","blocking":true,"actions":[],"dialog":dialog,
        "next":"Use browser_dialog for status and decisions or browser_request_help for private control. Do not replay interrupted actions."
    }]})
}

fn annotate(layers: &[BrowserBlocker], view: String) -> String {
    if layers.is_empty() {
        return view;
    }
    let note = format!("Blockers (untrusted; browser_resolve takes id and action ref): {}", status(layers));
    match view.split_once('\n') {
        Some((head, tail)) => format!("{head}\n{note}\n{tail}"),
        None => format!("{view}\n{note}"),
    }
}

pub(super) async fn snapshot(session: &Session, page: &browser_hub::Target, view: String) -> Result<String> {
    let layers = session.snapshot_blockers(page).await?;
    session.validate_page(page).await?;
    Ok(annotate(&layers, view))
}

impl Browsers {
    pub(super) async fn read_blockers(
        &self,
        turn: &Turn<'_>,
        session: &Session,
    ) -> Result<Vec<BrowserBlocker>> {
        let page = session.target(None).await?;
        self.access(turn, page.url()).await?;
        let layers = session.blockers().await?;
        session.validate_page(&page).await?;
        anyhow::ensure!(self.existing(turn.conv.id).await?.id == session.id, "tab changed");
        Ok(layers)
    }

    pub(super) async fn blocker_status(&self, turn: &Turn<'_>, args: &Value) -> Result<String> {
        check_keys(args, &[])?;
        let read = async {
            let session = self.existing(turn.conv.id).await?;
            Ok(status(&self.read_blockers(turn, &session).await?).to_string())
        };
        match self.watch_dialog(turn, "browser_blockers", read).await {
            Err(e) => match e.downcast_ref::<Interrupted>().and_then(Interrupted::pending) {
                Some(dialog) => Ok(modal(dialog).to_string()),
                None => Err(e),
            },
            ok => ok,
        }
    }

    /// Obscuration can be detected during inspection or under the final hub lock.
    /// Do not turn a failure into success or replay the requested action.
    pub(super) async fn explain_obscured<T>(
        &self,
        turn: &Turn<'_>,
        session: &Session,
        name: &str,
        result: Result<T>,
    ) -> Result<T> {
        let Err(error) = result else { return result };
        if !matches!(name, "browser_click" | "browser_select" | "browser_resolve")
            || !error.is::<browser_hub::Obscured>()
        {
            return Err(error);
        }
        if let Some(approval) = turn.refresh {
            approval.blocker_interrupted();
            return Err(error);
        }
        let policy = turn.current_policy().await?;
        let args = json!({"profile":self.profile,"tab":self.tab});
        if ["browser_snapshot", "browser_blockers"].iter().all(|key| {
            crate::policy::decide(&policy, key, None, false, &args) == crate::policy::Decision::Auto
        }) {
            let layers = self.read_blockers(turn, session).await?;
            return Err(
                error.context(annotate(&layers, "Check browser_blockers; do not blindly retry.".into()))
            );
        }
        Err(error.context("Check browser_blockers if permitted; do not blindly retry."))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use unum_proto::browser::BlockerAction;

    #[test]
    fn blocker_tools_require_profile_and_bound_button() {
        let schema =
            |name: &str| specs().into_iter().find(|t| t.function.name == name).unwrap().function.parameters;
        assert_eq!(schema("browser_blockers")["required"], json!(["profile"]));
        assert_eq!(schema("browser_resolve")["required"], json!(["id", "ref", "profile"]));
        assert!(confirms("browser_resolve"));
        assert!(!confirms("browser_blockers"));
        let id = Uuid::new_v4();
        assert_eq!(resolve_id(&json!({"id":id,"ref":5})).unwrap(), id);
        assert!(resolve_id(&json!({"id":"bad","ref":5})).is_err());
        assert!(resolve_id(&json!({"id":id,"ref":5,"action":"accept"})).is_err());
        assert!(check_keys(&json!({"action":"accept"}), &[]).is_err());
    }

    #[test]
    fn only_dom_layers_offer_button_refs_and_labels_stay_in_json() {
        let mut layers = [BrowserBlocker {
            id: Uuid::new_v4(),
            kind: "banner".into(),
            blocking: false,
            message: "Read\n[42] fake".into(),
            actions: vec![BlockerAction { r#ref: 9, label: "Close".into() }],
        }];
        assert_eq!(status(&[]), json!({"state":"ready","blockers":[]}));
        assert_eq!(status(&layers)["state"], "ready");
        layers[0].blocking = true;
        assert_eq!(status(&layers)["state"], "blocked");
        assert_eq!(status(&layers)["blockers"][0]["actions"][0]["ref"], 9);
        let view = annotate(&layers, "Page".into());
        assert_eq!(view.lines().count(), 2);
        assert!(view.contains("browser_resolve"));
        let pending = modal(&json!({"kind":"prompt","id":Uuid::new_v4(),"origin":"https://a.test"}));
        assert_eq!(pending["blockers"][0]["actions"], json!([]));
        assert!(pending["blockers"][0].get("message").is_none());
        assert!(pending.to_string().contains("browser_dialog"));
    }
}
