//! Conversations: stored transcripts and the turn that may be running.
//!
//! A turn runs in its own task, not in the WebSocket that started it. A
//! client that reloads, or another device, opens the conversation again and
//! receives the transcript so far followed by the live events of the running
//! turn. Conversations live in the database; the running ones are also kept
//! in memory with their live event channel.

mod archive;
mod background;
mod branching;
mod context_usage;
mod controls;
mod dialog;
mod entries;
mod goal;
mod persistence;
mod queue;
mod report_budget;
mod repository;
mod requests;
mod resume;
mod runtime;
pub(crate) mod search;
mod sidebar;
mod streaming;
mod turns;
mod usage;

pub(crate) use archive::ArchiveRequest;
pub(crate) use goal::validate_objective;
pub(crate) use repository::PageRequest;
use repository::{ConversationRepository, Recovery, activity_from};
use runtime::RuntimeManager;
pub(crate) use sidebar::Sidebar;
#[cfg(test)]
use turns::prepare_input;
pub use turns::{execute_turn, prepare_turn, start_turn};
use turns::{prepare_locked, user_message};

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
        Activity, ArchiveList, ArchivedConversation, ContextUsage, ConversationActivity, ConversationPage,
        ConversationState, ConversationSummary, CoreToClient, Goal, GoalStatus, Phase, RequestKind,
        RequestResponse, RequestState, SendMode, TranscriptItem, TurnModel, TurnOutcome, UsageTotal,
    },
    subagents::Run,
    vault::PutSecret,
};
use uuid::Uuid;

use crate::prompts::reference;
use crate::{Environments, Vault, db::Db, llm::LlmClient, llm::Message};

/// How a request was answered, as the agent loop sees it. Credential values
/// never appear here: they went to the vault and only the id comes back.
#[derive(Debug, Clone)]
pub enum Answer {
    Approved,
    ApprovedCapsule,
    ApprovedChat,
    ApprovedService,
    ApprovedTool,
    Denied,
    Chosen(usize),
    Answers(Vec<unum_proto::client::QuestionAnswer>),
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
    goal: Option<Goal>,
    #[serde(default)]
    reports: Vec<serde_json::Value>,
    #[serde(default)]
    scheduled: bool,
    summary: ConversationSummary,
    /// Model-facing history without the system prompt.
    history: Vec<Message>,
    /// Client-facing transcript.
    items: Vec<TranscriptItem>,
    /// Next-input estimate for committed history only.
    #[serde(default)]
    usage: Option<ContextUsage>,
    #[serde(default)]
    observation: Option<Observation>,
}

pub(crate) const NO_RESUME: &str = "No safe checkpoint. Check the last action before continuing.";
const FORK_PENDING: &str = "No result at branch time. Check the original chat before retrying.";
const INTERRUPTED: &str = "Server restarted during this turn. Check any side effects before retrying.";

// Providers accept images in user messages, but these are tool outputs, not
// owner prompts. Real user uploads always include an appended attachment list.
fn is_capture(m: &Message) -> bool {
    m.role == "user"
        && !m.media.is_empty()
        && matches!(
            m.content.as_deref(),
            Some(reference::attachments::CAPTURE | reference::attachments::MEDIA)
        )
}

fn owner_prompt(m: &Message) -> bool {
    m.role == "user" && !is_capture(m)
}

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
            .take_while(|m| !owner_prompt(m))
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
    fn interrupt(&mut self, progress: &mut entries::Progress, recovery: Recovery) {
        if let Some(goal) = self.goal.as_mut().filter(|g| g.status == GoalStatus::Active) {
            goal.status = GoalStatus::Paused;
            goal.reason = Some(INTERRUPTED.into());
        }
        let foreground = recovery == Recovery::Foreground;
        for (index, item) in self.items.iter_mut().enumerate().rev() {
            match item {
                TranscriptItem::Request { state, .. } if matches!(state, RequestState::Pending) => {
                    progress.mark(index);
                    *state = RequestState::Cancelled
                }
                TranscriptItem::Tool { ok, output, .. } if foreground && ok.is_none() => {
                    progress.mark(index);
                    *ok = Some(false);
                    *output = Some(INTERRUPTED.into());
                }
                _ => {}
            }
        }
        if !foreground {
            return;
        }
        self.close_missing_calls(INTERRUPTED);
        self.items.push(TranscriptItem::Error { message: INTERRUPTED.into() });
    }

    // A failed save before dispatch (or between calls) must not leave invalid
    // provider history or turn an uncertain write into a resumable operation.
    fn close_missing_calls(&mut self, reason: &str) {
        if let Some(i) = self.history.iter().rposition(|m| m.role != "tool") {
            for call in self.history[i].tool_calls.clone() {
                if !self.history[i + 1..].iter().any(|m| m.tool_call_id.as_ref() == Some(&call.id)) {
                    let missing = Message::tool(call.id, reason);
                    if let Some(usage) = &mut self.usage {
                        usage.history += crate::context::message_cost(
                            crate::context::tokenizer_for(&usage.model),
                            &missing,
                        );
                    }
                    self.history.push(missing);
                }
            }
        }
    }
}

// Absolute history indices are stable across compaction. Zero means uncached.
// Only one tokenizer is retained so previews can't grow memory without bound.
#[derive(Default)]
struct Costs {
    tokenizer: Option<&'static tiktoken_rs::CoreBPE>,
    values: Vec<usize>,
}
impl Costs {
    fn select(&mut self, tokenizer: &'static tiktoken_rs::CoreBPE, len: usize) {
        if !self.tokenizer.is_some_and(|t| std::ptr::eq(t, tokenizer)) {
            self.tokenizer = Some(tokenizer);
            self.values.clear();
        }
        self.values.resize(len, 0);
    }
}

#[derive(Default)]
struct StreamCost {
    last: Option<std::time::Instant>,
    tokens: usize,
}

// An observation applies to one immutable prefix under the same model,
// tool schema and checkpoint. Never carry a correction across a compaction.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct Observation {
    pub key: [u8; 32],
    pub offset: usize,
    pub estimated: usize,
    pub actual: usize,
}

// Flatten the old usage JSON so previous releases can still read these rows.
#[derive(Serialize, Deserialize)]
struct SavedProjection {
    #[serde(flatten)]
    usage: ContextUsage,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    observation: Option<Observation>,
}

struct Waiter {
    tx: oneshot::Sender<Answer>,
    // Bound to this live request by browser_fill_secret, never restored from transcript metadata.
    page_origin: Option<String>,
}

struct State {
    background: HashMap<Uuid, watch::Sender<bool>>,
    dialogs: HashMap<Uuid, dialog::Inbox>,
    hold_reports: bool,
    capsule_edits: HashMap<String, (u64, i64, String)>,
    queue: queue::Queue,
    // Ephemeral (message, socket) reservation, never a persisted pause.
    queue_edit: Option<(Uuid, Uuid)>,
    // Absolute history position of the current goal projection, never part of the transcript.
    goal_anchor: Option<usize>,
    fixed_cost: Option<([u8; 32], usize)>,
    costs: Costs,
    stream: StreamCost,
    revision: u64,
    status: ConversationActivity,
    stored: Stored,
    persisted: entries::Progress,
    inspectors: HashMap<Uuid, watch::Sender<()>>,
    activity: Option<Activity>,
    /// Requests the running turn is waiting on.
    waiting: HashMap<Uuid, Waiter>,
    committed: Option<ConversationActivity>,
    // Only live runtimes retain their last visible summary, never the entire sidebar.
    committed_summary: Option<ConversationSummary>,
    /// Assistant text streamed in the current step, not yet committed.
    partial: Option<String>,
    // Prefix already placed in the transcript before interleaved public summaries.
    displayed: usize,
    reasoning_since: Option<std::time::Instant>,
    deleted: bool,
    turn_trigger: &'static str,
    unattended: bool,
    attention: bool,
}

impl State {
    fn projection(&self, after: Option<&ContextUsage>, checkpoint: bool) -> Result<Option<String>> {
        Ok(after
            .or(self.stored.usage.as_ref())
            .map(|usage| {
                serde_json::to_string(&SavedProjection {
                    usage: usage.clone(),
                    observation: if checkpoint { None } else { self.stored.observation.clone() },
                })
            })
            .transpose()?)
    }

    fn visible_usage(&self) -> Option<ContextUsage> {
        let mut usage = self.stored.usage.clone()?;
        usage.history += self.stream.tokens;
        Some(usage)
    }
    fn handoff(&self) -> (usize, String) {
        self.stored
            .items
            .iter()
            .rev()
            .find_map(|i| match i {
                TranscriptItem::Compacted { checkpoint: c }
                    if c.covered_until >= self.persisted.history_base
                        && c.covered_until <= self.persisted.history_base + self.stored.history.len() =>
                {
                    Some((c.covered_until, c.summary.clone()))
                }
                _ => None,
            })
            .or_else(|| self.persisted.handoff.clone())
            .unwrap_or_default()
    }
}

pub struct Conversation {
    runtime: Option<Arc<RuntimeManager>>,
    sidebar: Arc<Sidebar>,
    pub id: Uuid,
    ephemeral: bool,
    pub(crate) background_worker: bool,
    db: Db,
    state: Mutex<State>,
    events: broadcast::Sender<CoreToClient>,
    stop: watch::Sender<bool>,
    /// Serializes file writes so an older snapshot never lands last.
    save: tokio::sync::Mutex<()>,
    pub(crate) proactive_failure: Mutex<Option<([u8; 32], usize, usize)>>,
}

pub struct Conversations {
    pub sidebar: Arc<Sidebar>,
    db: Db,
    repository: ConversationRepository,
    runtimes: Arc<RuntimeManager>,
}

#[cfg(test)]
async fn seed_project(db: &Db, id: Uuid) -> Result<()> {
    sqlx::query("INSERT INTO projects(id,name,env,path,created_at,updated_at,owner_id) VALUES($1,'test','env',$1,0,0,$2)")
        .bind(id.to_string()).bind(db.owner.to_string()).execute(&db.pool).await?;
    Ok(())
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

#[derive(Debug)]
pub(crate) struct InvalidBranch(&'static str);

impl std::fmt::Display for InvalidBranch {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.0)
    }
}

impl std::error::Error for InvalidBranch {}

impl Conversations {
    pub(crate) fn scoped(&self, owner: Uuid) -> Self {
        Self::handle(self.db.scoped(owner), self.runtimes.clone())
    }
    fn handle(db: Db, runtimes: Arc<RuntimeManager>) -> Self {
        Self { sidebar: runtimes.sidebar(&db), repository: ConversationRepository(db.clone()), db, runtimes }
    }
    /// Global startup only. Recover all owners before accepting requests.
    pub async fn load(db: Db) -> Result<Self> {
        // Never resume queued work implicitly after a server restart.
        sqlx::query(
            "UPDATE conversation_queues SET paused=1, revision=revision+1 WHERE paused=0 AND pending<>'[]'",
        )
        .execute(&db.pool)
        .await?;
        let chats = Self::handle(db, Default::default());
        // Buffer only IDs and release the query before writing back.
        for (owner, id) in chats.repository.interrupted().await? {
            chats.scoped(owner.parse()?).get(id.parse()?).await?;
        }
        Ok(chats)
    }

    pub async fn list(&self) -> Result<Vec<ConversationSummary>> {
        self.repository.list().await
    }
    pub(crate) async fn page(&self, request: PageRequest) -> Result<ConversationPage> {
        self.repository.page(request).await
    }
    pub async fn summary(&self, id: Uuid) -> Result<Option<ConversationSummary>> {
        self.repository.summary(id).await
    }
    pub async fn project_count(&self, project: Uuid) -> Result<i64> {
        self.repository.project_count(project).await
    }
    pub async fn project_ids(&self, project: Uuid) -> Result<Vec<Uuid>> {
        self.repository.project_ids(project).await
    }
    pub fn current(&self, id: Uuid) -> Option<Arc<Conversation>> {
        self.runtimes.lookup(self.db.owner, id)
    }

    pub async fn get(&self, id: Uuid) -> Result<Option<Arc<Conversation>>> {
        let _slot = self.runtimes.lock(id).await;
        if let Some(c) = self.current(id) {
            return Ok(Some(c));
        }
        let Some((stored, progress, status, interrupted)) = self.repository.load(id).await? else {
            return Ok(None);
        };
        let c = Conversation::new(self.db.clone(), stored, self.sidebar.clone());
        let queue = queue::Queue::load(&self.db, id).await?;
        c.with(|st| {
            st.queue = queue;
            st.persisted = progress;
            st.status = status;
            st.committed = Some(status);
            st.committed_summary = (!st.stored.scheduled).then(|| st.stored.summary.clone());
            if interrupted == Some(Recovery::Foreground) {
                st.end(Some(TurnOutcome::Interrupted));
            }
        });
        if interrupted.is_some() {
            c.persist().await?;
        }
        Ok(Some(self.runtimes.install(c)))
    }

    async fn insert(&self, stored: Stored, source: Option<Uuid>) -> Result<Arc<Conversation>> {
        let _slot = self.runtimes.lock(stored.summary.id).await;
        let c = Conversation::new(self.db.clone(), stored, self.sidebar.clone());
        c.with(|st| st.persisted.branch_source = source);
        c.persist().await?;
        Ok(self.runtimes.install(c))
    }

    /// An empty, unsaved conversation in `project`, to measure what a new
    /// conversation would send.
    pub(crate) fn draft(&self, project: Option<Uuid>) -> Conversation {
        let summary = ConversationSummary {
            is_main: false,
            id: Uuid::new_v4(),
            title: String::new(),
            created_at: now(),
            updated_at: now(),
            project,
        };
        let mut draft = Conversation::new(
            self.db.clone(),
            Stored {
                goal: None,
                reports: vec![],
                summary,
                history: vec![],
                items: vec![],
                scheduled: false,
                observation: None,
                usage: None,
            },
            self.sidebar.clone(),
        );
        draft.ephemeral = true;
        draft
    }

    /// An unsaved, unlisted conversation nobody can answer in: a request stops it.
    pub(crate) fn unattended_draft(&self) -> Conversation {
        let draft = self.draft(None);
        draft.with(|st| {
            st.begin();
            st.unattended = true;
        });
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
            goal: None,
            reports: vec![],
            scheduled,
            summary: ConversationSummary {
                is_main: false,
                id,
                title: title_from(first_message),
                created_at: now,
                updated_at: now,
                project,
            },
            history: vec![],
            items: vec![],
            observation: None,
            usage: None,
        };
        self.insert(stored, None).await
    }

    pub async fn archive(&self, id: Uuid) -> Result<bool> {
        let Some(c) = self.get(id).await? else { return Ok(false) };
        if c.summary().is_main {
            return Ok(false);
        }
        // prepare_turn takes this lock before admitting a turn. Snapshot even if
        // finish just cleared activity and its final save is still queued.
        let _slot = self.runtimes.lock(id).await;
        let _save = c.save.lock().await;
        let _publication = self.sidebar.publication.read().await;
        if !self.current(id).is_some_and(|live| Arc::ptr_eq(&live, &c)) {
            return Ok(false);
        }
        let (delta, updated, usage, status, reports) = c.with(|st| -> Result<_> {
            anyhow::ensure!(
                !st.stored.scheduled && st.activity.is_none() && st.background.is_empty(),
                "Conversation scheduled or busy"
            );
            Ok((
                st.persisted.snapshot(&st.stored, &[])?,
                st.stored.summary.updated_at,
                st.projection(None, false)?,
                st.sidebar_status(),
                serde_json::to_string(&st.stored.reports)?,
            ))
        })?;
        let mut tx = self.db.pool.begin().await?;
        let result = sqlx::query(
            "UPDATE conversations SET archived_at=$1, updated_at=$2, history_count=$3, item_count=$4, usage=$5, running=0, activity=$7, background_reports=$8 \
             WHERE id=$6 AND owner_id=$9 AND archived_at IS NULL AND scheduled=0 AND is_main=0",
        )
        .bind(now() as i64)
        .bind(updated as i64)
        .bind(delta.history as i64)
        .bind(delta.items as i64)
        .bind(usage)
        .bind(id.to_string())
        .bind(serde_json::to_string(&status)?)
        .bind(reports).bind(self.db.owner.to_string())
        .execute(&mut *tx).await?;
        if result.rows_affected() == 0 {
            return Ok(false);
        }
        delta.write(&mut tx, self.db.owner, id).await?;
        tx.commit().await?;
        // Permanently retire this handle, including on a subsequent restore.
        c.with(|st| st.deleted = true);
        self.runtimes.retire(self.db.owner, id);
        self.sidebar.remove(id);
        Ok(true)
    }

    pub async fn restore(&self, id: Uuid) -> Result<bool> {
        let _slot = self.runtimes.lock(id).await;
        let _publication = self.sidebar.publication.read().await;
        let mut tx = self.db.pool.begin().await?;
        // Claim only a still-archived row; decode before committing so malformed
        // data cannot leave a conversation invisible in both lists.
        let Some(row) = sqlx::query(
            "UPDATE conversations SET archived_at=NULL WHERE id=$1 AND owner_id=$2 AND archived_at IS NOT NULL \
             AND (project_id IS NULL OR project_id IN (SELECT id FROM projects WHERE owner_id=$2)) RETURNING *",
        )
        .bind(id.to_string()).bind(self.db.owner.to_string())
        .fetch_optional(&mut *tx)
        .await?
        else {
            return Ok(false);
        };
        entries::decode(&mut tx, self.db.owner, &row).await?;
        let status = activity_from(&row, id)?;
        tx.commit().await?;
        self.sidebar.conversations_changed();
        self.sidebar.publish(None, status);
        Ok(true)
    }

    pub(crate) async fn archived_item_page(
        &self,
        id: Uuid,
        before: usize,
        limit: usize,
    ) -> Result<Option<(usize, Vec<TranscriptItem>)>> {
        self.repository.items(id, true, before, limit).await
    }

    #[cfg(test)]
    pub async fn archived_items(&self, id: Uuid) -> Result<Option<Vec<TranscriptItem>>> {
        Ok(self.archived_item_page(id, usize::MAX, usize::MAX).await?.map(|(_, items)| items))
    }

    pub async fn delete_project_archives(&self, project: Uuid) -> Result<()> {
        let result = sqlx::query(
            "DELETE FROM conversations WHERE project_id=$1 AND owner_id=$2 AND archived_at IS NOT NULL",
        )
        .bind(project.to_string())
        .bind(self.db.owner.to_string())
        .execute(&self.db.pool)
        .await?;
        self.sidebar.archives_deleted(result.rows_affected());
        Ok(())
    }

    async fn archive_days(&self) -> Result<i64> {
        Ok(sqlx::query_scalar("SELECT days FROM archive_retention WHERE owner_id=$1")
            .bind(self.db.owner.to_string())
            .fetch_optional(&self.db.pool)
            .await?
            .unwrap_or(0))
    }

    pub async fn set_archive_days(&self, days: i64, max_deletions: i64) -> Result<()> {
        anyhow::ensure!(matches!(days, 0 | 7 | 30 | 90 | 180 | 365), "invalid retention period");
        anyhow::ensure!(max_deletions >= 0, "invalid deletion limit");
        let mut tx = self.db.pool.begin().await?;
        let change = sqlx::query("INSERT INTO archive_retention(days,owner_id) VALUES($1,$2) ON CONFLICT(owner_id) DO UPDATE SET days=excluded.days WHERE archive_retention.days<>excluded.days")
            .bind(days).bind(self.db.owner.to_string())
            .execute(&mut *tx)
            .await?;
        let deleted = self.delete_due(&mut tx, days).await?;
        anyhow::ensure!(deleted <= max_deletions as u64, "Archive changed. Refresh and try again.");
        tx.commit().await?;
        if change.rows_affected() > 0 {
            self.db.changed("settings");
        }
        self.sidebar.archives_deleted(deleted);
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
        // Recheck under the same row lock as a policy change.
        // A stale worker cannot delete after a longer policy commits.
        let removed = if sqlx::query("UPDATE archive_retention SET days=days WHERE owner_id=$2 AND days=$1")
            .bind(days)
            .bind(self.db.owner.to_string())
            .execute(&mut *tx)
            .await?
            .rows_affected()
            != 0
        {
            self.delete_due(&mut tx, days).await?
        } else {
            0
        };
        tx.commit().await?;
        self.sidebar.archives_deleted(removed);
        Ok(removed)
    }

    async fn delete_due(&self, tx: &mut sqlx::Transaction<'_, sqlx::Postgres>, days: i64) -> Result<u64> {
        if days == 0 {
            return Ok(0);
        }
        Ok(sqlx::query("DELETE FROM conversations WHERE archived_at <= $1 AND owner_id=$2")
            .bind(now() as i64 - days * 86400)
            .bind(self.db.owner.to_string())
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
        let _slot = self.runtimes.lock(id).await;
        let c = self.current(id);
        let _guard = match &c {
            Some(c) => Some(c.save.lock().await),
            None => None,
        };
        let _publication = self.sidebar.publication.read().await;
        let row = sqlx::query(
            "DELETE FROM conversations WHERE id=$1 AND owner_id=$3 AND is_main=0 AND ($2=0 OR (scheduled<>0 AND archived_at IS NULL)) \
             RETURNING scheduled, archived_at",
        )
        .bind(id.to_string())
        .bind(i64::from(scheduled_only)).bind(self.db.owner.to_string())
        .fetch_optional(&self.db.pool)
        .await?;
        let Some(row) = row else { return Ok(false) };
        if let Some(c) = &c {
            c.with(|st| {
                st.deleted = true;
                st.inspectors.clear();
            });
            c.stop();
        }
        self.runtimes.retire(self.db.owner, id);
        if row.try_get::<Option<i64>, _>("archived_at")?.is_some() {
            self.sidebar.archives_deleted(1);
        } else if row.try_get::<i64, _>("scheduled")? == 0 {
            self.sidebar.remove(id);
        }
        Ok(true)
    }
}

fn summary_from(row: &sqlx::postgres::PgRow) -> Result<ConversationSummary> {
    Ok(ConversationSummary {
        is_main: row.try_get::<i64, _>("is_main")? != 0,
        id: row.get::<String, _>("id").parse()?,
        title: row.get("title"),
        created_at: row.get::<i64, _>("created_at") as u64,
        updated_at: row.get::<i64, _>("updated_at") as u64,
        project: row.get::<Option<String>, _>("project_id").and_then(|p| p.parse().ok()),
    })
}

fn stored_from(row: &sqlx::postgres::PgRow) -> Result<Stored> {
    let saved = row
        .try_get::<Option<String>, _>("usage")
        .ok()
        .flatten()
        .and_then(|u| serde_json::from_str::<SavedProjection>(&u).ok())
        // Old rows sometimes mixed a measured input with estimated output.
        .filter(|u| !u.usage.measured);
    Ok(Stored {
        goal: row.try_get::<Option<String>, _>("goal")?.map(|s| serde_json::from_str(&s)).transpose()?,
        reports: serde_json::from_str(&row.try_get::<String, _>("background_reports")?)?,
        scheduled: row.try_get::<i64, _>("scheduled")? != 0,
        summary: summary_from(row)?,
        history: Vec::new(),
        items: Vec::new(),
        observation: saved.as_ref().and_then(|p| p.observation.clone()),
        usage: saved.map(|p| p.usage),
    })
}

pub(crate) use entries::{PAGE, lazy_tail};

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Window {
    Full,
    Turns,
    Bounded,
    Lazy,
}

impl Window {
    pub(crate) fn page(bounded: bool, lazy: bool) -> Self {
        if !bounded {
            Self::Turns
        } else if lazy {
            Self::Lazy
        } else {
            Self::Bounded
        }
    }
}

/// What a client receives when it opens a conversation.
pub struct Opened {
    pub goal: Option<Goal>,
    pub queue: CoreToClient,
    pub item_start: usize,
    pub turn_start: usize,
    pub latest_route: Option<TurnModel>,
    pub pending_requests: Vec<TranscriptItem>,
    pub active_runs: Vec<Run>,
    pub pending_delegations: Vec<Uuid>,
    pub usage: Option<ContextUsage>,
    pub revision: u64,
    pub items: Vec<TranscriptItem>,
    pub running: bool,
    pub result_seq: u64,
    pub activity: Option<Activity>,
    pub events: broadcast::Receiver<CoreToClient>,
}

pub(crate) fn delegation_tool(name: &str) -> bool {
    matches!(name, "subagent_run" | "subagent_spawn" | "subagent_resume")
}

fn latest_model(items: &[TranscriptItem]) -> Option<TurnModel> {
    items.iter().rev().find_map(|item| match item {
        TranscriptItem::User { route, .. } => Some(route.clone()),
        _ => None,
    })?
}

impl Conversation {
    fn new(db: Db, stored: Stored, sidebar: Arc<Sidebar>) -> Self {
        let (events, _) = broadcast::channel(EVENT_BUFFER);
        let (stop, _) = watch::channel(false);
        Self {
            sidebar,
            runtime: None,
            ephemeral: false,
            background_worker: false,
            id: stored.summary.id,
            db,
            state: Mutex::new(State {
                background: Default::default(),
                dialogs: Default::default(),
                hold_reports: true,
                capsule_edits: Default::default(),
                queue: Default::default(),
                queue_edit: None,
                goal_anchor: None,
                fixed_cost: None,
                costs: Costs::default(),
                stream: StreamCost::default(),
                revision: 0,
                status: ConversationActivity {
                    id: stored.summary.id,
                    project: stored.summary.project,
                    ..Default::default()
                },
                persisted: entries::Progress::for_items(&stored.items),
                stored,
                inspectors: Default::default(),
                activity: None,
                waiting: HashMap::new(),
                committed: None,
                committed_summary: None,
                partial: None,
                displayed: 0,
                reasoning_since: None,
                deleted: false,
                turn_trigger: "user",
                unattended: false,
                attention: false,
            }),
            events,
            stop,
            save: tokio::sync::Mutex::new(()),
            proactive_failure: Default::default(),
        }
    }

    // A private model history, never inserted into the conversation list or database.
    pub(crate) fn child(&self, task: String) -> Self {
        let mut summary = self.summary();
        summary.id = Uuid::new_v4();
        summary.title.clear();
        summary.is_main = false;
        let mut child = Self::new(
            self.db.clone(),
            Stored {
                goal: None,
                reports: vec![],
                summary,
                history: vec![Message::user(task)],
                items: vec![],
                scheduled: false,
                observation: None,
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
            let Some((index, run)) =
                st.stored.items.iter_mut().enumerate().rev().find_map(|(i, item)| match item {
                    TranscriptItem::Subagent { run } if run.id == id => Some((i, run)),
                    _ => None,
                })
            else {
                return;
            };
            if !run.status.active() {
                return;
            }
            st.persisted.mark(index);
            update(run);
            if let Some(tx) = st.inspectors.get(&id) {
                tx.send_replace(());
            }
            // Linearize cancellation and terminal publication once. A late
            // signal must not suppress the report of an already completed run.
            if !run.status.active() && st.background.get(&id).is_some_and(|tx| *tx.borrow()) {
                run.status = unum_proto::subagents::Status::Cancelled;
                run.result = None;
            }
            if !text_only || !run.status.active() {
                let run = run.clone();
                if !run.status.active() {
                    st.inspectors.remove(&id);
                    Self::finish_background(st, &run);
                }
                self.emit_locked(st, CoreToClient::Subagent { run });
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

    /// The model of the last message, which later turns keep.
    pub fn route(&self) -> Option<TurnModel> {
        self.with(|st| latest_model(&st.stored.items))
    }

    pub fn summary(&self) -> ConversationSummary {
        self.state.lock().unwrap().stored.summary.clone()
    }

    async fn prefix<T: serde::de::DeserializeOwned>(&self, stream: &str, end: usize) -> Result<Vec<T>> {
        if end == 0 {
            return Ok(vec![]);
        }
        let mut conn = self.db.pool.acquire().await?;
        entries::range(&mut conn, self.db.owner, self.id, stream, 0, end).await
    }

    pub(crate) async fn open_socket(&self, window: Window) -> Result<Opened> {
        let mut snapshot = {
            let _guard = self.save.lock().await;
            let mut opened = self.snapshot(window);
            if window == Window::Lazy {
                entries::fill_snapshot(self, &mut opened).await?;
            }
            opened
        };
        if window == Window::Full && snapshot.item_start != 0 {
            let mut items = self.prefix::<TranscriptItem>("items", snapshot.item_start).await?;
            items.append(&mut snapshot.items);
            snapshot.items = items;
            snapshot.item_start = 0;
            snapshot.turn_start = 0;
        }
        Ok(snapshot)
    }

    pub async fn saved_run(&self, id: Uuid) -> Result<Option<Run>> {
        let row=sqlx::query_scalar::<_,String>("SELECT payload FROM conversation_entries e JOIN conversations c ON c.id=e.conversation_id WHERE e.conversation_id=$1 AND e.run_id=$2 AND e.owner_id=c.owner_id AND c.owner_id=$3 AND c.archived_at IS NULL")
            .bind(self.id.to_string()).bind(id.to_string()).bind(self.db.owner.to_string()).fetch_optional(&self.db.pool).await?;
        if let Some(data) = row
            && let TranscriptItem::Subagent { run } = serde_json::from_str(&data)?
            && run.id == id
            && !run.status.active()
        {
            return Ok(Some(run));
        }
        Ok(None)
    }

    pub fn open(&self) -> Opened {
        self.snapshot(Window::Full)
    }

    /// Transcript so far plus a subscription to what follows. Taken under one
    /// lock with every emit, so no event falls between the two.
    fn snapshot(&self, window: Window) -> Opened {
        let st = self.state.lock().unwrap();
        let partial = st.partial.as_ref().map(|s| &s[st.displayed..]).filter(|p| !p.is_empty());
        let limit = PAGE - usize::from(partial.is_some());
        let stored = &st.stored.items;
        let (start, mut items) = if window == Window::Lazy {
            entries::lazy_tail(stored, st.persisted.item_base, limit)
        } else {
            let start = match window {
                Window::Bounded => entries::send_start(stored, stored.len().saturating_sub(limit)),
                Window::Turns if st.background.is_empty() => entries::start(stored, PAGE),
                _ => 0,
            };
            (start, stored[start..].to_vec())
        };
        let prefix = &stored[..start];
        if let Some(p) = partial {
            items.push(TranscriptItem::Assistant {
                text: p.to_owned(),
                usage_calls: vec![],
                usage_total: None,
            });
        }
        let mut pending_requests = Vec::new();
        let mut active_runs = Vec::new();
        let mut pending_delegations = Vec::new();
        let mut latest_route = None;
        if matches!(window, Window::Bounded | Window::Lazy) {
            latest_route = latest_model(&st.stored.items);
            for item in prefix {
                match item {
                    TranscriptItem::Request { state: RequestState::Pending, .. } => {
                        pending_requests.push(item.clone())
                    }
                    TranscriptItem::Subagent { run } if run.status.active() => active_runs.push(run.clone()),
                    TranscriptItem::Tool { id, name, ok: None, .. } if delegation_tool(name) => {
                        pending_delegations.push(*id)
                    }
                    _ => {}
                }
            }
        }
        Opened {
            latest_route,
            pending_requests,
            active_runs,
            pending_delegations,
            goal: st.stored.goal.clone(),
            queue: st.queue.event(),
            item_start: st.persisted.item_base + start,
            turn_start: st.persisted.turn_base + entries::users(prefix),
            usage: st.visible_usage(),
            revision: st.revision,
            items,
            running: st.activity.is_some(),
            result_seq: st.status.result_seq,
            activity: st.activity.clone(),
            events: self.events.subscribe(),
        }
    }

    /// Asks the running turn to stop. Text streamed so far is kept.
    pub fn stop(&self) {
        self.with(|st| {
            self.stop.send_replace(true);
            st.hold_reports = true;
            for tx in st.background.values() {
                tx.send_replace(true);
            }
        });
    }

    fn emit_locked(&self, _st: &State, ev: CoreToClient) {
        let _ = self.events.send(ev);
    }

    fn with<R>(&self, f: impl FnOnce(&mut State) -> R) -> R {
        f(&mut self.state.lock().unwrap())
    }

    pub(crate) async fn error(&self, message: String) {
        self.with(|st| {
            st.stored.close_missing_calls(INTERRUPTED);
            st.stored.items.push(TranscriptItem::Error { message: message.clone() });
            self.emit_locked(st, CoreToClient::Error { message });
        });
        self.persist_logged().await;
    }

    async fn finish(&self, outcome: Option<TurnOutcome>) -> Result<()> {
        let guard = self.save.lock().await;
        // Each ask future owns its Pending guard. Other turns and background
        // approvals may still be waiting after this foreground reply ends.
        let outcome = if *self.stop.borrow() && outcome != Some(TurnOutcome::Failed) {
            Some(TurnOutcome::Stopped)
        } else {
            outcome
        };
        // A failed pause must not strand the foreground or let a queued wake
        // start more work. Still finalize and publish the turn below.
        let pause =
            if matches!(outcome, Some(TurnOutcome::Failed | TurnOutcome::Stopped | TurnOutcome::Interrupted))
                && !self.with(|st| st.queue.interrupt.is_some())
            {
                self.pause_locked().await
            } else {
                Ok(())
            };
        // An active goal must never leak into the next queued or background turn.
        // Normally the agent has already resolved or paused it at its last boundary.
        let previous = self.with(|st| {
            let previous = st.status;
            if let Some(mut goal) = st.stored.goal.clone().filter(|g| g.status == GoalStatus::Active) {
                goal.status = GoalStatus::Paused;
                goal.reason = Some(
                    match outcome {
                        Some(TurnOutcome::Failed) => "Goal turn failed",
                        Some(TurnOutcome::Stopped) => "Stopped by user",
                        _ => "Goal turn ended without a final report",
                    }
                    .into(),
                );
                // Fail closed in memory even if the final save fails. On disk an
                // uncommitted turn still has its running bit for restart recovery.
                self.publish_goal(st, Some(goal));
            }
            self.end_reasoning(st);
            st.activity = None;
            st.end(outcome);
            // A no-op command (e.g. compaction) must not undo a stop or
            // reactivate reports loaded after a restart.
            if let Some(result) = outcome {
                st.hold_reports = result != TurnOutcome::Completed;
            }
            st.partial = None;
            st.displayed = 0;
            st.stored.summary.updated_at = now();
            previous
        });
        if let Err(error) = self.save_locked(&guard, None, &[], None, None).await {
            self.with(|st| {
                st.status = previous;
                st.end(None);
                st.hold_reports = true;
                self.emit_locked(st, CoreToClient::Error { message: "Could not save turn result".into() });
                self.emit_locked(
                    st,
                    CoreToClient::TurnDone { result_seq: previous.result_seq, stopped: true },
                );
            });
            self.pause_locked().await?;
            return Err(error);
        }
        self.with(|st| {
            st.release_prefix();
            self.emit_locked(
                st,
                CoreToClient::TurnDone {
                    result_seq: st.status.result_seq,
                    stopped: outcome == Some(TurnOutcome::Stopped),
                },
            )
        });
        pause
    }
}

/// Starts a turn in the background. Fails when one is already running.
/// Everything a turn uses besides its conversation and message.
pub struct TurnDeps {
    pub agent_id: Uuid,
    pub session: Option<Uuid>,
    pub identity: crate::prompts::Identity,
    pub instructions: unum_proto::instructions::Instructions,
    /// The configuration every step of this turn uses.
    pub prompts: crate::prompts::Config,
    pub server: Arc<crate::UserScope>,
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
            agent_id: self.agent_id,
            session: self.session,
            identity: &self.identity,
            instructions: &self.instructions,
            prompts: &self.prompts,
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
            refresh: None,
            capsule: None,
        }
    }
}

pub struct Regeneration<'a> {
    source: &'a Conversation,
    guard: tokio::sync::MutexGuard<'a, ()>,
    stored: Stored,
}

struct Direct {
    text: String,
    route: TurnModel,
    ids: Vec<Uuid>,
    refs: Vec<Uuid>,
}

enum UserInput {
    Direct(Box<Direct>, Option<Goal>),
    Queued(Box<queue::Promotion>),
}

#[cfg(test)]
mod archive_tests;
#[cfg(test)]
mod recovery_tests;
