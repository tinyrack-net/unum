//! Personal data only. A Capsule has no turn, interactive approvals or generic dispatcher.
use crate::{
    App, features,
    policy::{self, Decision, Policy},
    scheduler, skill_tools,
};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use unum_proto::{client::TranscriptItem, features::Access, skills::SkillAccess};
use uuid::Uuid;

const READ: &[&str] = &[
    "notes_search",
    "notes_read",
    "project_list",
    "conversation_list",
    "conversation_read",
    "archive_list",
    "archive_read",
    "skill_list",
    "skill_tree",
    "skill_read",
    "schedule_list",
    "schedule_history",
    "file_list",
    "file_read",
];
const WRITE: &[&str] = &["notes_write", "notes_delete", "project_rename"];
const UNAVAILABLE: &str = "unavailable personal tool";

pub(super) fn is_read(name: &str) -> bool {
    READ.contains(&name)
}

fn permitted(policy: &Policy, write: bool, name: &str, args: &Value) -> bool {
    let auto = |n| policy::decide(policy, n, None, false, false, args) == Decision::Auto;
    (is_read(name) || (write && WRITE.contains(&name)))
        && auto(name)
        && match name {
            "notes_delete" => auto("notes_write"),
            "archive_read" => auto("conversation_read"),
            "archive_list" => auto("conversation_list"),
            _ => true,
        }
}

fn enabled(name: &str, notes: Access, schedules: Access) -> bool {
    match name {
        "notes_search" | "notes_read" => notes != Access::Off,
        "notes_write" | "notes_delete" => notes == Access::ReadWrite,
        "schedule_list" | "schedule_history" => schedules != Access::Off,
        _ => true,
    }
}

pub(super) async fn names(app: &App, policy: &Policy, write: bool) -> Result<Vec<String>> {
    let notes = app.store.features().await?.notes;
    let schedules = scheduler::settings(&app.store.db).await?.access;
    Ok(READ
        .iter()
        .chain(WRITE)
        .copied()
        .filter(|name| permitted(policy, write, name, &Value::Null) && enabled(name, notes, schedules))
        .map(str::to_owned)
        .collect())
}

fn id(args: &Value) -> Result<Uuid> {
    Ok(serde_json::from_value(args["id"].clone())?)
}

fn number(args: &Value, key: &str, default: usize) -> Result<usize> {
    Ok(match args.get(key) {
        Some(n) => serde_json::from_value(n.clone())?,
        None => default,
    })
}

fn messages(items: Vec<TranscriptItem>, start: usize) -> Value {
    let items: Vec<_> = items
        .into_iter()
        .filter_map(|item| {
            let (role, text) = match item {
                TranscriptItem::User { text, .. } => ("user", text),
                TranscriptItem::Assistant { text } => ("assistant", text),
                _ => return None,
            };
            Some(json!({"role":role,"text":text}))
        })
        .collect();
    json!({"items":items,"before":(start > 0).then_some(start)})
}

async fn transcript(app: &App, args: &Value, archived: bool) -> Result<Value> {
    let id = id(args)?;
    let limit = number(args, "limit", 50)?;
    ensure!((1..=200).contains(&limit), "limit must be 1..200");
    if archived {
        let mut items = app.conversations.archived_items(id).await?.context("archive not found")?;
        items.truncate(number(args, "before", items.len())?);
        let start = items.len().saturating_sub(limit);
        return Ok(messages(items.split_off(start), start));
    }
    // The chat page API requires an exclusive cursor even for the latest page.
    // Don't open a socket, instantiate a runtime or mark anything as read.
    let count = sqlx::query_scalar::<_, Option<i64>>(
        "SELECT item_count FROM conversations WHERE id=$1 AND archived_at IS NULL AND scheduled=0",
    )
    .bind(id.to_string())
    .fetch_optional(&app.store.db.pool)
    .await?
    .context("conversation not found")?;
    let end = match count {
        Some(n) => usize::try_from(n)?,
        None => {
            // Legacy rows store the entire transcript in a JSON array.
            let raw = sqlx::query_scalar::<_, String>(
                "SELECT items FROM conversations WHERE id=$1 AND archived_at IS NULL AND scheduled=0",
            )
            .bind(id.to_string())
            .fetch_one(&app.store.db.pool)
            .await?;
            serde_json::from_str::<Vec<serde::de::IgnoredAny>>(&raw)?.len()
        }
    };
    let before = number(args, "before", end)?.min(end);
    let mut page = app.conversations.transcript(id, before, limit).await?.context("conversation changed")?;
    // The UI expands to whole turns, but a Capsule page must respect its limit.
    let skip = page.items.len().saturating_sub(limit);
    Ok(messages(page.items.split_off(skip), page.item_start + skip))
}

pub(super) async fn call(app: &App, policy: &Policy, write: bool, name: &str, args: Value) -> Result<Value> {
    ensure!(permitted(policy, write, name, &args), UNAVAILABLE);
    ensure!(args.is_object() && args.to_string().len() <= 64 * 1024, "invalid personal tool arguments");
    let db = &app.store.db;
    let current = app.store.policy().await?;
    ensure!(permitted(&current, write, name, &args), UNAVAILABLE);
    match name {
        "notes_search" | "notes_read" | "notes_write" | "notes_delete" => {
            features::personal_note(app, name, &args).await
        }
        "project_list" => Ok(json!(app.projects.list().await?)),
        "project_rename" => {
            let title = args["name"].as_str().context("name required")?;
            Ok(json!(app.projects.rename(id(&args)?, title).await?.context("project not found")?))
        }
        "conversation_list" => Ok(json!(app.conversations.list().await?)),
        "archive_list" => Ok(json!(app.conversations.archived().await?.conversations)),
        "conversation_read" | "archive_read" => transcript(app, &args, name == "archive_read").await,
        "skill_list" => Ok(json!(
            app.skills
                .list()
                .await?
                .into_iter()
                .filter(|s| s.enabled)
                .map(|s| json!({"name":s.name,"description":s.description,"revision":s.revision}))
                .collect::<Vec<_>>()
        )),
        "skill_tree" | "skill_read" => {
            Ok(Value::String(skill_tools::call(&app.skills, SkillAccess::Read, name, &args).await?))
        }
        "schedule_list" | "schedule_history" => {
            ensure!(scheduler::settings(db).await?.access != Access::Off, UNAVAILABLE);
            // Never serialize action definitions, prompts, run outputs or notification destinations.
            if name == "schedule_history" {
                let offset = i64::try_from(number(&args, "offset", 0)?)?;
                return Ok(Value::Array(scheduler::history(db,id(&args)?,offset).await?.into_iter().map(|r| json!({
                    "id":r.id,"state":r.state,"scheduled_at":r.scheduled_at,"started_at":r.started_at,
                    "finished_at":r.finished_at,"manual":r.manual
                })).collect()));
            }
            Ok(Value::Array(scheduler::list(db).await?.into_iter().map(|t| json!({
                "id":t.id,"name":t.definition.name,"project_id":t.definition.project_id,
                "trigger":t.definition.trigger,"state":t.state,"next_at":t.next_at,"last_state":t.last_state
            })).collect()))
        }
        "file_list" => Ok(json!(app.attachments.timeline().await?.transfers)),
        "file_read" => {
            let id = id(&args)?;
            // Only published personal files, never drafts, staged outputs or arbitrary object keys.
            let chat = sqlx::query_scalar::<_, String>(
                "SELECT conversation_id FROM file_transfers WHERE file_id=$1 LIMIT 1",
            )
            .bind(id.to_string())
            .fetch_optional(&db.pool)
            .await?
            .context("file not found")?;
            Ok(Value::String(
                app.attachments.read_text(chat.parse()?, id, number(&args, "offset", 0)?).await?,
            ))
        }
        _ => bail!(UNAVAILABLE),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn writes_need_post_and_auto() {
        for &name in WRITE {
            let mut p = Policy::default();
            assert!(!permitted(&p, false, name, &Value::Null));
            assert!(permitted(&p, true, name, &Value::Null));
            for d in [Decision::Ask, Decision::Deny] {
                p.rules.insert(name.into(), d);
                assert_eq!(permitted(&p, true, name, &Value::Null), d == Decision::Ask);
            }
        }
        assert!(!enabled("notes_delete", Access::Read, Access::ReadWrite));
        assert!(!enabled("notes_read", Access::Off, Access::ReadWrite));
        assert!(!enabled("schedule_list", Access::ReadWrite, Access::Off));
        for name in ["schedule_run", "skill_write", "request_credential", "env_exec"] {
            assert!(!permitted(&Policy::default(), true, name, &Value::Null));
        }
    }
    #[test]
    fn transcript_is_text_only() {
        let items = vec![
            TranscriptItem::User { text: "u".into(), route: None, attachments: vec![] },
            TranscriptItem::Summary { id: Uuid::nil(), text: "hidden".into() },
            TranscriptItem::Thought { seconds: 1 },
            TranscriptItem::Assistant { text: "a".into() },
        ];
        assert_eq!(
            messages(items, 0),
            json!({"items":[{"role":"user","text":"u"},{"role":"assistant","text":"a"}],"before":null})
        );
    }
}
