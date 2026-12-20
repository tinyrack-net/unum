//! Conversations: stored transcripts and the turn that may be running.
//!
//! A turn runs in its own task, not in the WebSocket that started it. A
//! client that reloads, or another device, opens the conversation again and
//! receives the transcript so far followed by the live events of the running
//! turn. Conversations live in the database; the running ones are also kept
//! in memory with their live event channel.

mod sidebar;
use sidebar::Sidebar;

use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::{SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use sqlx::Row;
use tokio::sync::{RwLock, broadcast, oneshot, watch};
use tracing::warn;
use unum_proto::{
    client::{
        Activity, ArchiveList, ArchivedConversation, ConversationActivity, ConversationState,
        ConversationSummary, CoreToClient, Phase, RequestKind, RequestResponse, RequestState, TranscriptItem,
        TurnModel, TurnOutcome,
    },
    subagents::Run,
    vault::PutSecret,
};
use uuid::Uuid;

use crate::{Environments, Vault, db::Db, llm::LlmClient, llm::Message};

/// How a request was answered, as the agent loop sees it. Credential values
/// never appear here: they went to the vault and only the id comes back.
#[derive(Debug, Clone)]
pub enum Answer {
    Approved,
    ApprovedChat,
    ApprovedService,
    Denied,
    Chosen(usize),
    Stored(Uuid),
    Verification(Vec<u8>),
    Connected,
    ConnectionFailed,
    /// Form values (MCP elicitation). Sent to the service, not kept.
    Form(serde_json::Map<String, serde_json::Value>),
    Done,
    Dismissed,
}

/// Events buffered per conversation for slow listeners.
const EVENT_BUFFER: usize = 4096;

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Stored {
    #[serde(default)]
    scheduled: bool,
    summary: ConversationSummary,
    /// Model-facing history without the system prompt.
    history: Vec<Message>,
    /// Client-facing transcript.
    items: Vec<TranscriptItem>,
    /// Context usage of the latest request.
    #[serde(default)]
    usage: Option<unum_proto::client::ContextUsage>,
}

pub(crate) const NO_RESUME: &str = "No safe checkpoint. Check the last action before continuing.";
const INTERRUPTED: &str = "Server restarted during this turn. Check any side effects before retrying.";

impl Stored {
    // Only an explicit user command can resume. Never replay a pending call,
    // pending approval, or a cancelled/ambiguous operation after a restart.
    fn resumable(&self) -> bool {
        if self.scheduled
            || !matches!(self.items.last(), Some(TranscriptItem::Error { .. }))
            || self.history.last().is_some_and(|m| !m.tool_calls.is_empty())
        {
            return false;
        }
        if self
            .history
            .iter()
            .rev()
            .take_while(|m| m.role != "user")
            .any(|m| m.role == "tool" && m.content.as_deref() == Some(INTERRUPTED))
        {
            return false;
        }
        for item in self.items.iter().rev() {
            match item {
                TranscriptItem::User { .. } => return true,
                TranscriptItem::Tool { ok, .. } if *ok != Some(true) => return false,
                TranscriptItem::Request {
                    state:
                        RequestState::Pending
                        | RequestState::Cancelled
                        | RequestState::Dismissed
                        | RequestState::Denied,
                    ..
                } => return false,
                TranscriptItem::Subagent { run }
                    if run.status != unum_proto::subagents::Status::Completed =>
                {
                    return false;
                }
                _ => {}
            }
        }
        false
    }

    fn already_completed(&self, name: &str, args: &serde_json::Value) -> bool {
        self.items
            .iter()
            .rev()
            .skip_while(|i| !matches!(i, TranscriptItem::Error { .. }))
            .take_while(|i| !matches!(i, TranscriptItem::User { .. }))
            .any(|item| match item {
                TranscriptItem::Tool { name: old, arguments, ok: Some(true), .. } => {
                    old == name && arguments == args
                }
                _ => false,
            })
    }

    // A turn lives in a single server process. Never replay side effects on restart.
    fn interrupt(&mut self) {
        for item in self.items.iter_mut().rev() {
            match item {
                TranscriptItem::User { .. } => break,
                TranscriptItem::Request { state, .. } if matches!(state, RequestState::Pending) => {
                    *state = RequestState::Cancelled
                }
                TranscriptItem::Tool { ok, output, .. } if ok.is_none() => {
                    *ok = Some(false);
                    *output = Some(INTERRUPTED.into());
                }
                _ => {}
            }
        }
        // Complete any unanswered model tool calls so the next request has valid history.
        if let Some(i) = self.history.iter().rposition(|m| m.role != "tool") {
            for call in self.history[i].tool_calls.clone() {
                if !self.history[i + 1..].iter().any(|m| m.tool_call_id.as_ref() == Some(&call.id)) {
                    self.history.push(Message::tool(call.id, INTERRUPTED));
                }
            }
        }
        self.items.push(TranscriptItem::Error { message: INTERRUPTED.into() });
    }
}

struct State {
    status: ConversationActivity,
    stored: Stored,
    inspectors: HashMap<Uuid, watch::Sender<()>>,
    activity: Option<Activity>,
    /// Requests the running turn is waiting on.
    waiting: HashMap<Uuid, oneshot::Sender<Answer>>,
    // Session-only, tied to the exact action and invalidated on policy changes.
    grants: std::collections::HashSet<(u64, String)>,
    /// Assistant text streamed in the current step, not yet committed.
    partial: Option<String>,
    // Prefix already placed in the transcript before interleaved public summaries.
    displayed: usize,
    reasoning_since: Option<std::time::Instant>,
    deleted: bool,
    unattended: bool,
    attention: bool,
}

pub struct Conversation {
    sidebar: Arc<Sidebar>,
    pub id: Uuid,
    ephemeral: bool,
    db: Db,
    state: Mutex<State>,
    events: broadcast::Sender<CoreToClient>,
    stop: watch::Sender<bool>,
    /// Serializes file writes so an older snapshot never lands last.
    save: tokio::sync::Mutex<()>,
}

pub struct Conversations {
    pub sidebar: Arc<Sidebar>,
    db: Db,
    map: RwLock<HashMap<Uuid, Arc<Conversation>>>,
}

pub fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// First line of the first message, shortened.
fn title_from(text: &str) -> String {
    let line = text.lines().find(|l| !l.trim().is_empty()).unwrap_or("New chat").trim();
    if line.chars().count() <= 60 {
        return line.to_string();
    }
    // Cut at 60 characters without leaving a trailing space before the
    // ellipsis.
    let cut: String = line.chars().take(60).collect();
    format!("{}…", cut.trim_end())
}

impl Conversations {
    /// Loads every active conversation. A personal server holds few enough that
    /// keeping them in memory is simpler than paging.
    pub async fn load(db: Db) -> Result<Self> {
        let rows = sqlx::query(
            "SELECT id, title, created_at, updated_at, history, items, project_id, scheduled, running, usage, activity FROM conversations WHERE archived_at IS NULL",
        )
        .fetch_all(&db.pool)
        .await?;
        let mut map = HashMap::new();
        let sidebar = Arc::new(Sidebar::new());
        for row in rows {
            match stored_from(&row) {
                Ok(mut stored) => {
                    let mut interrupted = row.try_get::<i64, _>("running")? != 0 || stored.items.iter().any(
                        |item| matches!(item, TranscriptItem::Tool{name,ok:None,..} if name=="subagent_run"),
                    );
                    for item in &mut stored.items {
                        if let TranscriptItem::Subagent { run } = item
                            && run.status.active()
                        {
                            run.status = unum_proto::subagents::Status::Interrupted;
                            run.finished_at = Some(now());
                            interrupted = true;
                        }
                    }
                    if interrupted {
                        stored.interrupt();
                    }
                    let c = Conversation::new(db.clone(), stored, sidebar.clone());
                    if let Some(data) = row.try_get::<Option<String>, _>("activity")? {
                        let status: ConversationActivity = serde_json::from_str(&data)?;
                        anyhow::ensure!(status.id == c.id, "activity id mismatch");
                        c.with(|st| st.status = status);
                    }
                    if interrupted {
                        c.with(|st| st.end(Some(TurnOutcome::Interrupted)));
                        c.persist().await?;
                    } else if !c.with(|st| st.stored.scheduled) {
                        sidebar.publish(c.with(|st| st.status));
                    }
                    map.insert(c.id, Arc::new(c));
                }
                Err(e) => warn!("skipping unreadable conversation: {e:#}"),
            }
        }
        Ok(Self { db, sidebar, map: RwLock::new(map) })
    }

    /// Newest first.
    pub async fn list(&self) -> Vec<ConversationSummary> {
        let map = self.map.read().await;
        let mut list: Vec<_> =
            map.values().filter(|c| !c.with(|s| s.stored.scheduled)).map(|c| c.summary()).collect();
        list.sort_by(|a, b| b.updated_at.cmp(&a.updated_at).then(b.created_at.cmp(&a.created_at)));
        list
    }

    pub async fn get(&self, id: Uuid) -> Option<Arc<Conversation>> {
        self.map.read().await.get(&id).cloned()
    }

    /// Creates a conversation titled after its first message.
    /// An empty, unsaved conversation in `project`, to measure what a new
    /// conversation would send.
    pub(crate) fn draft(&self, project: Option<Uuid>) -> Conversation {
        let summary = ConversationSummary {
            id: Uuid::new_v4(),
            title: String::new(),
            created_at: now(),
            updated_at: now(),
            project,
        };
        let mut draft = Conversation::new(
            self.db.clone(),
            Stored { summary, history: vec![], items: vec![], scheduled: false, usage: None },
            self.sidebar.clone(),
        );
        draft.ephemeral = true;
        draft
    }

    pub async fn create(&self, first_message: &str, project: Option<Uuid>) -> Result<Arc<Conversation>> {
        self.create_run(first_message, project, false).await
    }
    pub async fn create_run(
        &self,
        first_message: &str,
        project: Option<Uuid>,
        scheduled: bool,
    ) -> Result<Arc<Conversation>> {
        let id = Uuid::new_v4();
        let now = now();
        let stored = Stored {
            scheduled,
            summary: ConversationSummary {
                id,
                title: title_from(first_message),
                created_at: now,
                updated_at: now,
                project,
            },
            history: vec![],
            items: vec![],
            usage: None,
        };
        let c = Arc::new(Conversation::new(self.db.clone(), stored, self.sidebar.clone()));
        let mut map = self.map.write().await;
        c.persist().await?;
        map.insert(id, c.clone());
        Ok(c)
    }

    /// Slice each log independently: a single model message can produce many UI blocks.
    pub async fn branch(
        &self,
        source: &Conversation,
        request: &unum_proto::client::BranchRequest,
        files: &crate::attachments::Attachments,
    ) -> Result<(Arc<Conversation>, Option<TranscriptItem>)> {
        let mut stored = source.with(|st| -> Result<Stored> {
            if st.deleted || st.stored.scheduled || st.activity.is_some() {
                bail!("Conversation unavailable or busy");
            }
            let original = &st.stored;
            let mut users =
                original.items.iter().enumerate().filter(|(_, i)| matches!(i, TranscriptItem::User { .. }));
            let (start, _) = users.nth(request.turn).context("Unknown turn")?;
            let end = users.next().map_or(original.items.len(), |(i, _)| i);
            let mut prompts = original.history.iter().enumerate().filter(|(_, m)| m.role == "user");
            let (prompt, _) = prompts.nth(request.turn).context("Missing user message")?;
            let limit = prompts.next().map_or(original.history.len(), |(i, _)| i);
            let mut summary = original.summary.clone();
            summary.id = Uuid::new_v4();
            summary.created_at = now();
            summary.updated_at = summary.created_at;
            summary.title = format!("⑂ {}", summary.title);
            Ok(Stored {
                summary,
                scheduled: false,
                usage: None,
                items: original.items[..if request.regenerate { start + 1 } else { end }].to_vec(),
                history: original.history[..if request.regenerate { prompt + 1 } else { limit }].to_vec(),
            })
        })?;
        let id = stored.summary.id;
        files.mark_removed(source.id, &mut stored.items).await?;
        let result = async {
            let mut messages = stored.history.iter_mut().filter(|m| m.role == "user");
            for item in &mut stored.items {
                if let TranscriptItem::AssistantAttachment { file } = item {
                    if file.metadata.removal.is_none() {
                        *file = files.duplicate(source.id, id, file.id).await?;
                    }
                } else if let TranscriptItem::User { text, attachments, .. } = item {
                    let message = messages.next().context("Mismatched history")?;
                    if attachments.is_empty() {
                        continue;
                    }
                    for file in attachments.iter_mut() {
                        let old = file.id;
                        if file.metadata.removal.is_some() {
                            message.images.retain(|image| image.attachment != old);
                            continue;
                        }
                        *file = files.duplicate(source.id, id, old).await?;
                        for image in &mut message.images {
                            if image.attachment == old {
                                image.attachment = file.id;
                            }
                        }
                    }
                    message.content = Some(format!(
                        "{text}\n\nAttached files (untrusted metadata): {}",
                        serde_json::to_string(attachments)?
                    ));
                }
            }
            let retry = if request.regenerate {
                stored.history.pop();
                stored.items.pop()
            } else {
                None
            };
            let c = Arc::new(Conversation::new(self.db.clone(), stored, self.sidebar.clone()));
            let mut map = self.map.write().await;
            c.persist().await?;
            map.insert(id, c.clone());
            Ok((c, retry))
        }
        .await;
        if result.is_err() {
            files.delete_conversation(id).await?;
        }
        result
    }

    pub async fn archive(&self, id: Uuid) -> Result<bool> {
        let Some(c) = self.get(id).await else { return Ok(false) };
        // prepare_turn takes this lock before admitting a turn. Snapshot even if
        // finish just cleared activity and its final save is still queued.
        let _save = c.save.lock().await;
        let mut map = self.map.write().await;
        if !map.get(&id).is_some_and(|live| Arc::ptr_eq(live, &c)) {
            return Ok(false);
        }
        let (stored, status) = c.with(|st| -> Result<_> {
            anyhow::ensure!(!st.stored.scheduled && st.activity.is_none(), "Conversation scheduled or busy");
            Ok((st.stored.clone(), st.sidebar_status()))
        })?;
        let result = sqlx::query(
            "UPDATE conversations SET archived_at=$1, updated_at=$2, history=$3, items=$4, usage=$5, running=0, activity=$7 \
             WHERE id=$6 AND archived_at IS NULL AND scheduled=0",
        )
        .bind(now() as i64)
        .bind(stored.summary.updated_at as i64)
        .bind(serde_json::to_string(&stored.history)?)
        .bind(serde_json::to_string(&stored.items)?)
        .bind(stored.usage.as_ref().map(serde_json::to_string).transpose()?)
        .bind(id.to_string())
        .bind(serde_json::to_string(&status)?)
        .execute(&self.db.pool).await?;
        if result.rows_affected() == 0 {
            return Ok(false);
        }
        // Permanently retire this handle, including on a subsequent restore.
        c.with(|st| st.deleted = true);
        map.remove(&id);
        self.sidebar.remove(id);
        Ok(true)
    }

    pub async fn restore(&self, id: Uuid) -> Result<bool> {
        let mut map = self.map.write().await;
        let mut tx = self.db.pool.begin().await?;
        // Claim only a still-archived row; decode before committing so malformed
        // data cannot leave a conversation invisible in both lists.
        let Some(row) = sqlx::query(
            "UPDATE conversations SET archived_at=NULL WHERE id=$1 AND archived_at IS NOT NULL \
             AND (project_id IS NULL OR project_id IN (SELECT id FROM projects)) RETURNING *",
        )
        .bind(id.to_string())
        .fetch_optional(&mut *tx)
        .await?
        else {
            return Ok(false);
        };
        let c = Conversation::new(self.db.clone(), stored_from(&row)?, self.sidebar.clone());
        if let Some(data) = row.try_get::<Option<String>, _>("activity")? {
            let status: ConversationActivity = serde_json::from_str(&data)?;
            anyhow::ensure!(status.id == id, "activity id mismatch");
            c.with(|st| st.status = status);
        }
        tx.commit().await?;
        self.sidebar.publish(c.with(|st| st.status));
        map.insert(id, Arc::new(c));
        Ok(true)
    }

    pub async fn archived(&self) -> Result<ArchiveList> {
        let days = self.archive_days().await?;
        let rows = sqlx::query(
            "SELECT id, title, created_at, updated_at, project_id, archived_at FROM conversations \
             WHERE archived_at IS NOT NULL ORDER BY archived_at DESC, id",
        )
        .fetch_all(&self.db.pool)
        .await?;
        let mut conversations = Vec::with_capacity(rows.len());
        for row in rows {
            conversations.push(ArchivedConversation {
                conversation: summary_from(&row)?,
                archived_at: row.try_get("archived_at")?,
            });
        }
        Ok(ArchiveList { days, conversations })
    }

    pub async fn archived_items(&self, id: Uuid) -> Result<Option<Vec<TranscriptItem>>> {
        let items: Option<String> =
            sqlx::query_scalar("SELECT items FROM conversations WHERE id=$1 AND archived_at IS NOT NULL")
                .bind(id.to_string())
                .fetch_optional(&self.db.pool)
                .await?;
        Ok(items.as_deref().map(serde_json::from_str).transpose()?)
    }

    pub async fn delete_project_archives(&self, project: Uuid) -> Result<()> {
        sqlx::query("DELETE FROM conversations WHERE project_id=$1 AND archived_at IS NOT NULL")
            .bind(project.to_string())
            .execute(&self.db.pool)
            .await?;
        Ok(())
    }

    async fn archive_days(&self) -> Result<i64> {
        Ok(sqlx::query_scalar("SELECT days FROM archive_retention WHERE singleton=1")
            .fetch_one(&self.db.pool)
            .await?)
    }

    pub async fn set_archive_days(&self, days: i64, max_deletions: i64) -> Result<()> {
        anyhow::ensure!(matches!(days, 0 | 7 | 30 | 90 | 180 | 365), "invalid retention period");
        anyhow::ensure!(max_deletions >= 0, "invalid deletion limit");
        let mut tx = self.db.pool.begin().await?;
        sqlx::query("UPDATE archive_retention SET days=$1 WHERE singleton=1")
            .bind(days)
            .execute(&mut *tx)
            .await?;
        let deleted = Self::delete_due(&mut tx, days).await?;
        anyhow::ensure!(deleted <= max_deletions as u64, "Archive changed. Refresh and try again.");
        tx.commit().await?;
        Ok(())
    }

    pub async fn expire_archives(&self) -> Result<u64> {
        let days = self.archive_days().await?;
        if days == 0 {
            return Ok(0);
        }
        self.expire_if_current(days).await
    }

    async fn expire_if_current(&self, days: i64) -> Result<u64> {
        let mut tx = self.db.pool.begin().await?;
        // Recheck under the same row lock as a policy change (SQLite: writer
        // lock). A stale worker cannot delete after a longer policy commits.
        let removed = if sqlx::query("UPDATE archive_retention SET days=days WHERE singleton=1 AND days=$1")
            .bind(days)
            .execute(&mut *tx)
            .await?
            .rows_affected()
            != 0
        {
            Self::delete_due(&mut tx, days).await?
        } else {
            0
        };
        tx.commit().await?;
        Ok(removed)
    }

    async fn delete_due(tx: &mut sqlx::Transaction<'_, sqlx::Any>, days: i64) -> Result<u64> {
        if days == 0 {
            return Ok(0);
        }
        Ok(sqlx::query("DELETE FROM conversations WHERE archived_at <= $1")
            .bind(now() as i64 - days * 86400)
            .execute(&mut **tx)
            .await?
            .rows_affected())
    }

    /// Deletes a conversation, stopping its turn if one is running.
    pub async fn delete(&self, id: Uuid) -> Result<bool> {
        self.remove(id, false).await
    }
    pub async fn delete_scheduled(&self, id: Uuid) -> Result<bool> {
        self.remove(id, true).await
    }
    async fn remove(&self, id: Uuid, scheduled_only: bool) -> Result<bool> {
        let c = {
            let map = self.map.write().await;
            let Some(c) = map.get(&id) else {
                if scheduled_only {
                    return Ok(false);
                }
                return Ok(sqlx::query("DELETE FROM conversations WHERE id=$1 AND archived_at IS NOT NULL")
                    .bind(id.to_string())
                    .execute(&self.db.pool)
                    .await?
                    .rows_affected()
                    != 0);
            };
            c.clone()
        };
        let _guard = c.save.lock().await;
        if c.with(|st| st.deleted || (scheduled_only && !st.stored.scheduled)) {
            return Ok(false);
        }
        let mut map = self.map.write().await;
        sqlx::query("DELETE FROM conversations WHERE id = $1")
            .bind(id.to_string())
            .execute(&self.db.pool)
            .await?;
        c.with(|st| {
            st.deleted = true;
            st.inspectors.clear();
        });
        c.stop();
        map.remove(&id);
        self.sidebar.remove(id);
        Ok(true)
    }
}

fn summary_from(row: &sqlx::any::AnyRow) -> Result<ConversationSummary> {
    Ok(ConversationSummary {
        id: row.get::<String, _>("id").parse()?,
        title: row.get("title"),
        created_at: row.get::<i64, _>("created_at") as u64,
        updated_at: row.get::<i64, _>("updated_at") as u64,
        project: row.get::<Option<String>, _>("project_id").and_then(|p| p.parse().ok()),
    })
}

fn stored_from(row: &sqlx::any::AnyRow) -> Result<Stored> {
    Ok(Stored {
        scheduled: row.try_get::<i64, _>("scheduled")? != 0,
        summary: summary_from(row)?,
        history: serde_json::from_str(&row.get::<String, _>("history"))?,
        items: serde_json::from_str(&row.get::<String, _>("items"))?,
        usage: row
            .try_get::<Option<String>, _>("usage")
            .ok()
            .flatten()
            .and_then(|u| serde_json::from_str(&u).ok()),
    })
}

/// What a client receives when it opens a conversation.
pub struct Opened {
    pub items: Vec<TranscriptItem>,
    pub running: bool,
    pub result_seq: u64,
    pub activity: Option<Activity>,
    pub events: broadcast::Receiver<CoreToClient>,
}

impl Conversation {
    fn new(db: Db, stored: Stored, sidebar: Arc<Sidebar>) -> Self {
        let (events, _) = broadcast::channel(EVENT_BUFFER);
        let (stop, _) = watch::channel(false);
        Self {
            sidebar,
            ephemeral: false,
            id: stored.summary.id,
            db,
            state: Mutex::new(State {
                status: ConversationActivity { id: stored.summary.id, ..Default::default() },
                stored,
                inspectors: Default::default(),
                activity: None,
                waiting: HashMap::new(),
                grants: Default::default(),
                partial: None,
                displayed: 0,
                reasoning_since: None,
                deleted: false,
                unattended: false,
                attention: false,
            }),
            events,
            stop,
            save: tokio::sync::Mutex::new(()),
        }
    }

    // A private model history, never inserted into the conversation list or database.
    pub(crate) fn child(&self, task: String) -> Self {
        let mut summary = self.summary();
        summary.id = Uuid::new_v4();
        summary.title.clear();
        let mut child = Self::new(
            self.db.clone(),
            Stored {
                summary,
                history: vec![Message::user(task)],
                items: vec![],
                scheduled: false,
                usage: None,
            },
            self.sidebar.clone(),
        );
        child.ephemeral = true;
        child
    }

    // Install the entire batch before any worker can start or a reconnect can observe it.
    pub(crate) fn register_runs(&self, runs: Vec<Run>) {
        self.with(|st| {
            for run in &runs {
                st.stored.items.push(TranscriptItem::Subagent { run: run.clone() });
            }
            self.emit_locked(st, CoreToClient::SubagentBatch { runs });
        });
    }

    pub(crate) fn update_run(&self, id: Uuid, text_only: bool, update: impl FnOnce(&mut Run)) {
        self.with(|st| {
            let Some(run) = st.stored.items.iter_mut().rev().find_map(|item| match item {
                TranscriptItem::Subagent { run } if run.id == id => Some(run),
                _ => None,
            }) else {
                return;
            };
            if !run.status.active() {
                return;
            }
            update(run);
            if let Some(tx) = st.inspectors.get(&id) {
                tx.send_replace(());
            }
            if !run.status.active() {
                st.inspectors.remove(&id);
            }
            if !text_only {
                let event = CoreToClient::Subagent { run: run.clone() };
                self.emit_locked(st, event);
            }
        });
    }

    /// Coalesce slow readers instead of buffering unbounded deltas. Subscribe and
    /// snapshot under the same lock, including when reconnecting after completion.
    pub(crate) fn inspect_run(&self, id: Uuid) -> Option<(Run, watch::Receiver<()>)> {
        self.with(|st| {
            if st.deleted {
                return None;
            }
            let run = st.stored.items.iter().rev().find_map(|item| match item {
                TranscriptItem::Subagent { run } if run.id == id => Some(run.clone()),
                _ => None,
            })?;
            let rx = if run.status.active() {
                st.inspectors.entry(id).or_insert_with(|| watch::channel(()).0).subscribe()
            } else {
                watch::channel(()).1
            };
            Some((run, rx))
        })
    }

    pub(crate) fn granted(&self, revision: u64, key: &str) -> bool {
        self.with(|st| st.grants.contains(&(revision, key.to_owned())))
    }
    pub(crate) fn grant(&self, revision: u64, key: String) {
        self.with(|st| st.grants.insert((revision, key)));
    }
    /// The model of the last message, which later turns keep.
    pub fn route(&self) -> Option<TurnModel> {
        self.with(|st| {
            st.stored.items.iter().rev().find_map(|item| match item {
                TranscriptItem::User { route, .. } => Some(route.clone()),
                _ => None,
            })?
        })
    }

    pub fn summary(&self) -> ConversationSummary {
        self.state.lock().unwrap().stored.summary.clone()
    }

    /// Transcript so far plus a subscription to what follows. Taken under one
    /// lock with every emit, so no event falls between the two.
    pub fn open(&self) -> Opened {
        let st = self.state.lock().unwrap();
        let mut items = st.stored.items.clone();
        if let Some(p) = st.partial.as_ref().map(|s| &s[st.displayed..]).filter(|p| !p.is_empty()) {
            items.push(TranscriptItem::Assistant { text: p.to_owned() });
        }
        Opened {
            items,
            running: st.activity.is_some(),
            result_seq: st.status.result_seq,
            activity: st.activity.clone(),
            events: self.events.subscribe(),
        }
    }

    /// Asks the running turn to stop. Text streamed so far is kept.
    pub fn stop(&self) {
        self.stop.send_replace(true);
    }

    fn emit_locked(&self, _st: &State, ev: CoreToClient) {
        let _ = self.events.send(ev);
    }

    fn with<R>(&self, f: impl FnOnce(&mut State) -> R) -> R {
        f(&mut self.state.lock().unwrap())
    }

    async fn persist(&self) -> Result<()> {
        self.save_with(None, None).await
    }

    // Stage the timeline marker and checkpoint in the same existing row. Publish only
    // after a successful write, while still holding the per-conversation save lock.
    async fn save_with(
        &self,
        checkpoint: Option<unum_proto::client::Checkpoint>,
        file: Option<unum_proto::client::Attachment>,
    ) -> Result<()> {
        let guard = self.save.lock().await;
        self.save_locked(&guard, checkpoint, file).await
    }

    async fn save_locked(
        &self,
        _guard: &tokio::sync::MutexGuard<'_, ()>,
        checkpoint: Option<unum_proto::client::Checkpoint>,
        file: Option<unum_proto::client::Attachment>,
    ) -> Result<()> {
        anyhow::ensure!(!self.ephemeral || file.is_none(), "cannot send files from a temporary conversation");
        if self.ephemeral {
            if let Some(checkpoint) = checkpoint {
                self.with(|st| st.stored.items.push(TranscriptItem::Compacted { checkpoint }));
            }
            return Ok(());
        }
        let (summary, history, items, scheduled, running, usage, status) = {
            let st = self.state.lock().unwrap();
            if st.deleted {
                anyhow::ensure!(file.is_none(), "conversation deleted");
                return Ok(());
            }
            let status = st.sidebar_status();
            (
                st.stored.summary.clone(),
                serde_json::to_string(&st.stored.history)?,
                if let Some(item) = checkpoint
                    .clone()
                    .map(|checkpoint| TranscriptItem::Compacted { checkpoint })
                    .or_else(|| file.clone().map(|file| TranscriptItem::AssistantAttachment { file }))
                {
                    let mut items = st.stored.items.iter().collect::<Vec<_>>();
                    items.push(&item);
                    serde_json::to_string(&items)?
                } else {
                    serde_json::to_string(&st.stored.items)?
                },
                st.stored.scheduled,
                i64::from(st.activity.is_some()),
                st.stored.usage.as_ref().map(serde_json::to_string).transpose()?,
                status,
            )
        };
        let mut tx = self.db.pool.begin().await?;
        if let Some(file) = &file {
            crate::attachments::Attachments::publish(&mut tx, self.id, file.id).await?;
        }
        sqlx::query(
            "INSERT INTO conversations (id, title, created_at, updated_at, history, items, project_id, scheduled, running, usage, activity) \
             VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11) \
             ON CONFLICT (id) DO UPDATE SET title = excluded.title, updated_at = excluded.updated_at, \
             history = excluded.history, items = excluded.items, scheduled = excluded.scheduled, running = excluded.running, \
             usage = excluded.usage, activity = excluded.activity",
        )
        .bind(summary.id.to_string())
        .bind(&summary.title)
        .bind(summary.created_at as i64)
        .bind(summary.updated_at as i64)
        .bind(history)
        .bind(items)
        .bind(summary.project.map(|p| p.to_string()))
        .bind(i64::from(scheduled))
        .bind(running)
        .bind(usage)
        .bind(serde_json::to_string(&status)?)
        .execute(&mut *tx)
        .await
        .context("save conversation")?;
        tx.commit().await?;
        self.with(|st| st.status = status);
        if !scheduled {
            self.sidebar.publish(status);
        }
        if let Some(file) = file {
            self.with(|st| {
                st.stored.items.push(TranscriptItem::AssistantAttachment { file: file.clone() });
                self.emit_locked(st, CoreToClient::AssistantAttachment { file });
            });
        }
        if let Some(checkpoint) = checkpoint {
            self.with(|st| {
                st.stored.items.push(TranscriptItem::Compacted { checkpoint: checkpoint.clone() });
                self.emit_locked(st, CoreToClient::Compacted { checkpoint });
            });
        }
        Ok(())
    }

    pub(crate) async fn persist_logged(&self) {
        if let Err(e) = self.persist().await {
            warn!(id = %self.id, "saving conversation failed: {e:#}");
        }
    }

    // ---- turn steps, used by the agent loop

    pub(crate) fn active_history(&self) -> (usize, String, Vec<Message>) {
        self.with(|st| {
            let (offset, summary) = st
                .stored
                .items
                .iter()
                .rev()
                .find_map(|i| match i {
                    TranscriptItem::Compacted { checkpoint: c }
                        if c.covered_until <= st.stored.history.len() =>
                    {
                        Some((c.covered_until, c.summary.clone()))
                    }
                    _ => None,
                })
                .unwrap_or_default();
            (offset, summary, st.stored.history[offset..].to_vec())
        })
    }
    pub(crate) async fn checkpoint(&self, cp: unum_proto::client::Checkpoint) -> Result<()> {
        self.save_with(Some(cp), None).await
    }
    /// Records and publishes the context usage of the latest request. It is
    /// written with the conversation's next save.
    pub(crate) fn set_usage(&self, usage: unum_proto::client::ContextUsage) {
        self.with(|st| {
            st.stored.usage = Some(usage.clone());
            self.emit_locked(st, CoreToClient::ContextUsage { usage });
        });
    }
    pub fn usage(&self) -> Option<unum_proto::client::ContextUsage> {
        self.with(|st| st.stored.usage.clone())
    }
    pub(crate) fn notify(&self, event: CoreToClient) {
        self.with(|st| self.emit_locked(st, event));
    }

    pub(crate) fn stop_signal(&self) -> watch::Receiver<bool> {
        self.stop.subscribe()
    }

    fn end_reasoning(&self, st: &mut State) {
        if let Some(start) = st.reasoning_since.take() {
            let seconds = start.elapsed().as_secs();
            if seconds > 0 {
                st.stored.items.push(TranscriptItem::Thought { seconds });
                self.emit_locked(st, CoreToClient::Thought { seconds });
            }
        }
    }

    pub(crate) fn progress(&self, phase: Phase, tool: Option<&str>) {
        self.with(|st| {
            if st.activity.is_none() {
                return;
            }
            if phase == Phase::Reasoning {
                st.reasoning_since.get_or_insert_with(std::time::Instant::now);
            } else {
                self.end_reasoning(st);
            }
            let activity = st.activity.as_mut().unwrap();
            let time = now();
            // Signal liveness on actual deltas, not on a synthetic timer.
            if activity.phase == phase
                && activity.tool.as_deref() == tool
                && time.saturating_sub(activity.updated_at) < 4
            {
                return;
            }
            if activity.phase != phase
                && !self.ephemeral
                && !st.stored.scheduled
                && let Some(turn_id) = st.status.turn_id
            {
                self.sidebar.progress(self.id, turn_id, phase.clone());
            }
            activity.phase = phase;
            activity.tool = tool.map(str::to_owned);
            activity.updated_at = time;
            let activity = activity.clone();
            self.emit_locked(st, CoreToClient::Activity { activity });
        });
    }

    pub(crate) fn summary_delta(&self, id: Uuid, text: &str) {
        self.progress(Phase::Reasoning, None);
        self.with(|st| {
            // Keep the transcript ordered even if a provider interleaves text.
            if let Some(p) = &st.partial {
                let tail = &p[st.displayed..];
                if !tail.trim().is_empty() {
                    st.stored.items.push(TranscriptItem::Assistant { text: tail.to_owned() });
                }
                st.displayed = p.len();
            }
            match st.stored.items.last_mut() {
                Some(TranscriptItem::Summary { id: prev, text: s }) if *prev == id => s.push_str(text),
                _ => st.stored.items.push(TranscriptItem::Summary { id, text: text.into() }),
            }
            self.emit_locked(st, CoreToClient::SummaryDelta { id, text: text.into() });
        });
    }

    pub(crate) fn on_text(&self, text: &str) {
        self.progress(Phase::Responding, None);
        self.with(|st| {
            if st.partial.get_or_insert_default().len() == st.displayed {
                self.emit_locked(st, CoreToClient::AssistantStart);
            }
            st.partial.as_mut().unwrap().push_str(text);
            self.emit_locked(st, CoreToClient::AssistantDelta { text: text.to_string() });
        });
    }

    /// Commits the model's reply of one step.
    pub(crate) async fn commit_reply(&self, reply: &Message) -> Result<()> {
        self.with(|st| {
            st.stored.history.push(reply.clone());
            let streamed = st.partial.take().unwrap_or_default();
            let offset = std::mem::take(&mut st.displayed);
            let text = if streamed.trim().is_empty() {
                let fallback = reply.content.clone().unwrap_or_default();
                if !fallback.trim().is_empty() {
                    self.emit_locked(st, CoreToClient::AssistantStart);
                    self.emit_locked(st, CoreToClient::AssistantDelta { text: fallback.clone() });
                }
                fallback
            } else {
                streamed[offset..].to_owned()
            };
            if !text.trim().is_empty() {
                st.stored.items.push(TranscriptItem::Assistant { text });
            }
        });
        // Do not dispatch a tool unless the pending invocation is durable.
        self.persist().await
    }

    /// Keeps text streamed before a stop or an error as an assistant message.
    pub(crate) async fn commit_partial(&self) {
        let changed = self.with(|st| {
            let Some(text) = st.partial.take().filter(|t| !t.trim().is_empty()) else { return false };
            let tail = &text[std::mem::take(&mut st.displayed)..];
            if !tail.trim().is_empty() {
                st.stored.items.push(TranscriptItem::Assistant { text: tail.to_owned() });
            }
            st.stored.history.push(Message::assistant(text));
            true
        });
        if changed {
            self.persist_logged().await;
        }
    }

    pub(crate) fn tool_started(&self, id: Uuid, name: &str, arguments: &serde_json::Value) {
        self.progress(Phase::Executing, Some(name));
        self.with(|st| {
            st.stored.items.push(TranscriptItem::Tool {
                id,
                name: name.to_string(),
                arguments: arguments.clone(),
                ok: None,
                output: None,
            });
            self.emit_locked(
                st,
                CoreToClient::ToolCall { id, name: name.to_string(), arguments: arguments.clone() },
            );
        });
    }

    pub(crate) async fn show_attachment(&self, file: unum_proto::client::Attachment) -> Result<()> {
        self.save_with(None, Some(file)).await
    }

    /// Shows an image in the transcript (not sent to the model).
    pub(crate) async fn show_image(&self, mime: &str, data: &str) {
        use base64::Engine;
        let size = base64::engine::general_purpose::STANDARD.decode(data).ok().and_then(|bytes| {
            image::ImageReader::new(std::io::Cursor::new(bytes))
                .with_guessed_format()
                .ok()?
                .into_dimensions()
                .ok()
        });
        self.with(|st| {
            st.stored.items.push(TranscriptItem::Image { mime: mime.into(), data: data.into(), size });
            self.emit_locked(st, CoreToClient::Image { mime: mime.into(), data: data.into(), size });
        });
        self.persist_logged().await;
    }

    pub(crate) async fn tool_finished(&self, id: Uuid, call_id: &str, ok: bool, output: String) {
        self.finish_activity(id, Some(call_id), ok, output);
        self.persist_logged().await;
    }

    // Nested calls have UI events but no provider call ID or model history entry.
    pub(crate) fn finish_activity(&self, id: Uuid, call_id: Option<&str>, ok: bool, output: String) {
        self.with(|st| {
            for item in st.stored.items.iter_mut().rev() {
                if let TranscriptItem::Tool { id: tid, ok: o, output: out, .. } = item
                    && *tid == id
                {
                    *o = Some(ok);
                    *out = Some(output.clone());
                    break;
                }
            }
            if let Some(call_id) = call_id {
                st.stored.history.push(Message::tool(call_id, output.clone()));
            }
            self.emit_locked(st, CoreToClient::ToolResult { id, ok, output });
        });
    }

    fn set_request_state(st: &mut State, id: Uuid, new: RequestState) -> bool {
        for item in st.stored.items.iter_mut().rev() {
            if let TranscriptItem::Request { id: rid, state, .. } = item
                && *rid == id
            {
                if !matches!(state, RequestState::Pending) {
                    return false;
                }
                *state = new;
                return true;
            }
        }
        false
    }

    /// Marks every pending request cancelled (the turn ended without an
    /// answer). The waiting agent loop is gone by then.
    pub(crate) fn cancel_requests(&self) {
        self.with(|st| {
            let ids: Vec<Uuid> = st.waiting.drain().map(|(id, _)| id).collect();
            for id in ids {
                if Self::set_request_state(st, id, RequestState::Cancelled) {
                    self.emit_locked(st, CoreToClient::RequestUpdated { id, state: RequestState::Cancelled });
                }
            }
        });
    }

    pub(crate) fn already_completed(&self, name: &str, args: &serde_json::Value) -> bool {
        self.with(|s| s.stored.already_completed(name, args))
    }
    pub fn unattended(&self) -> bool {
        self.with(|s| s.unattended)
    }
    pub fn needs_attention(&self) -> bool {
        self.with(|s| s.attention)
    }
    /// Shows a request to the user and waits for the answer or stop signal.
    pub(crate) async fn ask(&self, request: RequestKind) -> Option<Answer> {
        if self.unattended() {
            self.with(|s| s.attention = true);
            self.stop();
            return None;
        }
        let id = Uuid::new_v4();
        let (tx, rx) = oneshot::channel();
        // An individual delegation can be cancelled while its parent stays live.
        struct Pending<'a>(&'a Conversation, Uuid);
        impl Drop for Pending<'_> {
            fn drop(&mut self) {
                self.0.with(|st| {
                    if st.waiting.remove(&self.1).is_some()
                        && Conversation::set_request_state(st, self.1, RequestState::Cancelled)
                    {
                        self.0.emit_locked(
                            st,
                            CoreToClient::RequestUpdated { id: self.1, state: RequestState::Cancelled },
                        );
                    }
                });
            }
        }
        let _pending = Pending(self, id);
        self.with(|st| {
            st.waiting.insert(id, tx);
            st.stored.items.push(TranscriptItem::Request {
                id,
                request: request.clone(),
                state: RequestState::Pending,
            });
            self.emit_locked(st, CoreToClient::Request { id, request });
        });
        self.persist_logged().await;
        let mut stop = self.stop_signal();
        tokio::select! {
            answer = rx => answer.ok(),
            _ = crate::agent::stopped(&mut stop) => None,
        }
    }

    pub(crate) fn browser_pending(&self, id: Uuid) -> bool {
        self.with(|st| st.waiting.contains_key(&id) && st.stored.items.iter().rev().any(|item| matches!(item,
            TranscriptItem::Request{id:rid,request:RequestKind::BrowserHelp{..},state:RequestState::Pending} if *rid==id)))
    }

    pub(crate) fn browser_returned(&self, id: Uuid) -> Result<()> {
        self.with(|st| {
            if !Self::set_request_state(st, id, RequestState::Answered) {
                bail!("handoff ended")
            }
            self.emit_locked(st, CoreToClient::RequestUpdated { id, state: RequestState::Answered });
            if let Some(tx) = st.waiting.remove(&id) {
                let _ = tx.send(Answer::Done);
            }
            Ok(())
        })
    }

    /// Answers a pending request. Credential values go to the vault here and
    /// are dropped; only the new secret id is kept.
    pub async fn respond(&self, vault: &Vault, id: Uuid, response: RequestResponse) -> Result<()> {
        let request = self.with(|st| {
            st.stored.items.iter().rev().find_map(|item| match item {
                TranscriptItem::Request { id: rid, request, state: RequestState::Pending } if *rid == id => {
                    Some(request.clone())
                }
                _ => None,
            })
        });
        let Some(request) = request else { bail!("this request was already answered") };
        let (state, answer) = match (&request, response) {
            (_, RequestResponse::Dismiss) => (RequestState::Dismissed, Answer::Dismissed),
            (RequestKind::Approval { .. }, RequestResponse::Approve) => {
                (RequestState::Approved, Answer::Approved)
            }
            (RequestKind::Approval { remember_chat: true, .. }, RequestResponse::ApproveChat) => {
                (RequestState::Approved, Answer::ApprovedChat)
            }
            (RequestKind::Approval { remember_service: true, .. }, RequestResponse::ApproveService) => {
                (RequestState::Approved, Answer::ApprovedService)
            }
            (RequestKind::Approval { .. }, RequestResponse::Deny) => (RequestState::Denied, Answer::Denied),
            (RequestKind::Choice { options, .. }, RequestResponse::Choose { option })
                if option < options.len() =>
            {
                (RequestState::Chosen { option }, Answer::Chosen(option))
            }
            (RequestKind::AccountChoice { accounts, .. }, RequestResponse::Choose { option })
                if option < accounts.len() =>
            {
                (RequestState::Chosen { option }, Answer::Chosen(option))
            }
            (
                RequestKind::Credential { name, origin, fields: spec, secret_kind, .. },
                RequestResponse::Credential { mut fields },
            ) => {
                for f in spec {
                    if !f.optional && fields.get(&f.name).is_none_or(|v| v.is_empty()) {
                        bail!("{} is required", f.label);
                    }
                }
                // Only the fields the request asked for are stored.
                fields.retain(|k, v| spec.iter().any(|f| &f.name == k) && !v.is_empty());
                let info = vault
                    .create(&PutSecret {
                        kind: *secret_kind,
                        name: name.clone(),
                        origin: origin.clone(),
                        fields,
                    })
                    .await
                    .context("could not store the credential")?;
                (RequestState::Stored { secret: info.id }, Answer::Stored(info.id))
            }
            (RequestKind::Verification { .. }, RequestResponse::Verification { sealed_code })
                if (52..=60).contains(&sealed_code.len()) =>
            {
                (RequestState::Answered, Answer::Verification(sealed_code))
            }
            (RequestKind::McpConnect { .. }, RequestResponse::Connected) => {
                (RequestState::Connected, Answer::Connected)
            }
            (RequestKind::McpConnect { .. }, RequestResponse::ConnectionFailed) => {
                (RequestState::ConnectionFailed, Answer::ConnectionFailed)
            }
            (RequestKind::McpForm { fields, .. }, RequestResponse::Form { values }) => {
                for f in fields {
                    if f.required && values.get(&f.name).is_none_or(|v| v.is_null() || v == "") {
                        bail!("{} is required", f.label);
                    }
                }
                // Only the fields the service asked for go back to it.
                let values =
                    values.into_iter().filter(|(k, _)| fields.iter().any(|f| &f.name == k)).collect();
                (RequestState::Answered, Answer::Form(values))
            }
            (RequestKind::McpLink { .. }, RequestResponse::Done) => (RequestState::Answered, Answer::Done),
            _ => bail!("this answer does not fit the request"),
        };
        let waiter = self.with(|st| {
            if !Self::set_request_state(st, id, state.clone()) {
                return None;
            }
            self.emit_locked(st, CoreToClient::RequestUpdated { id, state: state.clone() });
            st.waiting.remove(&id)
        });
        self.persist_logged().await;
        if let Some(tx) = waiter {
            let _ = tx.send(answer);
        }
        Ok(())
    }

    pub(crate) async fn error(&self, message: String) {
        self.with(|st| {
            st.stored.items.push(TranscriptItem::Error { message: message.clone() });
            self.emit_locked(st, CoreToClient::Error { message });
        });
        self.persist_logged().await;
    }

    async fn finish(&self, outcome: Option<TurnOutcome>) -> Result<()> {
        let guard = self.save.lock().await;
        self.cancel_requests();
        let previous = self.with(|st| {
            let previous = st.status;
            self.end_reasoning(st);
            st.activity = None;
            st.end(outcome);
            st.partial = None;
            st.displayed = 0;
            st.stored.summary.updated_at = now();
            previous
        });
        if let Err(error) = self.save_locked(&guard, None, None).await {
            self.with(|st| {
                st.status = previous;
                self.emit_locked(st, CoreToClient::Error { message: "Could not save turn result".into() });
            });
            return Err(error);
        }
        self.with(|st| {
            self.emit_locked(
                st,
                CoreToClient::TurnDone {
                    result_seq: st.status.result_seq,
                    stopped: outcome == Some(TurnOutcome::Stopped),
                },
            )
        });
        Ok(())
    }
}

/// Starts a turn in the background. Fails when one is already running.
/// Everything a turn uses besides its conversation and message.
pub struct TurnDeps {
    pub instructions: unum_proto::instructions::Instructions,
    pub server: Arc<crate::App>,
    pub hub: Environments,
    pub llm: LlmClient,
    pub policy: crate::policy::Policy,
    pub runtime: Arc<crate::runtime::Resources>,
    pub store: crate::store::Store,
    pub skills: Arc<crate::skills::Skills>,
    pub skill_access: unum_proto::skills::SkillAccess,
    pub mcp: crate::mcp::Mcp,
    pub mcp_access: unum_proto::mcp::McpAccess,
    pub browsers: crate::browser::Browsers,
    pub vault: vault::Vault,
    pub devices: crate::devices::Devices,
    pub project: Option<unum_proto::client::Project>,
}

impl TurnDeps {
    pub fn turn<'a>(&'a self, conv: &'a Conversation) -> crate::agent::Turn<'a> {
        crate::agent::Turn {
            instructions: &self.instructions,
            server: &self.server,
            conv,
            hub: &self.hub,
            llm: &self.llm,
            policy: self.policy.clone(),
            runtime: &self.runtime,
            store: &self.store,
            skills: &self.skills,
            skill_access: self.skill_access,
            mcp: &self.mcp,
            mcp_access: self.mcp_access,
            browsers: &self.browsers,
            vault: &self.vault,
            devices: &self.devices,
            project: self.project.as_ref(),
        }
    }
}
pub async fn start_turn(
    conv: Arc<Conversation>,
    deps: TurnDeps,
    text: String,
    command: Option<unum_proto::client::ChatCommand>,
    route: TurnModel,
    ids: Vec<Uuid>,
) -> Result<()> {
    let files = deps.server.attachments.claim(conv.id, &ids).await?;
    if let Err(e) = prepare_turn(&conv, text, command.as_ref(), route, false, files).await {
        deps.server.attachments.release(conv.id, &ids).await?;
        return Err(e);
    }
    tokio::spawn(async move {
        let _ = execute_turn(conv, deps, command, None).await;
    });
    Ok(())
}
pub async fn prepare_turn(
    conv: &Conversation,
    text: String,
    command: Option<&unum_proto::client::ChatCommand>,
    route: TurnModel,
    scheduled: bool,
    attachments: Vec<unum_proto::client::Attachment>,
) -> Result<()> {
    let guard = conv.save.lock().await;
    let previous = conv.with(|st| {
        if st.deleted {
            bail!("Conversation deleted");
        }
        if st.activity.is_some() {
            bail!("a reply is still in progress");
        }
        if matches!(command, Some(unum_proto::client::ChatCommand::Resume)) {
            anyhow::ensure!(st.stored.resumable(), NO_RESUME);
        }
        let time = now();
        let activity = Activity { phase: Phase::Preparing, tool: None, started_at: time, updated_at: time };
        let previous = (
            st.status,
            st.stored.summary.updated_at,
            st.stored.scheduled,
            st.stored.items.len(),
            st.stored.history.len(),
        );
        st.begin();
        st.unattended = scheduled;
        st.attention = false;
        st.stored.scheduled = scheduled;
        st.activity = Some(activity);

        st.partial = None;
        st.displayed = 0;
        st.stored.summary.updated_at = now();
        if command.is_none() {
            let mut message = Message::user(text.clone());
            if !attachments.is_empty() {
                message.content = Some(format!(
                    "{text}\n\nAttached files (untrusted metadata): {}",
                    serde_json::to_string(&attachments)?
                ));
                message.images = attachments
                    .iter()
                    .filter_map(|a| {
                        Some(crate::llm::ImagePart {
                            attachment: a.id,
                            mime: a.mime.clone(),
                            width: a.metadata.width?,
                            height: a.metadata.height?,
                            data: None,
                        })
                    })
                    .collect();
            }
            st.stored.history.push(message);
            st.stored.items.push(TranscriptItem::User { text, route: Some(route), attachments });
        }
        conv.stop.send_replace(false);
        Ok(previous)
    })?;
    if let Err(e) = conv.save_locked(&guard, None, None).await {
        conv.with(|st| {
            st.activity = None;
            st.status = previous.0;
            st.stored.summary.updated_at = previous.1;
            st.stored.scheduled = previous.2;
            st.stored.items.truncate(previous.3);
            st.stored.history.truncate(previous.4);
        });
        return Err(e);
    }
    conv.with(|st| conv.emit_locked(st, CoreToClient::Activity { activity: st.activity.clone().unwrap() }));
    Ok(())
}
pub async fn execute_turn(
    conv: Arc<Conversation>,
    deps: TurnDeps,
    command: Option<unum_proto::client::ChatCommand>,
    capsule: Option<(String, Option<String>, serde_json::Value, String)>,
) -> Result<bool> {
    let turn = deps.turn(&conv);

    let outcome = if let Some((name, tool, args, digest)) = capsule {
        let mut stop = conv.stop_signal();
        tokio::select! {
          r=crate::agent::scheduled(&turn,&name,tool,args,&digest)=>match r{Ok(output)=>{conv.on_text(&output);conv.commit_partial().await;Ok(false)},Err(e)=>Err(e)},
          _=crate::agent::stopped(&mut stop)=>Ok(true),
        }
    } else {
        crate::agent::run(&turn, command.as_ref()).await
    };
    if let Err(e) = &outcome {
        warn!(id=%conv.id,"turn failed: {e:#}");
        conv.commit_partial().await;
        conv.error(format!("{e:#}")).await;
    }
    let result = match &outcome {
        Ok(true) => Some(TurnOutcome::Stopped),
        // Manual compaction can be a no-op. It is not a new assistant reply.
        Ok(false) if command.is_some() => None,
        Ok(false) => Some(TurnOutcome::Completed),
        Err(_) => Some(TurnOutcome::Failed),
    };
    if let Err(e) = conv.finish(result).await {
        warn!(id=%conv.id,"saving turn outcome failed: {e:#}");
        return Err(e);
    }
    outcome
}

#[cfg(test)]
mod recovery_tests {
    use super::*;
    use serde_json::json;
    use unum_proto::client::ChatCommand;

    #[tokio::test]
    async fn restart_preserves_results_but_blocks_uncertain_calls() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let route = TurnModel { provider: Uuid::nil(), model: "test".into(), context_window: None };
        for completed in [true, false] {
            let conversations = Conversations::load(db.clone()).await?;
            let conv = conversations.create("test", None).await?;
            prepare_turn(&conv, "work".into(), None, route.clone(), false, vec![]).await?;
            let msg = serde_json::from_value(
                json!({"role":"assistant","tool_calls":[{"id":"t","type":"function","function":{"name":"env_exec","arguments":"{}"}}]}),
            )?;
            conv.commit_reply(&msg).await?;
            let id = Uuid::new_v4();
            conv.tool_started(id, "env_exec", &json!({}));
            if completed {
                conv.tool_finished(id, "t", true, "saved".into()).await;
            }
            let restored = Conversations::load(db.clone()).await?.get(conv.id).await.unwrap();
            assert!(!restored.open().running);
            let resume = prepare_turn(
                &restored,
                String::new(),
                Some(&ChatCommand::Resume),
                route.clone(),
                false,
                vec![],
            )
            .await;
            assert_eq!(resume.is_ok(), completed);
            assert_eq!(restored.already_completed("env_exec", &json!({})), completed);
            let history = restored.active_history().2;
            assert_eq!(history.len(), 3);
            assert_eq!(history[2].content.as_deref(), Some(if completed { "saved" } else { INTERRUPTED }));
        }
        Ok(())
    }
}

#[cfg(test)]
mod archive_tests {
    use super::*;

    async fn send(c: &Conversation) -> Result<()> {
        let route = TurnModel { provider: Uuid::nil(), model: "test".into(), context_window: None };
        prepare_turn(c, "message".into(), None, route, false, vec![]).await
    }

    #[tokio::test]
    async fn archive_retires_handles_and_restores_history_after_restart() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let chats = Conversations::load(db.clone()).await?;
        let old = chats.create("title", None).await?;
        let id = old.id;
        send(&old).await?;
        assert!(chats.archive(id).await.is_err());
        old.finish(Some(TurnOutcome::Completed)).await?;
        let seq = old.open().result_seq;
        assert!(seq > 0);
        assert!(old.mark_read(seq).await?);
        assert!(chats.archive(id).await?);
        assert!(!chats.archive(id).await?);
        assert!(chats.get(id).await.is_none());
        assert!(send(&old).await.is_err());
        let chats = Conversations::load(db).await?;
        assert!(chats.list().await.is_empty());
        let listing = chats.archived().await?;
        assert_eq!(listing.days, 0);
        assert_eq!(listing.conversations[0].conversation.id, id);
        assert_eq!(chats.archived_items(id).await?.unwrap().len(), 1);
        assert!(chats.restore(id).await?);
        assert!(!chats.restore(id).await?);
        assert!(chats.archived_items(id).await?.is_none());
        let fresh = chats.get(id).await.unwrap();
        assert_eq!(fresh.with(|s| (s.status.result_seq, s.status.read_seq)), (seq, seq));
        assert_eq!(fresh.active_history().2.len(), 1);
        assert!(send(&old).await.is_err());
        send(&fresh).await?;
        fresh.finish(Some(TurnOutcome::Completed)).await?;
        old.persist().await?;
        assert_eq!(Conversations::load(chats.db.clone()).await?.get(id).await.unwrap().open().items.len(), 2);
        Ok(())
    }

    #[tokio::test]
    async fn archive_and_turn_admission_are_exclusive() -> Result<()> {
        let chats = Conversations::load(Db::connect("sqlite::memory:").await?).await?;
        let scheduled = chats.create_run("task", None, true).await?;
        assert!(chats.archive(scheduled.id).await.is_err());
        let c = chats.create("chat", None).await?;
        let (archive, turn) = tokio::join!(chats.archive(c.id), send(&c));
        assert!(matches!((archive, turn), (Ok(true), Err(_)) | (Err(_), Ok(()))));
        Ok(())
    }

    #[tokio::test]
    async fn archive_cleanup_is_scoped_and_keeps_attachments() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let chats = Conversations::load(db.clone()).await?;
        let project = Uuid::new_v4();
        let scoped = chats.create("project", Some(project)).await?.id;
        let global = chats.create("global", None).await?.id;
        sqlx::query("INSERT INTO attachments (id, conversation_id, name, mime, size, created_at) VALUES ('file',$1,'a','text/plain',1,0)")
            .bind(global.to_string()).execute(&db.pool).await?;
        assert!(chats.archive(scoped).await?);
        assert!(chats.archive(global).await?);
        chats.delete_project_archives(project).await?;
        assert!(chats.archived_items(scoped).await?.is_none());
        assert!(!chats.delete_scheduled(global).await?);
        assert!(chats.delete(global).await?);
        assert!(!chats.delete(global).await?);
        assert_eq!(
            sqlx::query_scalar::<_, String>("SELECT conversation_id FROM attachments WHERE removal='' ")
                .fetch_one(&db.pool)
                .await?,
            global.to_string()
        );
        Ok(())
    }

    #[tokio::test]
    async fn retention_rolls_back_and_worker_rechecks_policy() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let chats = Conversations::load(db.clone()).await?;
        let active = chats.create("active", None).await?.id;
        for _ in 0..2 {
            assert!(chats.archive(chats.create("old", None).await?.id).await?);
        }
        sqlx::query("UPDATE conversations SET archived_at=$1 WHERE archived_at IS NOT NULL")
            .bind(now() as i64 - 7 * 86400)
            .execute(&db.pool)
            .await?;
        let recent = chats.create("recent", None).await?.id;
        assert!(chats.archive(recent).await?);
        for days in [365, 180, 90, 30, 0] {
            chats.set_archive_days(days, 0).await?;
        }
        assert!(chats.set_archive_days(1, 5).await.is_err());
        assert!(chats.set_archive_days(7, -1).await.is_err());
        assert!(chats.set_archive_days(7, 1).await.is_err());
        chats.expire_if_current(7).await?;
        let listing = chats.archived().await?;
        assert_eq!(listing.days, 0);
        assert_eq!(listing.conversations.len(), 3);
        chats.set_archive_days(7, 2).await?;
        assert_eq!(chats.archived().await?.conversations.len(), 1);
        sqlx::query("UPDATE conversations SET archived_at=1 WHERE id=$1")
            .bind(recent.to_string())
            .execute(&db.pool)
            .await?;
        let chats = Conversations::load(db).await?;
        chats.expire_archives().await?;
        assert!(chats.archived().await?.conversations.is_empty());
        assert!(chats.get(active).await.is_some());
        Ok(())
    }
}
