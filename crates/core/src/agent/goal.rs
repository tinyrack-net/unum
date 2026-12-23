//! Foreground only. A report is provisional until the next plain answer:
//! steering, worker reports or more tools invalidate it before it can commit.
use super::{Conversation, Result, ToolSpec, Value, json, spec};
use anyhow::{Context, ensure};
use unum_proto::client::GoalStatus;

pub(super) const REMINDER: &str = "The goal is still active. Continue the remaining work without replaying completed actions. Use goal_update for verified completion or a genuine blocker.";

pub(super) fn create_tool() -> ToolSpec {
    spec(
        "goal_create",
        "Start a persistent goal only when the user explicitly asks to keep working until an outcome is reached. Ordinary tasks do not need a goal. Preserve the user's scope and stopping condition.",
        json!({"type":"object","additionalProperties":false,"required":["objective"],"properties":{
            "objective":{"type":"string","minLength":1,"maxLength":16384}
        }}),
    )
}

pub(super) fn tool() -> ToolSpec {
    spec(
        "goal_update",
        "The goal continues across replies. Report completed only after verifying the full objective, or blocked if external intervention is required. Call alone, then give a final answer. More tools or new input invalidate the report.",
        json!({"type":"object","additionalProperties":false,"required":["status","reason"],"properties":{
            "status":{"type":"string","enum":["completed","blocked"]},
            "reason":{"type":"string","minLength":1,"maxLength":4096}
        }}),
    )
}

/// Replace only the goal tool in the frozen prefix, and only after a durable save.
pub(super) async fn create(
    conv: &Conversation,
    args: &Value,
    advertised: &mut std::borrow::Cow<'_, [ToolSpec]>,
) -> Result<()> {
    ensure!(args.as_object().is_some_and(|a| a.len() == 1), "Expected only objective");
    let objective = args["objective"].as_str().context("Expected objective text")?;
    let slot = advertised
        .to_mut()
        .iter_mut()
        .find(|s| s.function.name == "goal_create")
        .context("Goal creation unavailable")?;
    conv.create_goal(objective).await?;
    *slot = tool();
    Ok(())
}

#[derive(Default)]
pub(super) struct Run {
    report: Option<(GoalStatus, String)>,
    pub continuing: bool,
}

impl Run {
    pub fn reset(&mut self) {
        *self = Self::default();
    }

    pub fn report(&mut self, args: &Value, batch_len: usize) -> Result<String> {
        ensure!(batch_len == 1, "Call goal_update alone, after verifying the result");
        let status = match args["status"].as_str() {
            Some("completed") => GoalStatus::Completed,
            Some("blocked") => GoalStatus::Blocked,
            _ => anyhow::bail!("Expected completed or blocked"),
        };
        let reason = args["reason"].as_str().unwrap_or_default().trim();
        ensure!(
            args.as_object().is_some_and(|a| a.len() == 2)
                && !reason.is_empty()
                && reason.chars().count() <= 4096,
            "Expected only status and a reason (1–4096 characters)"
        );
        self.report = Some((status, reason.into()));
        Ok("Report accepted. Give the user your final answer now.".into())
    }

    pub async fn after_answer(&mut self, conv: &Conversation) -> Result<bool> {
        if let Some((status, reason)) = self.report.take() {
            conv.resolve_goal(status, reason).await?;
            return Ok(false);
        }
        self.continuing = conv.advance_goal().await?;
        Ok(self.continuing)
    }
}

#[test]
fn report_is_explicit_and_provisional() {
    let mut run = Run::default();
    let valid = json!({"status":"completed","reason":"verified"});
    assert!(run.report(&valid, 2).is_err());
    for bad in [
        json!({"status":"paused","reason":"wait"}),
        json!({"status":"completed","reason":" "}),
        json!({"status":"blocked","reason":"x","objective":"new"}),
    ] {
        assert!(run.report(&bad, 1).is_err());
    }
    assert!(run.report.is_none());
    run.report(&valid, 1).unwrap();
    assert!(run.report.is_some());
    run.reset();
    assert!(run.report.is_none());
}
