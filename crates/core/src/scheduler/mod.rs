mod calendar;
mod executor;
#[cfg(test)]
mod tests;
pub(crate) mod tools;
use crate::{UserScope, db::Db};
use anyhow::{Context, Result, bail, ensure};
use calendar::Calendar;
use serde_json::json;
use sqlx::{Any, Row, Transaction};
use std::sync::Arc;
use unum_proto::schedules::*;
use uuid::Uuid;
fn now() -> i64 {
    crate::chat::now() as i64
}
fn decode(row: &sqlx::any::AnyRow) -> Result<Definition> {
    Ok(serde_json::from_str(&row.try_get::<String, _>("definition")?)?)
}
pub async fn settings(db: &Db) -> Result<Settings> {
    let r = sqlx::query(
        "SELECT COALESCE(s.enabled,1),COALESCE(s.access_mode,'read_write') \
        FROM accounts a LEFT JOIN scheduler_settings s ON s.owner_id=a.id WHERE a.id=$1",
    )
    .bind(db.owner.to_string())
    .fetch_one(&db.pool)
    .await?;
    Ok(Settings {
        enabled: r.try_get::<i64, _>(0)? != 0,
        access: serde_json::from_value(json!(r.try_get::<String, _>(1)?))?,
    })
}
pub async fn configure(db: &Db, s: &Settings) -> Result<()> {
    let result = sqlx::query(
        "INSERT INTO scheduler_settings(enabled,access_mode,owner_id) VALUES($1,$2,$3) \
         ON CONFLICT(owner_id) DO UPDATE SET enabled=excluded.enabled,access_mode=excluded.access_mode \
         WHERE scheduler_settings.enabled<>excluded.enabled OR scheduler_settings.access_mode<>excluded.access_mode",
    )
    .bind(i64::from(s.enabled))
    .bind(serde_json::to_value(s.access)?.as_str().unwrap())
    .bind(db.owner.to_string())
    .execute(&db.pool)
    .await?;
    if result.rows_affected() > 0 {
        db.changed("schedules");
    }
    Ok(())
}
#[derive(serde::Serialize, serde::Deserialize)]
struct TaskCursor {
    created_at: i64,
    id: Uuid,
    state: Option<String>,
    q: String,
}

#[derive(Default)]
pub(super) struct TaskRequest {
    id: Option<Uuid>,
    q: String,
    state: Option<String>,
    after: Option<TaskCursor>,
    limit: u32,
}

impl TryFrom<IndexQuery> for TaskRequest {
    type Error = anyhow::Error;
    fn try_from(query: IndexQuery) -> Result<Self> {
        use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
        let limit = query.limit.unwrap_or(30);
        let q = query.q.unwrap_or_default().trim().to_lowercase();
        let state = query.state;
        ensure!((1..=100).contains(&limit) && q.len() <= 512 && !q.contains('\0'), "Invalid schedule query");
        ensure!(
            matches!(state.as_deref(), None | Some("active" | "paused" | "completed" | "blocked")),
            "Invalid schedule state"
        );
        let after = if let Some(token) = query.cursor {
            let cursor: TaskCursor = serde_json::from_slice(&URL_SAFE_NO_PAD.decode(token)?)?;
            ensure!(query.id.is_none() && cursor.state == state && cursor.q == q, "Invalid schedule cursor");
            Some(cursor)
        } else {
            None
        };
        Ok(Self { id: query.id, q, state, after, limit })
    }
}

// The agent's schedule_list contract still returns all tasks.
pub async fn list(db: &Db) -> Result<Vec<Task>> {
    Ok(task_page(db, TaskRequest { limit: u32::MAX, ..Default::default() }).await?.0)
}

pub(super) async fn task_page(db: &Db, request: TaskRequest) -> Result<(Vec<Task>, Option<String>)> {
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    let TaskRequest { id, q, state, after, limit } = request;
    let name_match = if db.sqlite {
        "instr(lower(json_extract(definition,'$.name')), $4)>0"
    } else {
        "strpos(lower(definition::jsonb->>'name'), $4)>0"
    };
    // Bound the candidate set before computing per-task run summaries.
    let sql = format!(
        "SELECT t.*, \
        COALESCE((SELECT state FROM scheduled_runs WHERE owner_id=t.owner_id AND task_id=t.id \
                  AND state IN ('queued','running') LIMIT 1), \
                 (SELECT state FROM scheduled_runs WHERE owner_id=t.owner_id AND task_id=t.id \
                  ORDER BY sequence DESC LIMIT 1)) AS last_state, \
        (SELECT count(*) FROM scheduled_runs WHERE owner_id=t.owner_id AND task_id=t.id AND unread=1) AS unread \
        FROM (SELECT * FROM scheduled_tasks WHERE owner_id=$1 \
              AND (CAST($2 AS TEXT) IS NULL OR id=$2) AND (CAST($3 AS TEXT) IS NULL OR state=$3) \
              AND ($4='' OR {name_match}) \
              AND (created_at,id)<($5,$6) ORDER BY created_at DESC,id DESC LIMIT $7) t \
        ORDER BY t.created_at DESC,t.id DESC"
    );
    let mut rows = sqlx::query(sqlx::AssertSqlSafe(sql))
        .bind(db.owner.to_string())
        .bind(id.map(|v| v.to_string()))
        .bind(state.as_deref())
        .bind(&q)
        .bind(after.as_ref().map_or(i64::MAX, |c| c.created_at))
        .bind(after.as_ref().map_or_else(|| "~".to_owned(), |c| c.id.to_string()))
        .bind(i64::from(limit) + 1)
        .fetch_all(&db.pool)
        .await?;
    let next = if rows.len() > limit as usize {
        rows.pop();
        let last = rows.last().context("Empty schedule page")?;
        Some(URL_SAFE_NO_PAD.encode(serde_json::to_vec(&TaskCursor {
            created_at: last.try_get("created_at")?,
            id: last.try_get::<String, _>("id")?.parse()?,
            state,
            q,
        })?))
    } else {
        None
    };
    let tasks = rows
        .iter()
        .map(|r| {
            Ok(Task {
                id: r.try_get::<String, _>("id")?.parse()?,
                definition: decode(r)?,
                revision: r.try_get("revision")?,
                state: r.try_get("state")?,
                next_at: r.try_get("next_at")?,
                occurrences: r.try_get("occurrences")?,
                last_state: r.try_get("last_state")?,
                unread: r.try_get("unread")?,
            })
        })
        .collect::<Result<Vec<_>>>()?;
    Ok((tasks, next))
}
pub async fn history(db: &Db, id: Uuid, offset: i64) -> Result<Vec<Run>> {
    run_page(db, id, None, offset, 30).await
}

pub(super) async fn run_page(
    db: &Db,
    id: Uuid,
    before: Option<i64>,
    offset: i64,
    limit: u32,
) -> Result<Vec<Run>> {
    let rows = sqlx::query(
        "SELECT id,sequence,revision,slot,scheduled_at,state,started_at,finished_at,result,conversation \
         FROM scheduled_runs WHERE task_id=$1 AND owner_id=$2 AND sequence<$3 \
         ORDER BY sequence DESC LIMIT $4 OFFSET $5",
    )
    .bind(id.to_string())
    .bind(db.owner.to_string())
    .bind(before.unwrap_or(i64::MAX))
    .bind(i64::from(limit))
    .bind(offset.max(0))
    .fetch_all(&db.pool)
    .await?;
    rows.iter()
        .map(|r| {
            Ok(Run {
                sequence: r.try_get("sequence")?,
                id: r.try_get::<String, _>("id")?.parse()?,
                revision: r.try_get("revision")?,
                manual: r.try_get::<Option<i64>, _>("slot")?.is_none(),
                scheduled_at: r.try_get("scheduled_at")?,
                state: r.try_get("state")?,
                started_at: r.try_get("started_at")?,
                finished_at: r.try_get("finished_at")?,
                result: r.try_get("result")?,
                conversation: r.try_get("conversation")?,
            })
        })
        .collect()
}
pub fn preview(t: &Trigger) -> Result<Vec<i64>> {
    let c = Calendar::parse(t)?;
    let mut from = now();
    let mut out = vec![];
    for _ in 0..t.count.unwrap_or(3).min(3) {
        let Some(at) = c.next(from)? else { break };
        out.push(at);
        from = at + 1;
    }
    ensure!(!out.is_empty(), "Choose a future schedule");
    Ok(out)
}
fn timeout(minutes: Option<i64>) -> Result<Option<std::time::Duration>> {
    match minutes.unwrap_or(15) {
        0 => Ok(None),
        n @ 1..=60 => Ok(Some(std::time::Duration::from_secs(n as u64 * 60))),
        _ => bail!("Timeout must be 0 (unlimited) or 1–60 minutes"),
    }
}

fn default_timeout(d: &mut Definition, previous: Option<&Definition>) {
    if d.timeout_minutes.is_none() {
        d.timeout_minutes = Some(previous.map_or(0, |old| old.timeout_minutes.unwrap_or(15)));
    }
}

pub async fn validate(app: &UserScope, d: &mut Definition) -> Result<i64> {
    ensure!(!d.name.trim().is_empty() && d.name.len() <= 256, "Enter a task name");
    timeout(d.timeout_minutes)?;
    ensure!((0..=525600).contains(&d.grace_minutes.unwrap_or(60)), "Invalid grace period");
    if let Some(id) = d.project_id {
        ensure!(app.projects.get(id).await?.is_some(), "Project unavailable");
    }
    let text = match &mut d.action {
        Action::Agent { prompt, model } => {
            ensure!(
                model.as_ref().is_none_or(|m| !m.trim().is_empty()
                    && m.len() <= 512
                    && !m.chars().any(char::is_control)),
                "Invalid model"
            );
            prompt
        }
        Action::Reminder { message } => message,
        Action::Capsule { name, tool, args, digest } => {
            ensure!(
                args.is_object() && args.to_string().len() <= 32768,
                "Capsules require JSON object arguments"
            );
            *digest = Some(app.runtime.schedule_digest(name, tool.as_deref(), args).await?);
            name
        }
    };
    ensure!(!text.trim().is_empty() && text.len() <= 32768, "Enter instructions (up to 32 KiB)");
    Ok(preview(&d.trigger)?[0])
}
pub async fn create(db: &Db, d: &Definition, next: i64) -> Result<Uuid> {
    let mut d = d.clone();
    default_timeout(&mut d, None);
    let id = Uuid::new_v4();
    let inserted = sqlx::query(
        "INSERT INTO scheduled_tasks(id, definition, state, revision, next_at, created_at, updated_at, owner_id) \
                 SELECT $1, $2, 'active', 1, $3, $4, $5, $6 \
                 WHERE CAST($7 AS TEXT) IS NULL OR EXISTS (SELECT 1 FROM projects WHERE id=$7 AND owner_id=$6)",
    )
    .bind(id.to_string())
    .bind(serde_json::to_string(&d)?)
    .bind(next)
    .bind(now())
    .bind(now())
    .bind(db.owner.to_string())
    .bind(d.project_id.map(|id|id.to_string()))
    .execute(&db.pool)
    .await?;
    ensure!(inserted.rows_affected() == 1, "Project unavailable");
    db.changed("schedules");
    Ok(id)
}
async fn enqueue(
    tx: &mut Transaction<'_, Any>,
    task: (&str, i64),
    d: &Definition,
    at: i64,
    manual: bool,
    owner: Uuid,
    skip: Option<&str>,
) -> Result<()> {
    sqlx::query(
        "INSERT INTO scheduled_runs(id, task_id, revision, definition, scheduled_at, slot, state, result, finished_at, owner_id) \
                     VALUES($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)",
    )
    .bind(Uuid::new_v4().to_string())
    .bind(task.0)
    .bind(task.1)
    .bind(serde_json::to_string(d)?)
    .bind(at)
    .bind((!manual).then_some(at))
    .bind(if skip.is_some() { "skipped" } else { "queued" })
    .bind(skip.unwrap_or(""))
    .bind(skip.map(|_|now()))
    .bind(owner.to_string())
    .execute(&mut **tx).await?;
    Ok(())
}
pub async fn change(app: &UserScope, id: Uuid, mut req: Change) -> Result<()> {
    let db = &app.store.db;
    let key = id.to_string();
    let op = req.operation.as_str();
    let edited = if op == "edit" {
        let d = req.definition.as_mut().context("Missing definition")?;
        let previous_digest = match &d.action {
            Action::Capsule { digest, .. } => digest.clone(),
            _ => None,
        };
        let next = validate(app, d).await?;
        if let Action::Capsule { digest, .. } = &d.action
            && previous_digest.is_some()
        {
            ensure!(*digest == previous_digest, "Capsule changed. Review its new version first.");
        }
        Some(next)
    } else {
        None
    };
    let mut tx = db.pool.begin().await?;
    let r = sqlx::query("SELECT * FROM scheduled_tasks WHERE id=$1 AND revision=$2 AND owner_id=$3")
        .bind(&key)
        .bind(req.revision)
        .bind(db.owner.to_string())
        .fetch_optional(&mut *tx)
        .await?
        .context("Task changed. Refresh and try again.")?;
    let d = decode(&r)?;
    if let Some(edit) = &req.definition {
        ensure!(edit.project_id == d.project_id, "Duplicate this task to change its scope");
    }
    let state = r.try_get::<String, _>("state")?;
    let busy = sqlx::query(
        "SELECT state,conversation FROM scheduled_runs WHERE task_id=$1 AND owner_id=$2 AND state IN ('running','queued')",
    )
    .bind(&key)
    .bind(db.owner.to_string())
    .fetch_optional(&mut *tx)
    .await?;
    let mut cleanup = vec![];
    if op == "delete" {
        cleanup = sqlx::query_scalar::<_, String>(
            "SELECT c.id \
                 FROM conversations c \
                 JOIN scheduled_runs r ON c.id=r.conversation AND c.owner_id=r.owner_id \
                 WHERE r.task_id=$1 AND r.owner_id=$2 \
                 AND c.scheduled=1",
        )
        .bind(&key)
        .bind(db.owner.to_string())
        .fetch_all(&mut *tx)
        .await?;
    }
    if op == "stop" {
        let busy = busy.context("Not running")?;
        if let Some(cid) = busy.try_get::<Option<String>, _>("conversation")? {
            tx.commit().await?;
            app.conversations.current(cid.parse()?).context("Already stopped")?.stop();
            return Ok(());
        }
        ensure!(
            sqlx::query(
                "UPDATE scheduled_runs \
                 SET state='cancelled', finished_at=$1 \
                 WHERE task_id=$2 AND owner_id=$3 \
                 AND state='queued'"
            )
            .bind(now())
            .bind(&key)
            .bind(db.owner.to_string())
            .execute(&mut *tx)
            .await?
            .rows_affected()
                == 1,
            "Starting, try again"
        );
    } else if op == "read" {
        if sqlx::query("UPDATE scheduled_runs SET unread=0 WHERE task_id=$1 AND owner_id=$2 AND unread<>0")
            .bind(&key)
            .bind(db.owner.to_string())
            .execute(&mut *tx)
            .await?
            .rows_affected()
            == 0
        {
            return Ok(());
        }
    } else {
        ensure!(busy.is_none(), "Stop the current run first");
        let changed = match op {
            "run" => {
                ensure!(
                    sqlx::query_scalar::<_, i64>("SELECT COALESCE(s.enabled,1) FROM accounts a LEFT JOIN scheduler_settings s ON s.owner_id=a.id WHERE a.id=$1 AND a.status='active'")
                        .bind(db.owner.to_string())
                        .fetch_one(&mut *tx)
                        .await?
                        == 1,
                    "Scheduled tasks are disabled"
                );
                ensure!(app.is_active(), "Account disabled");
                enqueue(&mut tx, (&key, req.revision), &d, now(), true, db.owner, None).await?;
                1
            }
            "delete" => {
                sqlx::query("DELETE FROM scheduled_tasks WHERE id=$1 AND revision=$2 AND owner_id=$3")
                    .bind(&key)
                    .bind(req.revision)
                    .bind(db.owner.to_string())
                    .execute(&mut *tx)
                    .await?
                    .rows_affected()
            }
            "edit" => {
                let next = edited.unwrap();
                let edit = req.definition.as_mut().unwrap();
                default_timeout(edit, Some(&d));
                let data = serde_json::to_string(edit)?;
                sqlx::query(
                    "UPDATE scheduled_tasks \
                                 SET definition=$1, next_at=$2, state=$3, occurrences=0, failures=0, revision=revision+1, updated_at=$4 \
                                 WHERE id=$5 \
                                 AND revision=$6 AND owner_id=$7",
                )
                .bind(data)
                .bind(next)
                .bind(if state == "paused" { "paused" } else { "active" })
                .bind(now())
                .bind(&key)
                .bind(req.revision)
                .bind(db.owner.to_string())
                .execute(&mut *tx).await?.rows_affected()
            }
            "pause" | "resume" => {
                let pause = op == "pause";
                ensure!(state != "completed" && pause == (state == "active"), "Invalid task state");
                let next = if pause { r.try_get("next_at")? } else { preview(&d.trigger)?[0] };
                sqlx::query(
                    "UPDATE scheduled_tasks \
                 SET state=$1, next_at=$2, revision=revision+1, failures=0, updated_at=$3 \
                 WHERE id=$4 \
                 AND revision=$5 AND owner_id=$6",
                )
                .bind(if pause { "paused" } else { "active" })
                .bind(next)
                .bind(now())
                .bind(&key)
                .bind(req.revision)
                .bind(db.owner.to_string())
                .execute(&mut *tx)
                .await?
                .rows_affected()
            }
            _ => bail!("Unknown operation"),
        };
        ensure!(changed == 1, "Task changed")
    }
    tx.commit().await?;
    db.changed("schedules");
    for cid in cleanup {
        app.conversations.delete_scheduled(cid.parse()?).await?;
    }
    Ok(())
}
fn expired(d: &Definition, at: i64, time: i64) -> bool {
    let grace = d.grace_minutes.map(|m| m * 60).unwrap_or(match d.action {
        Action::Reminder { .. } if d.trigger.frequency == Frequency::Once => i64::MAX,
        Action::Capsule { .. } => 60,
        _ => 3600,
    });
    // Small tolerance for the polling interval, even with missed runs disabled.
    time - at > grace.max(5)
}
async fn collect(db: &Db, time: i64) -> Result<()> {
    let rows = sqlx::query(
        "SELECT t.* FROM scheduled_tasks t JOIN accounts a ON a.id=t.owner_id \
         LEFT JOIN scheduler_settings s ON s.owner_id=t.owner_id \
         WHERE a.status='active' AND COALESCE(s.enabled,1)=1 AND t.state='active' \
         AND t.next_at<=$1 ORDER BY t.next_at LIMIT 100",
    )
    .bind(time)
    .fetch_all(&db.pool)
    .await?;
    for r in rows {
        let db = db.scoped(r.try_get::<String, _>("owner_id")?.parse()?);
        let d = decode(&r)?;
        let id = r.try_get::<String, _>("id")?;
        let revision = r.try_get("revision")?;
        let first = r.try_get("next_at")?;
        let (at, n, next) = Calendar::parse(&d.trigger)?.due(first, time, r.try_get("occurrences")?)?;
        let mut tx = db.pool.begin().await?;
        if sqlx::query(
            "UPDATE scheduled_tasks \
                 SET next_at=$1, state=$2, occurrences=occurrences+$3 \
                 WHERE id=$4 \
                 AND revision=$5 AND next_at=$6 AND owner_id=$7 \
                 AND EXISTS (SELECT 1 FROM accounts a LEFT JOIN scheduler_settings s ON s.owner_id=a.id \
                     WHERE a.id=$7 AND a.status='active' AND COALESCE(s.enabled,1)=1) \
                 AND state='active'",
        )
        .bind(next.unwrap_or(0))
        .bind(if next.is_some() { "active" } else { "completed" })
        .bind(n)
        .bind(&id)
        .bind(revision)
        .bind(first)
        .bind(db.owner.to_string())
        .execute(&mut *tx)
        .await?
        .rows_affected()
            == 0
        {
            continue;
        }
        let busy =
            sqlx::query("SELECT id FROM scheduled_runs WHERE task_id=$1 AND owner_id=$2 AND state IN ('running','queued')")
                .bind(&id)
                .bind(db.owner.to_string())
                .fetch_optional(&mut *tx)
                .await?
                .is_some();
        let skip = if busy {
            Some("Previous run still active")
        } else if expired(&d, at, time) {
            Some("Missed execution window")
        } else {
            None
        };
        enqueue(&mut tx, (&id, revision), &d, at, false, db.owner, skip).await?;
        tx.commit().await?;
        db.changed("schedules");
    }
    Ok(())
}
// Recovery is global, but resource events must go only to affected owners.
async fn recover(db: &Db) -> Result<()> {
    let owners = sqlx::query_scalar::<_,String>(
        "UPDATE scheduled_runs \
         SET state='interrupted', finished_at=$1, unread=1, result='Server restarted. Check for partial effects before retrying.' \
         WHERE state='running' RETURNING owner_id",
    ).bind(now()).fetch_all(&db.pool).await?;
    for owner in owners.into_iter().collect::<std::collections::HashSet<_>>() {
        db.scoped(owner.parse()?).changed("schedules");
    }
    Ok(())
}
async fn queued(db: &Db) -> Result<Option<sqlx::any::AnyRow>> {
    Ok(sqlx::query(
        "SELECT r.* FROM scheduled_runs r JOIN accounts a ON a.id=r.owner_id \
         LEFT JOIN scheduler_settings s ON s.owner_id=r.owner_id \
         WHERE a.status='active' AND COALESCE(s.enabled,1)=1 AND r.state='queued' \
         ORDER BY r.scheduled_at,r.sequence LIMIT 1",
    )
    .fetch_optional(&db.pool)
    .await?)
}
// The account or scheduler may have been disabled after polling the queue.
async fn claim(db: &Db, id: &str, missed: bool) -> Result<bool> {
    let time = now();
    let result = sqlx::query(
        "UPDATE scheduled_runs SET state=$1, started_at=$2, finished_at=$3, result=$4 \
         WHERE id=$5 AND owner_id=$6 AND state='queued' \
         AND EXISTS (SELECT 1 FROM accounts a LEFT JOIN scheduler_settings s ON s.owner_id=a.id \
                     WHERE a.id=$6 AND a.status='active' AND COALESCE(s.enabled,1)=1)",
    )
    .bind(if missed { "skipped" } else { "running" })
    .bind((!missed).then_some(time))
    .bind(missed.then_some(time))
    .bind(if missed { "Missed execution window" } else { "" })
    .bind(id)
    .bind(db.owner.to_string())
    .execute(&db.pool)
    .await?;
    if result.rows_affected() == 0 {
        return Ok(false);
    }
    db.changed("schedules");
    Ok(true)
}
pub async fn worker(app: Arc<crate::App>) {
    let db = &app.accounts.db;
    let mut jobs = tokio::task::JoinSet::new();
    let mut started = false;
    loop {
        let tick: Result<()> = async {
            if !started {
                recover(db).await?;
                started = true;
            }
            while let Some(r) = jobs.try_join_next() {
                r??;
            }
            collect(db, now()).await?;
            while jobs.len() < 3 {
                let Some(row) = queued(db).await? else { break };
                let scope = app.for_owner(row.try_get::<String, _>("owner_id")?.parse()?);
                let db = &scope.store.db;
                let active = scope.active.subscribe();
                if !scope.is_active() || active.has_changed()? {
                    break;
                }
                let id = row.try_get::<String, _>("id")?;
                let task = row.try_get::<String, _>("task_id")?;
                let d = decode(&row)?;
                let missed = row.try_get::<Option<i64>, _>("slot")?.is_some_and(|at| expired(&d, at, now()));
                if claim(db, &id, missed).await? && !missed {
                    jobs.spawn(executor::run(scope, id, task, d, active));
                }
            }
            Ok(())
        }
        .await;
        if let Err(e) = tick {
            tracing::error!("scheduler: {e:#}")
        }
        tokio::time::sleep(std::time::Duration::from_secs(2)).await;
    }
}
