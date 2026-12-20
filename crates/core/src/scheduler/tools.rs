use super::*;
use crate::{
    agent::Turn,
    chat::Answer,
    llm::{FunctionSpec, ToolSpec},
    policy::{self, Decision},
};
use serde_json::Value;
use unum_proto::{client::RequestKind, features::Access};
const READ: [&str; 3] = ["schedule_list", "schedule_get", "schedule_history"];
const WRITE: [&str; 6] = [
    "schedule_create",
    "schedule_update",
    "schedule_pause",
    "schedule_resume",
    "schedule_delete",
    "schedule_run",
];
fn allowed(access: Access, name: &str) -> bool {
    (READ.contains(&name) && access != Access::Off) || (WRITE.contains(&name) && access == Access::ReadWrite)
}
pub async fn prepare(turn: &Turn<'_>, specs: &mut Vec<ToolSpec>) -> Result<String> {
    if turn.conv.unattended() {
        return Ok(
            "\nThis is a scheduled run. Do not create schedules. Report the outcome directly.\n".into()
        );
    }
    let access = settings(&turn.store.db).await?.access;
    let before = specs.len();
    for name in READ.into_iter().chain(WRITE) {
        if !allowed(access, name)
            || policy::decide(&turn.policy, name, None, false, false, &Value::Null) == Decision::Deny
        {
            continue;
        }
        let mut properties = json!({});
        let mut required = vec![];
        if !matches!(name, "schedule_list" | "schedule_create") {
            properties["id"] = json!({"type":"string"});
            required.push("id");
            if WRITE.contains(&name) {
                properties["revision"] = json!({"type":"integer"});
                required.push("revision");
            }
        }
        if matches!(name, "schedule_create" | "schedule_update") {
            properties["definition"] = json!({
              "type": "object",
              "properties": {
                "project_id": {"type":["string","null"],"description":"Project UUID or null for global. Defaults to this chat on create; updates preserve scope."},
                "name": {
                  "type": "string"
                },
                "trigger": {
                  "type": "object",
                  "properties": {
                    "frequency": {
                      "enum": [
                        "once",
                        "interval",
                        "daily",
                        "weekly",
                        "monthly"
                      ]
                    },
                    "timezone": {
                      "type": "string",
                      "description": "IANA zone"
                    },
                    "date": {
                      "type": "string",
                      "description": "YYYY-MM-DD first date"
                    },
                    "time": {
                      "type": "string",
                      "description": "HH:MM"
                    },
                    "weekdays": {
                      "type": "array",
                      "items": {
                        "type": "integer",
                        "minimum": 1,
                        "maximum": 7
                      }
                    },
                    "minutes": {
                      "type": "integer",
                      "minimum": 5
                    },
                    "last_day": {
                      "type": "boolean"
                    },
                    "until": {
                      "type": "string"
                    },
                    "count": {
                      "type": "integer"
                    }
                  },
                  "required": [
                    "frequency",
                    "date",
                    "time",
                    "timezone"
                  ]
                },
                "action": {
                  "type": "object",
                  "properties": {
                    "type": {
                      "enum": [
                        "agent",
                        "reminder",
                        "capsule"
                      ]
                    },
                    "prompt": {
                      "type": "string"
                    },
                    "message": {
                      "type": "string"
                    },
                    "name": {
                      "type": "string"
                    },
                    "tool": {"type":"string"},
                    "args": {
                      "type": "object"
                    }
                  },
                  "required": [
                    "type"
                  ]
                },
                "timeout_minutes": {
                  "type": "integer", "minimum": 0, "maximum": 60,
                  "description": "Agent or capsule run limit in minutes. 0 = unlimited (default on create). Omit on update to keep the current limit."
                },
                "notify": {
                  "enum": [
                    "always",
                    "failure",
                    "never"
                  ]
                }
              },
              "required": [
                "name",
                "action",
                "trigger",
                "notify"
              ]
            });
            required.push("definition");
        }
        let description = match name {
            "schedule_create" => {
                "Schedule an agent (prompt), reminder (message) or installed capsule (type: capsule, name, tool and args). Weekdays: Monday=1. Requires user confirmation."
            }
            "schedule_update" => "Replace the full task definition and restart its schedule.",
            "schedule_run" => "Run once now without shifting future runs.",
            "schedule_delete" => "Remove the task and run history.",
            "schedule_list" => "List all scheduled tasks, global and project.",
            "schedule_get" => "Read one task.",
            "schedule_history" => "Read recent task results.",
            "schedule_pause" => "Pause a task.",
            _ => "Resume a paused task.",
        };
        let parameters = json!({"type":"object", "properties":properties,
            "required":required, "additionalProperties":false});
        specs.push(ToolSpec {
            kind: "function",
            function: FunctionSpec { name: name.into(), description: description.into(), parameters },
        });
    }
    Ok(if specs.len() > before {
        format!(
            "\nServer time: {}. For scheduling confirm ambiguous time zones; never infer the user's time zone from server time. Each agent run starts fresh; write self-contained instructions, never include credentials. Mutations require a confirmation card.\n",
            chrono::Utc::now().to_rfc3339()
        )
    } else {
        String::new()
    })
}
pub async fn call(turn: &Turn<'_>, name: &str, args: &Value) -> Result<String> {
    let db = &turn.store.db;
    let scope = turn.project.map(|p| p.id);
    ensure!(
        !turn.conv.unattended() && allowed(settings(db).await?.access, name),
        "Scheduled tasks unavailable"
    );
    let decision = policy::decide(&turn.store.policy().await?, name, None, false, false, args);
    ensure!(decision != Decision::Deny, "Policy denies this action");
    let tasks = list(db).await?;
    let task = if matches!(name, "schedule_list" | "schedule_create") {
        None
    } else {
        let id: Uuid = serde_json::from_value(args["id"].clone())?;
        Some(tasks.iter().find(|t| t.id == id).context("Unknown task")?)
    };
    let write = WRITE.contains(&name);
    if write && let Some(t) = task {
        ensure!(args["revision"].as_i64() == Some(t.revision), "Task changed. Read again.")
    }
    let mut definition = None;
    let mut next = None;
    if matches!(name, "schedule_create" | "schedule_update") {
        let mut d: Definition = serde_json::from_value(args["definition"].clone())?;
        if args["definition"].get("project_id").is_none() {
            d.project_id = task.map_or(scope, |t| t.definition.project_id);
        }
        default_timeout(&mut d, task.map(|t| &t.definition));
        next = Some(validate(turn.server, &mut d).await?);
        definition = Some(d);
    }
    if write || decision == Decision::Ask {
        let title = definition
            .as_ref()
            .or_else(|| task.map(|t| &t.definition))
            .map(|d| d.name.as_str())
            .unwrap_or("Scheduled tasks");
        let summary = match &definition {
            Some(d) => {
                let t = &d.trigger;
                let repeat = match t.frequency {
                    Frequency::Once => "Once".to_string(),
                    Frequency::Interval => format!("Every {} minutes", t.minutes.unwrap()),
                    Frequency::Daily => "Daily".into(),
                    Frequency::Weekly => format!(
                        "Weekly on {}",
                        t.weekdays
                            .iter()
                            .map(|n| ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"][*n as usize - 1])
                            .collect::<Vec<_>>()
                            .join(", ")
                    ),
                    Frequency::Monthly if t.last_day => "Last day of each month".into(),
                    Frequency::Monthly => "Monthly".into(),
                };
                let limit = match (&d.action, d.timeout_minutes) {
                    (Action::Reminder { .. }, _) => String::new(),
                    (_, Some(0)) => " · No time limit".into(),
                    (_, minutes) => format!(" · Timeout: {} min", minutes.unwrap_or(15)),
                };
                format!(
                    "{} · {repeat} from {} {} · {}{limit}. Runs without an open chat under current permissions.",
                    d.name, t.date, t.time, t.timezone
                )
            }
            None => title.to_owned(),
        };
        let arguments = json!({
            "task":definition.as_ref().or_else(||task.map(|t|&t.definition)),
            "next_run":next.and_then(|t|chrono::DateTime::from_timestamp(t,0)),
            "id":task.map(|t|t.id)
        });
        let answer = turn
            .conv
            .ask(RequestKind::Approval {
                tool: name.into(),
                arguments,
                summary,
                action: Some(name.replace('_', " ")),
                remember_chat: false,
                remember_service: false,
            })
            .await;
        ensure!(matches!(answer, Some(Answer::Approved)), "User did not approve");
        ensure!(
            allowed(settings(db).await?.access, name)
                && policy::decide(&turn.store.policy().await?, name, None, false, false, args)
                    != Decision::Deny,
            "Access changed"
        );
    }
    if name == "schedule_list" {
        return Ok(serde_json::to_string(&tasks)?);
    }
    if name == "schedule_create" {
        let d = definition.unwrap();
        return Ok(create(db, &d, preview(&d.trigger)?[0]).await?.to_string());
    }
    let t = task.unwrap();
    if name == "schedule_get" {
        return Ok(serde_json::to_string(t)?);
    }
    if name == "schedule_history" {
        return Ok(serde_json::to_string(&history(db, t.id, 0).await?)?);
    }
    let op = if name == "schedule_update" { "edit" } else { &name[9..] };
    change(turn.server, t.id, Change { revision: t.revision, operation: op.into(), definition }).await?;
    Ok("Done".into())
}
