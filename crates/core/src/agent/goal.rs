//! Foreground only. A report is provisional until the next plain answer:
//! steering, worker reports or more tools invalidate it before it can commit.
use super::{Conversation, Result, ToolSpec, Value, json, spec};
use anyhow::{Context, ensure};
use unum_proto::client::GoalStatus;

/// Main-agent turns share one schema across all saved goal states.
pub(super) fn specs() -> [ToolSpec; 4] {
    [get_tool(), control_tool(), create_tool(), tool()]
}

pub(super) fn can_run(policy: &super::Policy) -> bool {
    ["goal_update", "goal_create"]
        .iter()
        .all(|name| crate::policy::rule(policy, name) != Some(super::Decision::Deny))
}

pub(super) fn user_specs(policy: &super::Policy) -> impl Iterator<Item = ToolSpec> {
    // A new goal must be able to report its outcome. Normal per-tool filtering follows.
    let runnable = can_run(policy);
    specs().into_iter().filter(move |s| runnable || s.function.name != "goal_create")
}

pub(super) fn get_tool() -> ToolSpec {
    spec(
        "goal_get",
        "Read the current conversation goal (including paused, blocked or completed), or null. No side effects.",
        json!({"type":"object","additionalProperties":false,"properties":{}}),
    )
}

pub(super) fn control_tool() -> ToolSpec {
    spec(
        "goal_control",
        "A separate request can be answered directly without changing the saved goal. To switch an unfinished goal and work on it now, pass action=edit, the full new objective and resume=true. Edit alone keeps the current status. Pause an active goal or resume a paused/blocked one. Clear only on explicit deletion request. Call alone.",
        json!({"type":"object","additionalProperties":false,"required":["action"],"properties":{
            "action":{"type":"string","enum":["pause","resume","edit","clear"]},
            "objective":{"type":"string","minLength":1,"maxLength":16384,"description":"Edit only: full new objective including the user's scope and stopping condition"},
            "resume":{"type":"boolean","description":"Edit only: true starts work on the new objective even if paused or blocked. Defaults to false (keep current status)"}
        }}),
    )
}

#[derive(Debug, PartialEq, Eq, serde::Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub(super) enum Action {
    Pause,
    Resume,
    Clear,
    Edit {
        objective: String,
        #[serde(default)]
        resume: bool,
    },
}

fn parse_control(args: &Value) -> Result<Action> {
    let action: Action = serde_json::from_value(args.clone())?;
    match &action {
        Action::Edit { objective, .. } => {
            crate::chat::validate_objective(objective).map_err(anyhow::Error::msg)?;
        }
        // Serde ignores unknown fields on internally tagged unit variants.
        _ => ensure!(args.as_object().is_some_and(|a| a.len() == 1), "Expected only action"),
    }
    Ok(action)
}

pub(super) fn validate_control(
    conv: &Conversation,
    args: &Value,
    policy: &super::Policy,
) -> Result<(Action, unum_proto::client::Goal)> {
    let action = parse_control(args)?;
    let goal = conv.current_goal().context("No goal to change")?;
    let resumable = matches!(goal.status, GoalStatus::Paused | GoalStatus::Blocked);
    let resuming = match &action {
        Action::Pause => {
            ensure!(goal.status == GoalStatus::Active, "Goal is not active");
            false
        }
        Action::Resume => {
            ensure!(resumable, "Goal is not resumable");
            true
        }
        Action::Edit { resume, .. } => {
            ensure!(goal.status != GoalStatus::Completed, "Goal is completed; start a new goal instead");
            *resume && resumable
        }
        Action::Clear => false,
    };
    if resuming {
        ensure!(can_run(policy), "Goal execution unavailable");
    }
    Ok((action, goal))
}

pub(super) fn create_tool() -> ToolSpec {
    spec(
        "goal_create",
        "Start a persistent goal at the user's request when no goal exists or the last one is completed. To switch an unfinished goal, use goal_control with action=edit and resume=true.",
        json!({"type":"object","additionalProperties":false,"required":["objective"],"properties":{
            "objective":{"type":"string","minLength":1,"maxLength":16384,"description":"Full objective including the user's scope and stopping condition"}
        }}),
    )
}

pub(super) fn tool() -> ToolSpec {
    spec(
        "goal_update",
        "Report on the saved active goal, not a side task. Completed means the entire saved objective has been verified; blocked means it needs external intervention. Call alone, then give a final answer. More tools or new input invalidate the report.",
        json!({"type":"object","additionalProperties":false,"required":["status","reason"],"properties":{
            "status":{"type":"string","enum":["completed","blocked"]},
            "reason":{"type":"string","minLength":1,"maxLength":4096,"description":"Evidence for the saved objective or the specific external dependency"}
        }}),
    )
}

pub(super) async fn create(conv: &Conversation, args: &Value) -> Result<()> {
    ensure!(args.as_object().is_some_and(|a| a.len() == 1), "Expected only objective");
    conv.create_goal(args["objective"].as_str().context("Expected objective text")?).await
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
fn creation_requires_reporting_permission() {
    let mut policy = super::Policy::default();
    assert_eq!(user_specs(&policy).count(), 4);
    policy.rules.insert("goal_update".into(), super::Decision::Deny);
    assert!(!can_run(&policy));
    assert!(!user_specs(&policy).any(|s| s.function.name == "goal_create"));
    assert!(user_specs(&policy).any(|s| s.function.name == "goal_control"));
}

#[test]
fn control_arguments_match_their_action() {
    assert_eq!(parse_control(&json!({"action":"pause"})).unwrap(), Action::Pause);
    for (args, resume) in [
        (json!({"action":"edit","objective":"next"}), false),
        (json!({"action":"edit","objective":"next","resume":true}), true),
    ] {
        assert_eq!(parse_control(&args).unwrap(), Action::Edit { objective: "next".into(), resume });
    }
    for bad in [
        json!({}),
        json!({"action":"replace"}),
        json!({"action":"edit"}),
        json!({"action":"edit","objective":"  "}),
        json!({"action":"edit","objective":"x".repeat(16_385)}),
        json!({"action":"edit","objective":"next","status":"completed"}),
        json!({"action":"resume","objective":"next"}),
        json!({"action":"clear","resume":true}),
    ] {
        assert!(parse_control(&bad).is_err(), "{bad}");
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
