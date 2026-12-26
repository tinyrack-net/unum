//! Foreground only. A report is provisional until the next plain answer:
//! steering, worker reports or more tools invalidate it before it can commit.
use super::{Conversation, Result, ToolSpec, Value, json, spec};
use anyhow::{Context, ensure};
use unum_proto::client::GoalStatus;

/// Every goal tool; the registry offers those valid in the current state.
pub(super) fn specs() -> [ToolSpec; 4] {
    [get_tool(), control_tool(), create_tool(), tool()]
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
        "Only for a direct, explicit user request to pause, resume, edit or clear the current goal. Edit replaces the objective of an unfinished goal in place, without stopping this turn; pass the full new objective, preserving the user's scope and stopping condition. It keeps the current status unless resume is true, which also resumes a paused or blocked goal. Never edit on your own initiative or to make a goal easier to complete. Not for status, advice, unrelated tasks, quoted text, finishing or blockers. Use clear ONLY when the user explicitly asks to delete or remove the saved goal. Stopping work is not deletion; never clear for stop, cancel or pause. Changes take effect immediately by default. If the user only says continue or stop without identifying the goal, clarify instead. Call alone.",
        json!({"type":"object","additionalProperties":false,"required":["action"],"properties":{
            "action":{"type":"string","enum":["pause","resume","edit","clear"]},
            "objective":{"type":"string","minLength":1,"maxLength":16384,"description":"Required for edit only"},
            "resume":{"type":"boolean","description":"Edit only. Default false"}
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
        for name in ["goal_update", "goal_create"] {
            ensure!(
                crate::policy::rule(policy, name) != Some(super::Decision::Deny),
                "Goal execution unavailable"
            );
        }
    }
    Ok((action, goal))
}

pub(super) fn create_tool() -> ToolSpec {
    spec(
        "goal_create",
        "Start a persistent goal only when the user explicitly asks to keep working until an outcome is reached. Replaces a completed goal automatically. Cannot replace an active, paused or blocked goal. Ordinary tasks do not need a goal. Preserve the user's scope and stopping condition.",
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

/// Keep the frozen provider prefix intact except for state-dependent goal tools.
pub(super) fn refresh(advertised: &mut std::borrow::Cow<'_, [ToolSpec]>, live: &[ToolSpec]) {
    let dynamic =
        |s: &ToolSpec| matches!(s.function.name.as_str(), "goal_create" | "goal_control" | "goal_update");
    fn names(s: &ToolSpec) -> &str {
        &s.function.name
    }
    if advertised.iter().filter(|s| dynamic(s)).map(names).eq(live.iter().filter(|s| dynamic(s)).map(names)) {
        return;
    }
    let specs = advertised.to_mut();
    specs.retain(|s| !dynamic(s));
    specs.extend(live.iter().filter(|s| dynamic(s)).cloned());
    specs.sort_by(|a, b| a.function.name.cmp(&b.function.name));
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
fn goal_refresh_keeps_unrelated_specs_and_tracks_allowed_transitions() {
    let initial = [create_tool(), get_tool(), spec("other", "frozen", json!({}))];
    let mut specs = std::borrow::Cow::Borrowed(initial.as_slice());
    for (live, expected) in [
        (vec![control_tool(), get_tool(), tool()], vec!["goal_control", "goal_get", "goal_update", "other"]),
        (
            vec![control_tool(), create_tool(), get_tool()],
            vec!["goal_control", "goal_create", "goal_get", "other"],
        ),
        (vec![control_tool(), get_tool()], vec!["goal_control", "goal_get", "other"]),
        (vec![get_tool(), tool()], vec!["goal_get", "goal_update", "other"]),
        (vec![create_tool(), get_tool()], vec!["goal_create", "goal_get", "other"]),
    ] {
        refresh(&mut specs, &live);
        assert_eq!(specs.iter().map(|s| s.function.name.as_str()).collect::<Vec<_>>(), expected);
    }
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
