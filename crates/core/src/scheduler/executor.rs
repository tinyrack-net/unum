use super::*;
use crate::{chat, llm::LlmClient};
use unum_proto::client::{TranscriptItem, TurnModel};
async fn execute(app: &Arc<App>, id: &str, d: &Definition) -> Result<(&'static str, String)> {
    let deadline = timeout(d.timeout_minutes)?;
    let project = match d.project_id {
        Some(pid) => match app.projects.get(pid).await? {
            Some(p) => Some(p),
            None => return Ok(("blocked", "Project no longer exists".into())),
        },
        None => None,
    };
    let (text, model, script) = match &d.action {
        Action::Reminder { message } => return Ok(("succeeded", message.clone())),
        Action::Agent { prompt, model } => (prompt.clone(), model.clone(), None),
        Action::Capsule { name, tool, args, digest } => (
            format!("Run capsule: {name}"),
            None,
            Some((
                name.clone(),
                tool.clone(),
                args.clone(),
                digest.clone().context("Review the capsule before running")?,
            )),
        ),
    };
    let settings = app.store.llm().await?;
    let provider = settings.selected().context("Configure a default model")?;
    let conv = app.conversations.create_run(&d.name, d.project_id, true).await?;
    let profiles = app.store.agent_profiles().await?;
    let profile = profiles.resolve(None);
    let mut policy = app.store.policy().await?;
    crate::policy::restrict(&mut policy, &profile.permissions);
    let llm = if model.is_none() && script.is_none() {
        crate::api::profile_llm(app, profile, conv.id).await?
    } else {
        LlmClient::for_model(
            provider,
            &app.vault,
            conv.id,
            &app.models,
            model.clone().unwrap_or_else(|| provider.model.clone()),
            None,
        )
    };
    let route = TurnModel {
        agent_id: Some(profile.id),
        provider: llm.provider_id,
        model: llm.model.clone(),
        context_window: None,
        effort: None,
    };
    let deps = chat::TurnDeps {
        session: None,
        agent_id: profile.id,
        instructions: profile.instructions(),
        server: app.clone(),
        hub: app.hub.clone(),
        llm,
        runtime: app.runtime.clone(),
        store: app.store.clone(),
        policy,
        skills: app.skills.clone(),
        skill_access: app.store.skill_access().await,
        mcp: app.mcp.clone(),
        mcp_access: app.store.mcp_access().await,
        browsers: app.browsers.clone(),
        vault: app.vault.clone(),
        devices: app.devices.clone(),
        project,
    };
    chat::prepare_turn(&conv, text, None, route, true, vec![]).await?;
    sqlx::query("UPDATE scheduled_runs SET conversation=$1 WHERE id=$2")
        .bind(conv.id.to_string())
        .bind(id)
        .execute(&app.store.db.pool)
        .await?;
    app.store.db.changed("schedules");
    let fut = chat::execute_turn(conv.clone(), deps, None, script);
    tokio::pin!(fut);
    let result = if let Some(limit) = deadline {
        tokio::select! {
            r = &mut fut => r,
            _ = tokio::time::sleep(limit) => {
                conv.stop();
                let _ = fut.await;
                bail!("Execution timed out. Check for partial effects before retrying.")
            }
        }
    } else {
        fut.await
    };
    if conv.needs_attention() {
        return Ok((
            "needs_attention",
            "Approval or input required. Check for partial effects before running again.".into(),
        ));
    }
    if result? {
        return Ok(("cancelled", "Stopped".into()));
    }
    let output = conv
        .open()
        .items
        .into_iter()
        .rev()
        .find_map(|i| if let TranscriptItem::Assistant { text } = i { Some(text) } else { None })
        .context("No result returned")?;
    Ok(("succeeded", output))
}
pub(super) async fn run(app: Arc<App>, id: String, task: String, d: Definition) -> Result<()> {
    let (state, output) = execute(&app, &id, &d).await.unwrap_or_else(|e| ("failed", format!("{e:#}")));
    let bad = matches!(state, "failed" | "needs_attention" | "blocked");
    let notify = d.notify == Notify::Always || (bad && d.notify == Notify::Failure);
    let mut tx = app.store.db.pool.begin().await?;
    sqlx::query("UPDATE scheduled_runs SET state=$1,result=$2,finished_at=$3,unread=$4 WHERE id=$5")
        .bind(state)
        .bind(output.chars().take(32768).collect::<String>())
        .bind(now())
        .bind(i64::from(notify))
        .bind(id)
        .execute(&mut *tx)
        .await?;
    if state == "blocked" {
        sqlx::query("UPDATE scheduled_tasks SET state='blocked' WHERE id=$1")
            .bind(task)
            .execute(&mut *tx)
            .await?;
    } else if state != "cancelled" {
        sqlx::query(if bad {
            "UPDATE scheduled_tasks \
                 SET failures=failures+1, state=CASE \
                 WHEN failures>=4 \
                 AND state='active' \
                 THEN 'paused' \
                 ELSE state END \
                 WHERE id=$1"
        } else {
            "UPDATE scheduled_tasks \
                 SET failures=0 \
                 WHERE id=$1"
        })
        .bind(task)
        .execute(&mut *tx)
        .await?;
    }
    tx.commit().await?;
    app.store.db.changed("schedules");
    Ok(())
}
