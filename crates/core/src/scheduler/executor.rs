use super::*;
use crate::{chat, llm::LlmClient};
use unum_proto::client::{TranscriptItem, TurnModel};
type Admission = tokio::sync::watch::Receiver<bool>;
fn cancelled() -> (&'static str, String) {
    ("cancelled", "Account disabled".into())
}
async fn execute(
    app: &Arc<UserScope>,
    id: &str,
    d: &Definition,
    active: &Admission,
) -> Result<(&'static str, String)> {
    if !app.is_active() || active.has_changed()? {
        return Ok(cancelled());
    }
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
    let profiles = app.store.agent_profiles().await?;
    let profile = profiles.resolve(None);
    let own_model = model.is_none() && script.is_none() && profile.model.is_some();
    anyhow::ensure!(own_model || settings.selected().is_some(), "Configure a default model");
    let conv = app.conversations.create_run(&d.name, d.project_id, true).await?;
    let mut policy = app.store.policy().await?;
    crate::policy::restrict(&mut policy, &profile.permissions);
    let llm = if model.is_none() && script.is_none() {
        crate::api::profile_llm(app, profile, conv.id).await?
    } else {
        let (provider, default) = settings.selected().context("Configure a default model")?;
        LlmClient::for_model(
            provider,
            &app.vault,
            conv.id,
            &app.models,
            model.clone().unwrap_or_else(|| default.to_owned()),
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
        identity: crate::prompts::Identity::of(profile),
        instructions: profiles.instructions(profile),
        prompts: app.store.prompts().await?,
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
    if !app.is_active() || active.has_changed()? {
        return Ok(cancelled());
    }
    chat::prepare_turn(&conv, text, None, route, true, vec![]).await?;
    sqlx::query(
        "UPDATE scheduled_runs SET conversation=$1 WHERE id=$2 AND owner_id=$3 \
                 AND EXISTS (SELECT 1 FROM conversations WHERE owner_id=$3 AND id=$1 AND scheduled=1)",
    )
    .bind(conv.id.to_string())
    .bind(id)
    .bind(app.store.db.owner.to_string())
    .execute(&app.store.db.pool)
    .await?;
    app.store.db.changed("schedules");
    // A claim can race suspension. Always finish a prepared conversation,
    // including if the account has already been re-enabled.
    if !app.is_active() || active.has_changed()? {
        conv.stop();
    }
    let fut = chat::execute_turn(conv.clone(), deps, None, script);
    tokio::pin!(fut);
    let mut admission = active.clone();
    let timeout = async {
        match deadline {
            Some(limit) => tokio::time::sleep(limit).await,
            None => std::future::pending().await,
        }
    };
    let result = tokio::select! {
        r = &mut fut => r,
        _ = admission.changed() => {
            conv.stop();
            let _ = fut.await;
            return Ok(cancelled());
        }
        _ = timeout => {
            conv.stop();
            let _ = fut.await;
            bail!("Execution timed out. Check for partial effects before retrying.")
        }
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
pub(super) async fn run(
    app: Arc<UserScope>,
    id: String,
    task: String,
    d: Definition,
    active: Admission,
) -> Result<()> {
    let result = execute(&app, &id, &d, &active).await;
    let (state, output) = if !app.is_active() || active.has_changed()? {
        cancelled()
    } else {
        result.unwrap_or_else(|e| ("failed", format!("{e:#}")))
    };
    let bad = matches!(state, "failed" | "needs_attention" | "blocked");
    let notify = d.notify == Notify::Always || (bad && d.notify == Notify::Failure);
    let mut tx = app.store.db.pool.begin().await?;
    sqlx::query("UPDATE scheduled_runs SET state=$1,result=$2,finished_at=$3,unread=$4 WHERE id=$5 AND owner_id=$6 AND task_id=$7")
        .bind(state)
        .bind(output.chars().take(32768).collect::<String>())
        .bind(now())
        .bind(i64::from(notify))
        .bind(id)
        .bind(app.store.db.owner.to_string())
        .bind(&task)
        .execute(&mut *tx)
        .await?;
    if state == "blocked" {
        sqlx::query("UPDATE scheduled_tasks SET state='blocked' WHERE id=$1 AND owner_id=$2")
            .bind(task)
            .bind(app.store.db.owner.to_string())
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
                 WHERE id=$1 AND owner_id=$2"
        } else {
            "UPDATE scheduled_tasks \
                 SET failures=0 \
                 WHERE id=$1 AND owner_id=$2"
        })
        .bind(task)
        .bind(app.store.db.owner.to_string())
        .execute(&mut *tx)
        .await?;
    }
    tx.commit().await?;
    app.store.db.changed("schedules");
    Ok(())
}
