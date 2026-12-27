//! Browser calls of a capsule refresh, held to the approved sites on both ends.
use super::*;

/// `access` checks the page, control destination and new address before acting. A
/// click, a selection or a wait can still end elsewhere, so check where the tab
/// really is before anything read from it is returned.
pub(crate) async fn call(turn: &Turn<'_>, name: &str, args: &Value) -> Result<String> {
    let Some(approval) = turn.refresh else { return super::call(turn, name, args).await };
    approval.tool(name)?;
    approval.check_dialogs()?;
    let output = super::call(turn, name, args).await;
    approval.check_dialogs()?;
    let output = output?;
    if name != "browser_close" {
        let mut tab = args.clone();
        if name == "browser_popup" {
            tab["tab"] = args["destination"].clone();
        }
        let browsers = turn.browsers.select(&tab).await?;
        let url = browsers.existing(turn.conv.id).await?.agent_url().await?;
        approval.page(browsers.profile, &reqwest::Url::parse(&url)?)?;
    }
    approval.check_dialogs()?;
    Ok(output)
}
