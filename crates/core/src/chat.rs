//! Conversations: stored transcripts and the turn that may be running.
//!
//! A turn runs in its own task, not in the WebSocket that started it. A
//! client that reloads, or another device, opens the conversation again and
//! receives the transcript so far followed by the live events of the running
//! turn. Conversations live in the database; the running ones are also kept
//! in memory with their live event channel.

mod archive;
pub(crate) use archive::ArchiveRequest;
mod background;
mod controls;
mod dialog;
mod entries;
mod goal;
pub(crate) use goal::validate_objective;
mod queue;
mod report_budget;
mod repository;
mod resume;
mod runtime;
pub(crate) mod search;
mod sidebar;
mod usage;
pub(crate) use repository::PageRequest;
use repository::{ConversationRepository, Recovery, activity_from};
use runtime::RuntimeManager;
pub(crate) use sidebar::Sidebar;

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

    /// Slice each log independently: a single model message can produce many UI blocks.
    async fn slice(
        &self,
        source: &Conversation,
        request: &unum_proto::client::BranchRequest,
        files: &crate::attachments::Attachments,
    ) -> Result<Stored> {
        anyhow::ensure!(source.db.owner == self.db.owner, "Conversation unavailable");
        let (item_base, history_base) = source.with(|st| (st.persisted.item_base, st.persisted.history_base));
        let mut prefix_items = source.prefix::<TranscriptItem>("items", item_base).await?;
        let mut prefix_history = source.prefix::<Message>("history", history_base).await?;
        let mut stored = source.with(|st| -> Result<Stored> {
            if st.deleted
                || st.stored.scheduled
                || (request.regenerate && (st.activity.is_some() || !st.background.is_empty()))
            {
                bail!("Conversation unavailable or busy");
            }
            prefix_items.extend_from_slice(&st.stored.items);
            prefix_history.extend_from_slice(&st.stored.history);
            let mut original = Stored {
                goal: None,
                reports: vec![],
                items: prefix_items,
                history: prefix_history,
                summary: st.stored.summary.clone(),
                scheduled: false,
                usage: None,
                observation: None,
            };
            let mut users =
                original.items.iter().enumerate().filter(|(_, i)| matches!(i, TranscriptItem::User { .. }));
            let (start, _) = users.nth(request.turn).context("Unknown turn")?;
            let end = users.next().map_or(original.items.len(), |(i, _)| i);
            let mut prompts = original.history.iter().enumerate().filter(|(_, m)| owner_prompt(m));
            let (prompt, _) = prompts.nth(request.turn).context("Missing user message")?;
            let limit = prompts.next().map_or(original.history.len(), |(i, _)| i);
            // While a reply is running, only a later user message in both logs
            // proves that the requested turn has ended. Never copy the live tail.
            if st.activity.is_some() && (end == original.items.len() || limit == original.history.len()) {
                bail!(InvalidBranch("Cannot branch from a reply in progress"));
            }
            original.items.truncate(if request.regenerate { start + 1 } else { end });
            original.history.truncate(if request.regenerate { prompt + 1 } else { limit });
            Ok(original)
        })?;
        files.mark_removed(source.id, &mut stored.items).await?;
        if request.edited_text.is_some() || request.keep_attachments.is_some() {
            if !request.regenerate {
                bail!(InvalidBranch("Editing requires regeneration"));
            }
            let Some(TranscriptItem::User { text, attachments, .. }) = stored.items.last_mut() else {
                bail!("Missing user turn");
            };
            if let Some(edited) = &request.edited_text {
                text.clone_from(edited);
            }
            if let Some(ids) = &request.keep_attachments {
                attachments.retain(|a| a.metadata.removal.is_none() && ids.contains(&a.id));
                if attachments.len() != ids.len() {
                    bail!(InvalidBranch("Duplicate or unavailable attachment for this turn"));
                }
            }
            if text.trim().is_empty() && !attachments.iter().any(|a| a.metadata.removal.is_none()) {
                bail!(InvalidBranch("Enter a message or retain an attachment"));
            }
        }
        Ok(stored)
    }

    pub async fn branch(
        &self,
        source: &Conversation,
        request: &unum_proto::client::BranchRequest,
        files: &crate::attachments::Attachments,
    ) -> Result<Arc<Conversation>> {
        anyhow::ensure!(!request.regenerate, "Regeneration must stay in the source conversation");
        let mut stored = {
            let _guard = source.save.lock().await;
            self.slice(source, request, files).await?
        };
        // Only the source owns outstanding work. Seal the copied history without
        // signalling cancellation or replaying calls in either conversation.
        for item in &mut stored.items {
            match item {
                TranscriptItem::Request { state, .. } if matches!(state, RequestState::Pending) => {
                    *state = RequestState::Cancelled;
                }
                TranscriptItem::Tool { ok, output, .. } if ok.is_none() => {
                    *ok = Some(false);
                    *output = Some(FORK_PENDING.into());
                }
                TranscriptItem::Subagent { run } if run.status.active() => {
                    run.status = unum_proto::subagents::Status::Interrupted;
                    run.finished_at = Some(now());
                }
                _ => {}
            }
        }
        stored.close_missing_calls(FORK_PENDING);
        let id = Uuid::new_v4();
        stored.summary.id = id;
        stored.summary.is_main = false;
        stored.summary.created_at = now();
        stored.summary.updated_at = stored.summary.created_at;
        stored.summary.title = format!("⑂ {}", stored.summary.title);
        // File IDs in the transcript, tool results and model history remain identical.
        self.insert(stored, Some(source.id)).await
    }

    /// Hold the same admission lock through model resolution and the atomic rewrite.
    pub async fn regeneration<'a>(
        &self,
        source: &'a Conversation,
        request: &unum_proto::client::BranchRequest,
        files: &crate::attachments::Attachments,
    ) -> Result<Regeneration<'a>> {
        anyhow::ensure!(request.regenerate, "Regeneration required");
        let guard = source.save.lock().await;
        let stored = self.slice(source, request, files).await?;
        Ok(Regeneration { source, guard, stored })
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

    async fn delete_due(&self, tx: &mut sqlx::Transaction<'_, sqlx::Any>, days: i64) -> Result<u64> {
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

fn summary_from(row: &sqlx::any::AnyRow) -> Result<ConversationSummary> {
    Ok(ConversationSummary {
        is_main: row.try_get::<i64, _>("is_main")? != 0,
        id: row.get::<String, _>("id").parse()?,
        title: row.get("title"),
        created_at: row.get::<i64, _>("created_at") as u64,
        updated_at: row.get::<i64, _>("updated_at") as u64,
        project: row.get::<Option<String>, _>("project_id").and_then(|p| p.parse().ok()),
    })
}

fn stored_from(row: &sqlx::any::AnyRow) -> Result<Stored> {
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

    pub(crate) async fn persist(&self) -> Result<()> {
        self.save_with(None, &[], None).await
    }

    // Stage the timeline marker and checkpoint in the same existing row. Publish only
    // after a successful write, while still holding the per-conversation save lock.
    async fn save_with(
        &self,
        checkpoint: Option<unum_proto::client::Checkpoint>,
        files: &[unum_proto::client::Attachment],
        after: Option<ContextUsage>,
    ) -> Result<()> {
        let guard = self.save.lock().await;
        self.save_locked(&guard, checkpoint, files, after, None).await
    }

    async fn save_locked(
        &self,
        guard: &tokio::sync::MutexGuard<'_, ()>,
        checkpoint: Option<unum_proto::client::Checkpoint>,
        files: &[unum_proto::client::Attachment],
        after: Option<ContextUsage>,
        promotion: Option<queue::Promotion>,
    ) -> Result<()> {
        self.save_staged(
            guard,
            checkpoint,
            files,
            after,
            promotion.map(Box::new).map(UserInput::Queued),
            None,
        )
        .await
    }

    async fn save_staged(
        &self,
        _guard: &tokio::sync::MutexGuard<'_, ()>,
        checkpoint: Option<unum_proto::client::Checkpoint>,
        files: &[unum_proto::client::Attachment],
        after: Option<ContextUsage>,
        input: Option<UserInput>,
        delivery: Option<background::Delivery>,
    ) -> Result<()> {
        anyhow::ensure!(
            !self.ephemeral || files.is_empty(),
            "cannot send files from a temporary conversation"
        );
        if self.ephemeral {
            if let Some(checkpoint) = checkpoint {
                self.with(|st| st.stored.items.push(TranscriptItem::Compacted { checkpoint }));
            }
            return Ok(());
        }
        let mut extra = checkpoint
            .iter()
            .cloned()
            .map(|checkpoint| TranscriptItem::Compacted { checkpoint })
            .chain(files.iter().cloned().map(|file| TranscriptItem::AssistantAttachment { file }))
            .collect::<Vec<_>>();
        let (summary, mut delta, scheduled, running, usage, status, reports, mut goal) = {
            let st = self.state.lock().unwrap();
            if st.deleted {
                anyhow::ensure!(files.is_empty(), "conversation deleted");
                return Ok(());
            }
            let mut projected = None;
            let mut delta = st.persisted.snapshot(&st.stored, &extra)?;
            let inbox = &st.stored.reports;
            if let Some(d) = &delivery {
                if let background::Ack::Wait { tool, output, .. } = &d.ack {
                    delta.stage_wait(&st, *tool, output)?;
                }
                projected = st.stored.usage.clone().map(|mut u| {
                    u.history += d.cost;
                    u
                });
            }
            (
                st.stored.summary.clone(),
                delta,
                st.stored.scheduled,
                // Bit 1 keeps detached work in the indexed restart scan, even between turns.
                i64::from(st.activity.is_some()) | (i64::from(!st.background.is_empty()) << 1),
                if input.is_some() {
                    None
                } else {
                    st.projection(after.as_ref().or(projected.as_ref()), checkpoint.is_some())?
                },
                st.sidebar_status(),
                match &delivery {
                    Some(d) => d.ack.remaining(inbox)?,
                    None => serde_json::to_string(inbox)?,
                },
                st.stored.goal.clone(),
            )
        };
        let _publication = self.sidebar.publication.read().await;
        let mut tx = self.db.pool.begin().await?;
        // Resolve direct uploads and references in the transcript transaction. No
        // transient grants, compensating releases or uncommitted history on failure.
        let mut direct_message = None;
        let mut uploads = false;
        let mut promotion = None;
        match input {
            Some(UserInput::Direct(direct, start)) => {
                let Direct { text, route, ids, refs } = *direct;
                goal = start.or(goal);
                let attachments = crate::attachments::Attachments::reserve(
                    &mut tx,
                    self.db.owner,
                    self.id,
                    &ids,
                    &refs,
                    false,
                )
                .await?;
                uploads = ids.len() > refs.len();
                let message = user_message(&text, &attachments)?;
                let item = TranscriptItem::User { text, route: Some(route), attachments };
                delta.stage_user(&item, &message)?;
                extra.push(item);
                direct_message = Some(message);
            }
            Some(UserInput::Queued(mut p)) => {
                p.stage(&mut delta, &mut extra)?;
                uploads = p.write(&mut tx, self.db.owner, self.id).await?;
                promotion = Some(p);
            }
            None => {
                if let Some(d) = &delivery {
                    delta.stage_message(&d.message)?;
                }
            }
        }
        for file in files {
            crate::attachments::Attachments::publish(&mut tx, self.db.owner, self.id, file.id).await?;
        }
        let saved=sqlx::query(
            "INSERT INTO conversations (id, title, created_at, updated_at, history_count, item_count, project_id, scheduled, running, usage, activity, unread, background_reports, goal,owner_id) \
             VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15) \
             ON CONFLICT (id) DO UPDATE SET title = excluded.title, updated_at = excluded.updated_at, \
             history_count=excluded.history_count, item_count=excluded.item_count, scheduled = excluded.scheduled, running = excluded.running, \
             usage = excluded.usage, activity = excluded.activity, unread=excluded.unread, background_reports=excluded.background_reports, goal=excluded.goal WHERE conversations.owner_id=excluded.owner_id",
        )
        .bind(summary.id.to_string())
        .bind(&summary.title)
        .bind(summary.created_at as i64)
        .bind(summary.updated_at as i64)
        .bind(delta.history as i64)
        .bind(delta.items as i64)
        .bind(summary.project.map(|p| p.to_string()))
        .bind(i64::from(scheduled))
        .bind(running)
        .bind(usage)
        .bind(serde_json::to_string(&status)?)
        .bind(i64::from(status.result_seq>status.read_seq))
        .bind(reports)
        .bind(goal.as_ref().map(serde_json::to_string).transpose()?).bind(self.db.owner.to_string())
        .execute(&mut *tx)
        .await
        .context("save conversation")?;
        anyhow::ensure!(saved.rows_affected() == 1, "Conversation unavailable");
        delta.write(&mut tx, self.db.owner, self.id).await?;
        tx.commit().await?;
        if uploads || !files.is_empty() || delta.changes_gallery() {
            self.sidebar.files_changed(self.id);
        }
        let (previous, changed) = self.with(|st| {
            self.publish_goal(st, goal);
            st.persisted.committed(&delta);
            st.status = status;
            // Appends that raced the commit take precedence in the live stream.
            // Rewrite all overlapped staged slots on the next save.
            let end = delta.items - st.persisted.item_base;
            if st.stored.items.len() > end - extra.len() {
                for index in end - extra.len()..end {
                    st.persisted.mark(index);
                }
            }
            st.stored.items.extend(extra);
            if let Some(message) = direct_message {
                st.stored.history.push(message);
            } else if let Some(p) = promotion {
                p.publish(self, st);
            } else if let Some(d) = delivery {
                d.ack.publish(self, st);
                self.append(st, (d.message, d.cost));
            }
            for file in files {
                self.emit_locked(st, CoreToClient::AssistantAttachment { file: file.clone() });
            }
            if let Some(checkpoint) = checkpoint {
                self.emit_locked(st, CoreToClient::Compacted { checkpoint });
                st.stored.observation = None;
                st.stored.usage = after;
                self.publish_usage(st);
            }
            let visible = (!scheduled).then_some(summary);
            let changed = st.committed_summary != visible;
            let previous = st.committed.replace(status).filter(|_| st.committed_summary.is_some());
            st.committed_summary = visible;
            (previous, changed)
        });
        if scheduled && changed {
            self.sidebar.remove(self.id);
        } else if !scheduled {
            if changed {
                self.sidebar.conversations_changed();
            }
            self.sidebar.publish(previous, status);
        }
        Ok(())
    }

    pub(crate) async fn persist_logged(&self) {
        if let Err(e) = self.persist().await {
            warn!(id = %self.id, "saving conversation failed: {e:#}");
        }
    }

    // ---- turn steps, used by the agent loop

    pub(crate) fn skill_in_context(&self, args: &serde_json::Value, output: &str) -> bool {
        self.with(|st| {
            let start = st.handoff().0 - st.persisted.history_base;
            crate::skill_tools::already_loaded(&st.stored.history[start..], args, output)
        })
    }

    #[cfg(test)]
    pub(crate) fn active_history(&self) -> (usize, String, Vec<Message>) {
        self.with(|st| {
            let (offset, summary) = st.handoff();
            (offset, summary, st.stored.history[offset - st.persisted.history_base..].to_vec())
        })
    }

    pub(crate) fn fixed_cost(&self, key: [u8; 32], compute: impl FnOnce() -> usize) -> usize {
        if let Some((_, cost)) = self.with(|st| st.fixed_cost.filter(|(k, _)| *k == key)) {
            return cost;
        }
        let cost = compute();
        self.with(|st| st.fixed_cost = Some((key, cost)));
        cost
    }

    pub(crate) fn observation(&self) -> Option<Observation> {
        self.with(|st| st.stored.observation.clone())
    }
    pub(crate) fn observe(&self, key: [u8; 32], estimated: usize, actual: usize) {
        self.with(|st| {
            let offset = st.handoff().0;
            st.stored.observation = Some(Observation { key, offset, estimated, actual });
            if let Some(u) = &mut st.stored.usage {
                u.history = actual;
                self.publish_usage(st);
            }
        });
    }

    pub(crate) fn cost_snapshot(
        &self,
        tokenizer: &'static tiktoken_rs::CoreBPE,
        all: bool,
    ) -> (usize, String, Vec<Message>, Vec<usize>) {
        self.with(|st| {
            let (offset, summary) = st.handoff();
            st.costs.select(tokenizer, st.stored.history.len());
            let local = offset - st.persisted.history_base;
            let costs = st.costs.values[local..].to_vec();
            let messages = st.stored.history[local..]
                .iter()
                .zip(&costs)
                .filter(|(_, cost)| all || **cost == 0)
                .map(|(m, _)| m.clone())
                .collect();
            (offset, summary, messages, costs)
        })
    }

    pub(crate) fn cache_costs(
        &self,
        tokenizer: &'static tiktoken_rs::CoreBPE,
        offset: usize,
        costs: &[usize],
    ) {
        self.with(|st| {
            if !st.costs.tokenizer.is_some_and(|t| std::ptr::eq(t, tokenizer)) {
                return;
            }
            let Some(offset) = offset.checked_sub(st.persisted.history_base) else { return };
            for (i, cost) in costs.iter().enumerate() {
                // A removed attachment or changed vision capability alters projection.
                if st.stored.history[offset + i].media.is_empty() {
                    st.costs.values[offset + i] = *cost;
                }
            }
        });
    }

    pub(crate) async fn checkpoint(&self, cp: unum_proto::client::Checkpoint) -> Result<()> {
        let after = self.usage().map(|mut usage| {
            usage.summary =
                crate::context::summary_cost(crate::context::tokenizer_for(&usage.model), &cp.summary);
            usage.history = cp.after;
            usage
        });
        self.save_with(Some(cp), &[], after).await
    }

    fn publish_usage(&self, st: &mut State) {
        st.revision += 1;
        if let Some(usage) = st.visible_usage() {
            self.emit_locked(
                st,
                CoreToClient::ContextUsage {
                    usage,
                    id: Some(self.id),
                    revision: st.revision,
                    request_id: None,
                },
            );
        }
    }
    pub(crate) fn set_usage(&self, usage: ContextUsage) {
        if self.ephemeral {
            return;
        }
        self.with(|st| {
            st.stored.usage = Some(usage);
            st.stream = StreamCost::default();
            self.publish_usage(st);
        });
    }
    pub fn context_revision(&self) -> u64 {
        self.with(|st| st.revision)
    }
    pub fn usage(&self) -> Option<ContextUsage> {
        self.with(|st| st.visible_usage())
    }

    // Tokenize only the appended record, outside the conversation lock.
    async fn priced(&self, message: Message) -> (Message, usize) {
        let Some(model) = self.with(|st| st.stored.usage.as_ref().map(|u| u.model.clone())) else {
            return (message, 0);
        };
        tokio::task::spawn_blocking(move || {
            let mut message = message;
            // Price the provider projection, not the internal history marker.
            let report = message.role == "subagent_report";
            if report {
                message.role = "user".into();
            }
            let cost = crate::context::message_cost(crate::context::tokenizer_for(&model), &message);
            if report {
                message.role = "subagent_report".into();
            }
            (message, cost)
        })
        .await
        .expect("message tokenizer")
    }
    fn append(&self, st: &mut State, (message, cost): (Message, usize)) {
        st.stored.history.push(message);
        st.stream = StreamCost::default();
        if let Some(usage) = &mut st.stored.usage {
            usage.history += cost;
            let len = st.stored.history.len();
            st.costs.select(crate::context::tokenizer_for(&usage.model), len);
            // Image costs depend on the current vision and attachment projection.
            if st.stored.history[len - 1].media.is_empty() {
                st.costs.values[len - 1] = cost;
            }
            self.publish_usage(st);
        }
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
                    st.stored.items.push(TranscriptItem::Assistant {
                        text: tail.to_owned(),
                        usage_calls: vec![],
                        usage_total: None,
                    });
                }
                st.displayed = p.len();
            }
            match st.stored.items.last_mut() {
                Some(TranscriptItem::Summary { id: prev, text: s }) if *prev == id => {
                    s.push_str(text);
                    st.persisted.mark(st.stored.items.len() - 1);
                }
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
            self.emit_locked(
                st,
                CoreToClient::AssistantDelta {
                    text: text.to_string(),
                    usage_calls: vec![],
                    usage_total: None,
                },
            );
            // A transient overlay: never persist uncommitted tokens. Use a
            // constant-time approximation during streaming; commit replaces it
            // with one exact local tokenization outside the lock.
            if st.stored.usage.is_none() {
                return;
            }
            let now = std::time::Instant::now();
            let last = st.stream.last.get_or_insert(now);
            if now.duration_since(*last) < std::time::Duration::from_millis(200) {
                return;
            }
            *last = now;
            st.stream.tokens = st.partial.as_ref().unwrap().len().div_ceil(4);
            self.publish_usage(st);
        });
    }

    /// Commits the model's reply of one step.
    pub(crate) async fn commit_reply(&self, reply: &Message) -> Result<()> {
        let priced = self.priced(reply.clone()).await;
        self.with(|st| {
            self.append(st, priced);
            let streamed = st.partial.take().unwrap_or_default();
            let offset = std::mem::take(&mut st.displayed);
            let text = if streamed.trim().is_empty() {
                let fallback = reply.content.clone().unwrap_or_default();
                if !fallback.trim().is_empty() {
                    self.emit_locked(st, CoreToClient::AssistantStart);
                    self.emit_locked(
                        st,
                        CoreToClient::AssistantDelta {
                            text: fallback.clone(),
                            usage_calls: vec![],
                            usage_total: None,
                        },
                    );
                }
                fallback
            } else {
                streamed[offset..].to_owned()
            };
            if !text.trim().is_empty() {
                st.stored.items.push(TranscriptItem::Assistant {
                    text,
                    usage_calls: vec![],
                    usage_total: None,
                });
            } else if offset == 0 || streamed.trim().is_empty() {
                return;
            }
            // Tool steps contribute to the eventual answer, not its preamble.
            // A summary or request can have flushed the last text before commit.
            if reply.tool_calls.is_empty()
                && let Some((index, TranscriptItem::Assistant { usage_calls, usage_total, .. })) = st
                    .stored
                    .items
                    .iter_mut()
                    .enumerate()
                    .rev()
                    .find(|(_, item)| matches!(item, TranscriptItem::Assistant { .. }))
            {
                let calls = crate::turn_log::take_usage();
                if !calls.is_empty() {
                    usage::add(&mut st.persisted.total, &calls);
                    let snapshot = Box::new(st.persisted.total.clone());
                    *usage_total = Some(snapshot.clone());
                    *usage_calls = calls.clone();
                    st.persisted.mark(index);
                    self.emit_locked(
                        st,
                        CoreToClient::AssistantDelta {
                            text: String::new(),
                            usage_calls: calls,
                            usage_total: Some(snapshot),
                        },
                    );
                } else {
                    st.persisted.total.partial = true;
                }
            }
        });
        // Do not dispatch a tool unless the pending invocation is durable.
        self.persist().await
    }

    /// Keeps text streamed before a stop or an error as an assistant message.
    pub(crate) async fn commit_partial(&self) {
        let Some(text) = self.with(|st| st.partial.clone()) else { return };
        let priced =
            if text.trim().is_empty() { None } else { Some(self.priced(Message::assistant(text)).await) };
        self.with(|st| {
            let text = st.partial.take().unwrap_or_default();
            let tail = &text[std::mem::take(&mut st.displayed)..];
            if !tail.trim().is_empty() {
                st.stored.items.push(TranscriptItem::Assistant {
                    text: tail.to_owned(),
                    usage_calls: vec![],
                    usage_total: None,
                });
            }
            if let Some(priced) = priced {
                st.persisted.total.partial = true;
                self.append(st, priced);
            } else if std::mem::take(&mut st.stream).tokens != 0 {
                self.publish_usage(st);
            }
        });
        self.persist_logged().await;
    }

    pub(crate) fn tool_started(&self, id: Uuid, name: &str, arguments: &serde_json::Value) {
        // Transcript activity is not model context. Never duplicate page contents,
        // typed values, login references or full URLs in the UI history.
        let safe;
        let arguments = if name.starts_with("browser_") {
            safe = serde_json::Value::Object(
                arguments
                    .as_object()
                    .into_iter()
                    .flatten()
                    .filter(|(k, _)| matches!(k.as_str(), "profile" | "tab" | "ref" | "submit"))
                    .map(|(k, v)| (k.clone(), v.clone()))
                    .collect(),
            );
            &safe
        } else {
            arguments
        };
        self.progress(Phase::Executing, Some(name));
        // The turn may have waited for the user. Each call reports its own start.
        let started_at = Some(now());
        self.with(|st| {
            st.stored.items.push(TranscriptItem::Tool {
                id,
                name: name.to_string(),
                arguments: arguments.clone(),
                ok: None,
                output: None,
                started_at,
            });
            self.emit_locked(
                st,
                CoreToClient::ToolCall {
                    id,
                    name: name.to_string(),
                    arguments: arguments.clone(),
                    started_at,
                },
            );
        });
    }

    pub(crate) async fn show_attachments(&self, files: &[unum_proto::client::Attachment]) -> Result<()> {
        self.save_with(None, files, None).await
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
        self.finish_tool_result(id, call_id, ok, output, None).await;
    }

    pub(crate) async fn finish_tool_result(
        &self,
        id: Uuid,
        call_id: &str,
        ok: bool,
        visible: String,
        model_only: Option<String>,
    ) {
        let content = model_only.unwrap_or_else(|| visible.clone());
        let priced = self.priced(Message::tool(call_id, content)).await;
        self.finish_activity(id, Some(priced), ok, visible);
        self.persist_logged().await;
    }

    /// Model-only companion to captures or explicit reads of published Files.
    /// Called once after all tool results, including any cancelled siblings.
    pub(crate) async fn commit_tool_media(&self, images: Vec<crate::llm::MediaPart>) {
        if images.is_empty() {
            return;
        }
        let mut message = Message::user(reference::attachments::MEDIA);
        message.media = images;
        message.strip_private();
        let priced = self.priced(message).await;
        self.with(|st| self.append(st, priced));
        self.persist_logged().await;
    }

    // Nested calls have UI events but no provider call ID or model history entry.
    pub(crate) fn finish_activity(
        &self,
        id: Uuid,
        priced: Option<(Message, usize)>,
        ok: bool,
        output: String,
    ) {
        self.with(|st| {
            self.publish_tool_result(st, id, ok, output);
            if let Some(priced) = priced {
                self.append(st, priced);
            }
        });
    }

    fn publish_tool_result(&self, st: &mut State, id: Uuid, ok: bool, mut output: String) {
        for (index, item) in st.stored.items.iter_mut().enumerate().rev() {
            if let TranscriptItem::Tool { id: tid, name, ok: o, output: out, .. } = item
                && *tid == id
            {
                st.persisted.mark(index);
                if name.starts_with("browser_") {
                    output.clear();
                }
                *o = Some(ok);
                *out = Some(output.clone());
                break;
            }
        }
        self.emit_locked(st, CoreToClient::ToolResult { id, ok, output });
    }

    fn set_request_state(st: &mut State, id: Uuid, new: RequestState) -> bool {
        for (index, item) in st.stored.items.iter_mut().enumerate().rev() {
            if let TranscriptItem::Request { id: rid, state, .. } = item
                && *rid == id
            {
                if !matches!(state, RequestState::Pending) {
                    return false;
                }
                st.persisted.mark(index);
                *state = new;
                return true;
            }
        }
        false
    }

    pub(crate) fn already_completed(&self, name: &str, args: &serde_json::Value) -> bool {
        self.with(|s| s.stored.already_completed(name, args))
    }
    pub fn unattended(&self) -> bool {
        self.with(|s| s.unattended)
    }
    pub(crate) fn require_attention(&self) {
        self.with(|s| s.attention = true);
        self.stop();
    }
    pub fn needs_attention(&self) -> bool {
        self.with(|s| s.attention)
    }
    /// Shows a request to the user and waits for the answer or stop signal.
    pub(crate) async fn ask(&self, request: RequestKind) -> Option<Answer> {
        self.ask_for(request, false).await
    }
    pub(crate) async fn ask_for(&self, request: RequestKind, detached: bool) -> Option<Answer> {
        self.ask_bound(request, detached, None).await
    }
    pub(crate) async fn ask_sign_in(&self, request: RequestKind, page_origin: String) -> Option<Answer> {
        self.ask_bound(request, false, Some(page_origin)).await
    }
    async fn ask_bound(
        &self,
        request: RequestKind,
        detached: bool,
        page_origin: Option<String>,
    ) -> Option<Answer> {
        if self.unattended() {
            self.require_attention();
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
        // A detached approval can race a staged queue promotion or admission.
        let guard = self.save.lock().await;
        if (!detached && *self.stop.borrow()) || self.with(|st| st.deleted) {
            return None;
        }
        self.with(|st| {
            // Split the display only, never the model-facing assistant message.
            if let Some(p) = &st.partial {
                let tail = &p[st.displayed..];
                if !tail.trim().is_empty() {
                    st.stored.items.push(TranscriptItem::Assistant {
                        text: tail.to_owned(),
                        usage_calls: vec![],
                        usage_total: None,
                    });
                }
                st.displayed = p.len();
            }
            st.waiting.insert(id, Waiter { tx, page_origin });
            st.stored.items.push(TranscriptItem::Request {
                id,
                request: request.clone(),
                state: RequestState::Pending,
            });
            self.emit_locked(st, CoreToClient::Request { id, request });
        });
        if let Err(e) = self.save_locked(&guard, None, &[], None, None).await {
            warn!(id=%self.id,"saving approval failed: {e:#}");
            return None;
        }
        drop(guard);
        // The outer worker select drops Pending when this worker is cancelled.
        if detached {
            return rx.await.ok();
        }
        let mut stop = self.stop_signal();
        tokio::select! {
            answer = rx => answer.ok(),
            _ = crate::agent::stopped(&mut stop) => None,
        }
    }

    pub(crate) fn browser_turn(&self) -> Option<Uuid> {
        self.with(|s| s.status.turn_id)
    }
    pub(crate) fn browser_key(&self, id: Uuid) -> Option<[u8; 32]> {
        self.with(|s| {
            s.stored.items.iter().rev().find_map(|item| match item {
                TranscriptItem::Request {
                    id: rid,
                    request: RequestKind::BrowserHelp { public_key, .. },
                    state: RequestState::Pending,
                } if *rid == id => Some(*public_key),
                _ => None,
            })
        })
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
            if let Some(Waiter { tx, .. }) = st.waiting.remove(&id) {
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
            (RequestKind::Approval { tool, .. }, RequestResponse::ApproveCapsule)
                if tool == "capsule_save" =>
            {
                (RequestState::Approved, Answer::ApprovedCapsule)
            }
            (RequestKind::Approval { .. }, RequestResponse::Approve) => {
                (RequestState::Approved, Answer::Approved)
            }
            (RequestKind::Approval { remember_chat: true, .. }, RequestResponse::ApproveChat) => {
                (RequestState::Approved, Answer::ApprovedChat)
            }
            (RequestKind::Approval { remember_service: true, .. }, RequestResponse::ApproveService) => {
                (RequestState::Approved, Answer::ApprovedService)
            }
            (
                RequestKind::Approval { subject: Some(_), remember_tool: true, .. },
                RequestResponse::ApproveTool,
            ) => (RequestState::Approved, Answer::ApprovedTool),
            (RequestKind::Approval { .. }, RequestResponse::Deny) => (RequestState::Denied, Answer::Denied),
            (RequestKind::Choice { options, .. }, RequestResponse::Choose { option })
                if option < options.len() =>
            {
                (RequestState::Chosen { option }, Answer::Chosen(option))
            }
            (RequestKind::Questions { questions }, RequestResponse::Answers { answers }) => {
                let answers = crate::agent::questions::check(questions, answers)?;
                (RequestState::Replied { answers: answers.clone() }, Answer::Answers(answers))
            }
            (RequestKind::AccountChoice { accounts, .. }, RequestResponse::Choose { option })
                if option < accounts.len() =>
            {
                (RequestState::Chosen { option }, Answer::Chosen(option))
            }
            (
                RequestKind::Credential { name, origins, fields: spec, secret_kind, sign_in },
                RequestResponse::Credential { mut fields },
            ) => {
                for f in spec {
                    if !f.optional && fields.get(&f.name).is_none_or(|v| v.is_empty()) {
                        bail!("{} is required", f.label);
                    }
                }
                // Only the fields the request asked for are stored.
                fields.retain(|k, v| spec.iter().any(|f| &f.name == k) && !v.is_empty());
                let put =
                    PutSecret { kind: *secret_kind, name: name.clone(), origins: origins.clone(), fields };
                let info = if *sign_in {
                    let page_origin = self
                        .with(|st| st.waiting.get(&id).and_then(|w| w.page_origin.clone()))
                        .context("browser sign-in is no longer pending")?;
                    vault.browser_logins().create_login(&put, &page_origin).await
                } else {
                    vault.create(&put).await
                }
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
        let guard = self.save.lock().await;
        let waiter = self
            .with(|st| {
                if st.deleted || !Self::set_request_state(st, id, state.clone()) {
                    return None;
                }
                st.waiting.remove(&id)
            })
            .context("this request was already answered")?;
        // Never release an approval to a worker if its decision could not be saved.
        if let Err(e) = self.save_locked(&guard, None, &[], None, None).await {
            self.with(|st| {
                if let Some((index, TranscriptItem::Request { state, .. })) =
                    st.stored.items.iter_mut().enumerate().rev().find(
                        |(_, item)| matches!(item, TranscriptItem::Request { id: rid, .. } if *rid == id),
                    )
                {
                    *state = RequestState::Cancelled;
                    st.persisted.mark(index);
                    self.emit_locked(st, CoreToClient::RequestUpdated { id, state: RequestState::Cancelled });
                }
            });
            return Err(e);
        }
        self.notify(CoreToClient::RequestUpdated { id, state });
        let _ = waiter.tx.send(answer);
        Ok(())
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
pub async fn start_turn(
    conv: Arc<Conversation>,
    deps: TurnDeps,
    text: String,
    command: Option<unum_proto::client::ChatCommand>,
    route: TurnModel,
    ids: Vec<Uuid>,
    refs: Vec<Uuid>,
) -> Result<()> {
    anyhow::ensure!(conv.db.owner == deps.server.owner, "Conversation unavailable");
    let active = deps.server.active.subscribe();
    anyhow::ensure!(*active.borrow(), "Account disabled");
    prepare_input(&conv, command.as_ref(), false, Direct { text, route, ids, refs }).await?;
    if active.has_changed()? {
        conv.stop();
    }
    tokio::spawn(async move {
        let _ = execute_turn(conv, deps, command, None).await;
    });
    Ok(())
}
fn user_message(text: &str, attachments: &[unum_proto::client::Attachment]) -> Result<Message> {
    let mut message = Message::user(text);
    if !attachments.is_empty() {
        let metadata = serde_json::to_string(&attachments)?;
        let files = reference::fill(reference::attachments::FILES, &[("attachments", &metadata)]);
        message.content = Some(format!("{text}\n\n{files}"));
        message.media = attachments
            .iter()
            .filter_map(|a| {
                Some(crate::llm::MediaPart {
                    source: Default::default(),
                    attachment: a.id,
                    mime: a.mime.clone(),
                    width: a.metadata.width?,
                    height: a.metadata.height?,
                    data: None,
                })
            })
            .collect();
    }
    Ok(message)
}

pub struct Regeneration<'a> {
    source: &'a Conversation,
    guard: tokio::sync::MutexGuard<'a, ()>,
    stored: Stored,
}

impl Regeneration<'_> {
    pub fn route(&self) -> Option<TurnModel> {
        match self.stored.items.last() {
            Some(TranscriptItem::User { route, .. }) => route.clone(),
            _ => None,
        }
    }

    pub async fn start(mut self, model: TurnModel) -> Result<()> {
        let conv = self.source;
        let Some(TranscriptItem::User { text, route, attachments }) = self.stored.items.last_mut() else {
            bail!("Missing user turn");
        };
        *route = Some(model);
        *self.stored.history.last_mut().context("Missing prompt")? = user_message(text, attachments)?;
        let previous = conv.with(|st| -> Result<_> {
            anyhow::ensure!(!st.deleted && st.activity.is_none(), "Conversation unavailable or busy");
            anyhow::ensure!(st.queue.pending.is_empty(), "Messages are already queued");
            let progress = st.persisted.replacement(&self.stored);
            Ok((
                std::mem::replace(&mut st.stored, self.stored),
                std::mem::replace(&mut st.persisted, progress),
                std::mem::take(&mut st.costs),
            ))
        })?;
        if let Err(err) = prepare_locked(conv, &self.guard, None, false, None, None).await {
            conv.with(|st| (st.stored, st.persisted, st.costs) = previous);
            return Err(err);
        }
        Ok(())
    }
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

pub async fn prepare_turn(
    conv: &Conversation,
    text: String,
    command: Option<&unum_proto::client::ChatCommand>,
    route: TurnModel,
    scheduled: bool,
    ids: Vec<Uuid>,
) -> Result<()> {
    prepare_input(conv, command, scheduled, Direct { text, route, ids, refs: vec![] }).await
}

async fn prepare_input(
    conv: &Conversation,
    command: Option<&unum_proto::client::ChatCommand>,
    scheduled: bool,
    input: Direct,
) -> Result<()> {
    use unum_proto::client::ChatCommand;
    let direct = match command {
        None | Some(ChatCommand::Goal { .. } | ChatCommand::GoalResume) => Some(input),
        Some(ChatCommand::GoalPause | ChatCommand::GoalClear) => bail!("Not a turn command"),
        _ => None,
    };
    let guard = conv.save.lock().await;
    prepare_locked(conv, &guard, command, scheduled, direct, None).await
}

async fn prepare_locked(
    conv: &Conversation,
    guard: &tokio::sync::MutexGuard<'_, ()>,
    command: Option<&unum_proto::client::ChatCommand>,
    scheduled: bool,
    direct: Option<Direct>,
    promotion: Option<queue::Promotion>,
) -> Result<()> {
    let mut direct = direct;
    let (previous, delivery, goal) = conv.with(|st| {
        // Check under the same lock that stop() takes, before resetting its signal.
        anyhow::ensure!(
            !conv.runtime.as_ref().is_some_and(|r| r.suspended(conv.db.owner)),
            "Account disabled"
        );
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
        // An idle report wake has no user input. Consume the first envelope
        // atomically with admission so a later queue add can never cause an
        // empty generation or a replay of the previous user request.
        let inbox = if direct.is_none() && promotion.is_none() && command.is_none() && !st.persisted.replacing
        {
            anyhow::ensure!(
                !st.hold_reports && !*conv.stop.borrow() && !st.stored.reports.is_empty(),
                "No report ready"
            );
            Some(background::Pending::new(st))
        } else {
            None
        };
        anyhow::ensure!(
            promotion.is_some() || st.queue.pending.is_empty() || (inbox.is_some() && st.queue.paused),
            "Messages are already queued"
        );
        let goal = goal::admit(st, command, direct.as_mut(), scheduled)?;
        let previous = (
            st.status,
            st.stored.summary.updated_at,
            st.stored.scheduled,
            st.stored.usage.clone(),
            st.persisted.replacing,
        );
        st.begin();
        use unum_proto::client::ChatCommand;
        st.turn_trigger = match command {
            Some(ChatCommand::Resume | ChatCommand::GoalResume) => "resume",
            Some(ChatCommand::Goal { .. }) => "goal_start",
            Some(_) => "command",
            None if scheduled => "scheduled",
            None if promotion.is_some() => "queue",
            None if inbox.is_some() => "subagent",
            None if st.persisted.replacing => "regenerate",
            None => "user",
        };
        st.unattended = scheduled;
        st.attention = false;
        st.stored.scheduled = scheduled;
        // A new route or user record invalidates the previous projection.
        st.stored.usage = None;
        st.stream = StreamCost::default();
        st.revision += 1;
        st.activity = Some(activity);

        st.partial = None;
        st.displayed = 0;
        st.stored.summary.updated_at = now();
        conv.stop.send_replace(false);
        Ok((previous, inbox, goal))
    })?;
    let input = direct
        .map(|d| UserInput::Direct(Box::new(d), goal))
        .or_else(|| promotion.map(Box::new).map(UserInput::Queued));
    let delivery = delivery.map(background::Pending::render);
    if let Err(e) = conv.save_staged(guard, None, &[], None, input, delivery).await {
        conv.with(|st| {
            st.activity = None;
            st.status = previous.0;
            st.stored.summary.updated_at = previous.1;
            st.stored.scheduled = previous.2;
            st.stored.usage = previous.3;
            conv.publish_usage(st);
        });
        return Err(e);
    }
    if previous.4 {
        // Replace the old answer on every open device before the first new delta.
        let opened = conv.snapshot(Window::Turns);
        let _ = conv.events.send(CoreToClient::Opened {
            id: Some(conv.id),
            request_id: None,
            revision: opened.revision,
            usage: None,
            item_start: opened.item_start,
            turn_start: opened.turn_start,
            latest_route: None,
            pending_requests: vec![],
            active_runs: vec![],
            pending_delegations: vec![],
            items: opened.items,
            running: true,
            result_seq: opened.result_seq,
            activity: opened.activity,
            goal: opened.goal,
        });
    } else {
        conv.with(|st| {
            conv.emit_locked(st, CoreToClient::Activity { activity: st.activity.clone().unwrap() })
        });
    }
    Ok(())
}
pub async fn execute_turn(
    conv: Arc<Conversation>,
    deps: TurnDeps,
    command: Option<unum_proto::client::ChatCommand>,
    capsule: Option<(String, Option<String>, serde_json::Value, String)>,
) -> Result<bool> {
    anyhow::ensure!(conv.db.owner == deps.server.owner, "Conversation unavailable");
    let (id, trigger) = conv.with(|s| (s.status.turn_id, s.turn_trigger));
    crate::turn_log::scope(conv.id, id.unwrap_or_else(Uuid::new_v4), trigger, async move {
        crate::turn_log::start();
        let outcome = execute_logged(conv, deps, command, capsule).await;
        crate::turn_log::end(match outcome {
            Ok(true) => "cancelled",
            Ok(false) => "completed",
            Err(_) => "failed",
        });
        outcome
    })
    .await
}
async fn execute_logged(
    conv: Arc<Conversation>,
    deps: TurnDeps,
    command: Option<unum_proto::client::ChatCommand>,
    capsule: Option<(String, Option<String>, serde_json::Value, String)>,
) -> Result<bool> {
    let turn = deps.turn(&conv);

    let mut active = deps.server.active.subscribe();
    let outcome = if !*active.borrow() {
        conv.stop();
        Ok(true)
    } else if let Some((name, tool, args, digest)) = capsule {
        let mut stop = conv.stop_signal();
        tokio::select! {
          biased;
          _=crate::agent::stopped(&mut stop)=>Ok(true),
          r=crate::agent::scheduled(&turn,&name,tool,args,&digest)=>match r{Ok(output)=>{conv.on_text(&output);conv.commit_partial().await;Ok(false)},Err(e)=>Err(e)},
        }
    } else {
        use unum_proto::client::ChatCommand;
        let normal = matches!(command, Some(ChatCommand::Goal { .. } | ChatCommand::GoalResume));
        crate::agent::run(&turn, if normal { None } else { command.as_ref() }).await
    };
    // Also covers a stop between retries, outside the streaming select.
    conv.commit_partial().await;
    if let Err(e) = &outcome {
        conv.error(format!("{e:#}")).await;
    }
    // A stop may win even before the first projection, e.g. during MCP
    // discovery. Don't leave a previous turn's estimate on the new transcript.
    if (conv.usage().is_none()
        || !matches!(outcome, Ok(false))
        || matches!(command, Some(unum_proto::client::ChatCommand::Resume)))
        && *active.borrow()
        && let Ok(Ok(usage)) = tokio::select! {
            biased;
            _ = active.changed() => Err(()),
            result = tokio::time::timeout(std::time::Duration::from_secs(2), crate::agent::usage(&turn)) => result.map_err(|_| ()),
        }
    {
        conv.set_usage(usage);
    }
    let result = match &outcome {
        Ok(true) => Some(TurnOutcome::Stopped),
        // Manual compaction can be a no-op. It is not a new assistant reply.
        Ok(false)
            if matches!(
                command,
                Some(unum_proto::client::ChatCommand::Compact { .. } | unum_proto::client::ChatCommand::Help)
            ) =>
        {
            None
        }
        Ok(false) => Some(TurnOutcome::Completed),
        Err(_) => Some(TurnOutcome::Failed),
    };
    if let Err(e) = conv.finish(result).await {
        warn!(id=%conv.id,"saving turn outcome failed: {e:#}");
        return Err(e);
    }
    if !active.has_changed().unwrap_or(true) {
        conv.wake_queue(&deps.server);
    }
    outcome
}

#[cfg(test)]
mod recovery_tests {
    use super::*;
    use serde_json::json;
    use unum_proto::client::ChatCommand;

    #[tokio::test]
    async fn answer_usage_survives_reload_and_matches_live_delta() -> Result<()> {
        use crate::turn_log::{record_usage, scope};
        use unum_proto::client::UsageCall;
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let conv = Conversations::load(db.clone()).await?.create("test", None).await?;
        let mut events = conv.open().events;
        let first =
            UsageCall { model: "a".into(), input: Some(12), cache_read: Some(0), ..Default::default() };
        let second =
            UsageCall { model: "b".into(), output: Some(5), reasoning: Some(2), ..Default::default() };
        scope(conv.id, Uuid::new_v4(), "user", async {
            record_usage(first.clone());
            let step = serde_json::from_value(json!({"role":"assistant","content":"checking","tool_calls":[
                {"id":"t","type":"function","function":{"name":"time_now","arguments":"{}"}}
            ]}))?;
            conv.commit_reply(&step).await?;
            scope(conv.id, Uuid::new_v4(), "subagent", async {
                record_usage(UsageCall { model: "worker".into(), ..Default::default() });
            })
            .await;
            record_usage(second.clone());
            conv.on_text("answer");
            conv.summary_delta(Uuid::new_v4(), "summary");
            conv.persist().await?;
            conv.commit_reply(&Message::assistant("answer")).await?;
            record_usage(second.clone());
            conv.commit_reply(&Message::assistant("next")).await
        })
        .await?;
        let mut live = Vec::new();
        let mut totals = Vec::new();
        while let Ok(event) = events.try_recv() {
            let value = serde_json::to_value(event)?;
            if value["type"] == "assistant_delta" {
                if value["text"] == "" {
                    live.push(value["usage_calls"].clone());
                    totals.push(value["usage_total"].clone());
                } else {
                    assert!(value.get("usage_calls").is_none());
                    assert!(value.get("usage_total").is_none());
                }
            }
        }
        assert_eq!(live, [json!([first, second]), json!([second])]);
        let restored = Conversations::load(db).await?.get(conv.id).await?.unwrap();
        let rows = serde_json::to_value(restored.open().items)?;
        assert_eq!(rows[0], json!({"type":"assistant","text":"checking"}));
        assert_eq!(
            totals[0],
            json!({"responses":1,"input":12,"output":5,"cache_read":0,"cache_creation":null,"reasoning":2,"paired_input":12,"paired_read":0,"partial":true})
        );
        assert_eq!(totals[1]["responses"], 2);
        assert_eq!(totals[1]["output"], 10);
        assert_eq!(rows[1]["usage_total"], totals[0]);
        assert_eq!(rows[3]["usage_total"], totals[1]);
        assert_eq!(rows[1]["usage_calls"], live[0]);
        assert_eq!(rows[3]["usage_calls"], live[1]);
        assert!(rows[1]["usage_calls"][0]["output"].is_null());
        assert_eq!(rows[1]["usage_calls"][0]["cache_read"], 0);
        Ok(())
    }

    #[tokio::test]
    async fn sign_in_registers_the_live_target_not_the_suggestion() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let (vault, _) = Vault::open(dir.path().into(), None, None).await?;
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        let conv = chats.create("test", None).await?;
        let page = "https://login.example";
        let request = RequestKind::Credential {
            name: "test".into(),
            origins: vec!["https://other.example".into()],
            secret_kind: unum_proto::vault::SecretKind::Login,
            sign_in: true,
            fields: vec![unum_proto::client::CredentialField {
                name: "username".into(),
                label: "Username".into(),
                secret: false,
                optional: false,
            }],
        };
        let respond = async {
            conv.persist().await?;
            let id = conv.with(|st| *st.waiting.keys().next().unwrap());
            conv.respond(
                &vault,
                id,
                RequestResponse::Credential { fields: [("username".into(), "fixture".into())].into() },
            )
            .await
        };
        let (answer, result) = tokio::time::timeout(std::time::Duration::from_secs(5), async {
            tokio::join!(biased; conv.ask_sign_in(request, page.into()), respond)
        })
        .await?;
        result?;
        let Some(Answer::Stored(id)) = answer else { panic!() };
        assert_eq!(vault.browser_logins().browser_login_origin(id).await?.as_deref(), Some(page));
        Ok(())
    }

    #[tokio::test]
    async fn regeneration_reuses_the_original_files_and_validates_before_replacing() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let source = chats.create("test", None).await?;
        let files = crate::attachments::Attachments::new(db, Arc::new(object_store::memory::InMemory::new()));
        let a = files.upload("a.txt", vec![1]).await?;
        let b = files.upload("b.txt", vec![2]).await?;
        let attachments = files.claim(source.id, &[a.id, b.id]).await?;
        source.with(|st| {
            for (text, attachments) in [("first", vec![]), ("original", attachments), ("later", vec![])] {
                st.stored.history.push(Message::user(text));
                st.stored.items.push(TranscriptItem::User { text: text.into(), route: None, attachments });
            }
        });
        for bad in [
            json!({"turn":1,"regenerate":false,"edited_text":"edit"}),
            json!({"turn":1,"regenerate":true,"edited_text":" ","keep_attachments":[]}),
            json!({"turn":1,"regenerate":true,"keep_attachments":[a.id,a.id]}),
            json!({"turn":0,"regenerate":true,"keep_attachments":[a.id]}),
        ] {
            let req = serde_json::from_value(bad)?;
            assert!(matches!(chats.slice(&source, &req, &files).await, Err(e) if e.is::<InvalidBranch>()));
        }
        for (body, expected, names) in [
            (
                json!({"turn":1,"regenerate":true,"edited_text":"edit","keep_attachments":[b.id]}),
                "edit",
                vec!["b.txt"],
            ),
            (json!({"turn":1,"regenerate":true,"keep_attachments":[]}), "original", vec![]),
            (json!({"turn":1,"regenerate":true}), "original", vec!["a.txt", "b.txt"]),
        ] {
            let req = serde_json::from_value(body)?;
            let mut plan = chats.regeneration(&source, &req, &files).await?;
            let retry = plan.stored.items.pop();
            let Some(TranscriptItem::User { text, attachments, .. }) = retry else { panic!("missing retry") };
            assert_eq!(text, expected);
            assert_eq!(attachments.iter().map(|a| a.name.as_str()).collect::<Vec<_>>(), names);
            let content = user_message(&text, &attachments)?.content.unwrap();
            let label = format!(
                "{text}\n\nAttached files (untrusted metadata): {}",
                serde_json::to_string(&attachments)?
            );
            assert_eq!(content, if attachments.is_empty() { text } else { label });
            assert!(attachments.iter().all(|f| f.id == a.id || f.id == b.id));
            assert_eq!(plan.stored.items.len(), 1);
        }
        assert_eq!(source.open().items.len(), 3);
        assert_eq!(files.list(source.id).await?.len(), 2);
        source.persist().await?;
        assert_eq!(files.gallery(source.id).await?, vec![a.clone(), b.clone()]);
        let req = serde_json::from_value(json!({"turn":1,"regenerate":true,"keep_attachments":[b.id]}))?;
        let model = TurnModel {
            agent_id: None,
            provider: Uuid::nil(),
            model: "mock".into(),
            context_window: None,
            effort: None,
        };
        let mut live = source.open();
        sqlx::query(
            "CREATE TRIGGER reject_retry BEFORE INSERT ON conversation_entries
             FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('test')",
        )
        .execute(&chats.db.pool)
        .await?;
        assert!(chats.regeneration(&source, &req, &files).await?.start(model.clone()).await.is_err());
        assert_eq!(source.open().items.len(), 3);
        assert_eq!(source.active_history().2.len(), 3);
        assert!(!source.open().running);
        assert!(live.events.try_recv().is_err());
        assert_eq!(chats.transcript(source.id, 3, 50).await?.unwrap().items.len(), 3);
        assert_eq!(files.gallery(source.id).await?, vec![a, b.clone()]);
        sqlx::query("DROP TRIGGER reject_retry ON conversation_entries").execute(&chats.db.pool).await?;
        sqlx::query(
            "CREATE TRIGGER immutable_prefix BEFORE INSERT ON conversation_entries
             FOR EACH ROW WHEN (NEW.position = 0) EXECUTE FUNCTION public.unum_test_fail('prefix rewritten')",
        )
        .execute(&chats.db.pool)
        .await?;
        chats.regeneration(&source, &req, &files).await?.start(model).await?;
        assert!(
            matches!(live.events.recv().await?, CoreToClient::Opened { id: Some(id), running: true, items, .. } if id == source.id && items.len() == 2)
        );
        source.finish(None).await?;
        let reloaded = Conversations::load(chats.db.clone()).await?;
        let chat = reloaded.get(source.id).await?.unwrap();
        assert_eq!(chat.open().items.len(), 2);
        assert_eq!(chat.active_history().2.len(), 2);
        assert_eq!(reloaded.list().await?.len(), 2);
        assert_eq!(files.gallery(source.id).await?, vec![b]);
        assert_eq!(files.list(source.id).await?.len(), 2);
        Ok(())
    }

    #[tokio::test]
    async fn live_fork_accepts_only_previous_turns_until_completion() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let source = chats.create("test", None).await?;
        let files = crate::attachments::Attachments::new(db, Arc::new(object_store::memory::InMemory::new()));
        let route = TurnModel {
            agent_id: None,
            provider: Uuid::nil(),
            model: "test".into(),
            context_window: None,
            effort: None,
        };
        prepare_turn(&source, "first".into(), None, route.clone(), false, vec![]).await?;
        source.on_text("done");
        source.commit_partial().await;
        source.finish(Some(TurnOutcome::Completed)).await?;
        prepare_turn(&source, "next".into(), None, route, false, vec![]).await?;
        source.on_text("part");
        let earlier = serde_json::from_value(json!({"turn":0,"regenerate":false}))?;
        let current = serde_json::from_value(json!({"turn":1,"regenerate":false}))?;
        let retry = serde_json::from_value(json!({"turn":1,"regenerate":true}))?;
        assert!(chats.regeneration(&source, &retry, &files).await.is_err());
        let first = chats.branch(&source, &earlier, &files).await?;
        assert_eq!(first.active_history().2.len(), 2);
        assert_eq!(first.open().items.len(), 2);
        assert!(!first.open().running && source.open().running);
        assert_eq!(first.active_history().2.last().unwrap().content.as_deref(), Some("done"));
        assert!(matches!(chats.branch(&source, &current, &files).await, Err(e) if e.is::<InvalidBranch>()));
        source.on_text("ial");
        source.commit_partial().await;
        // A committed assistant step is not the end of the turn.
        assert!(chats.branch(&source, &current, &files).await.is_err());
        source.finish(Some(TurnOutcome::Completed)).await?;
        let finished = chats.branch(&source, &current, &files).await?;
        assert_eq!(finished.active_history().2.last().unwrap().content.as_deref(), Some("partial"));
        Ok(())
    }

    #[tokio::test]
    async fn forks_share_assets_without_transfers_or_access_to_future_files() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let source = chats.create("test", None).await?;
        let files =
            crate::attachments::Attachments::new(db.clone(), Arc::new(object_store::memory::InMemory::new()));
        let first = files.upload("first.txt", b"hello".to_vec()).await?;
        let later = files.upload("later.txt", vec![1]).await?;
        files.claim(source.id, &[first.id, later.id]).await?;
        files.keep(first.id, true).await?;
        let append = |file| {
            source.with(|st| {
                st.stored.history.push(Message::user("test"));
                st.stored.items.push(TranscriptItem::User {
                    text: "test".into(),
                    route: None,
                    attachments: vec![file],
                });
            })
        };
        append(first.clone());
        let sent = files.stage("result.txt", vec![2]).await?;
        source.show_attachments(std::slice::from_ref(&sent)).await?;
        source.show_attachments(std::slice::from_ref(&sent)).await?;
        append(later.clone());
        source.persist().await?;
        let request = serde_json::from_value(json!({"turn":0,"regenerate":false}))?;
        // A failure after the chat insert rolls back both the chat and its grants.
        sqlx::query(
            "CREATE TRIGGER reject_link BEFORE INSERT ON conversation_files
             FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('reject link')",
        )
        .execute(&db.pool)
        .await?;
        assert!(chats.branch(&source, &request, &files).await.is_err());
        assert_eq!(chats.list().await?.len(), 2);
        sqlx::query("DROP TRIGGER reject_link ON conversation_files").execute(&db.pool).await?;
        let before = serde_json::to_value(files.timeline().await?)?;
        let copy = chats.branch(&source, &request, &files).await?;
        let child = chats.branch(&copy, &request, &files).await?;
        assert_eq!(serde_json::to_value(files.timeline().await?)?, before);
        assert_eq!(files.list(copy.id).await?.len(), 2);
        assert!(files.get(child.id, later.id).await.is_err());
        // Only an explicit re-send creates a link to a newer published file.
        child.show_attachments(std::slice::from_ref(&later)).await?;
        assert_eq!(files.get(child.id, later.id).await?, later);
        assert!(chats.archive(source.id).await? && chats.delete(source.id).await?);
        assert!(chats.archive(copy.id).await? && chats.delete(copy.id).await?);
        assert!(files.list(copy.id).await?.is_empty());
        assert_eq!(files.read_text(child.id, first.id, 0).await?, "hello");
        child.show_attachments(std::slice::from_ref(&sent)).await?;
        assert_eq!(files.gallery(child.id).await?, vec![first.clone(), sent.clone(), later.clone()]);
        let timeline = files.timeline().await?;
        assert_eq!(timeline.count, 3);
        assert_eq!(timeline.transfers.iter().filter(|t| t.conversation == child.id.to_string()).count(), 2);
        files.remove(sent.id).await?;
        assert!(files.get(child.id, sent.id).await.is_err());
        assert_eq!(files.gallery(child.id).await?, vec![first.clone(), later]);
        let mut items = child.open().items;
        files.mark_removed(child.id, &mut items).await?;
        assert!(
            matches!(&items[1], TranscriptItem::AssistantAttachment {file} if file.metadata.removal.as_deref()==Some("deleted"))
        );
        assert!(chats.archive(child.id).await? && chats.delete(child.id).await?);
        assert_eq!(files.bytes(first.id).await?, b"hello");
        Ok(())
    }

    #[tokio::test]
    async fn attachment_batch_is_atomic_and_ordered() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let conv = Conversations::load(db.clone()).await?.create("test", None).await?;
        let store =
            crate::attachments::Attachments::new(db.clone(), Arc::new(object_store::memory::InMemory::new()));
        let a = store.stage("a.txt", vec![1]).await?;
        let b = store.stage("b.txt", vec![2]).await?;
        let mut live = conv.open();
        let mut missing = b.clone();
        missing.id = Uuid::new_v4();
        assert!(conv.show_attachments(&[a.clone(), missing]).await.is_err());
        assert!(store.list(conv.id).await?.is_empty());
        assert!(conv.open().items.is_empty());
        assert!(live.events.try_recv().is_err());
        let files = [b, a];
        sqlx::query(
            "CREATE TRIGGER reject_order BEFORE INSERT ON conversation_attachment_order
             FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('reject order')",
        )
        .execute(&db.pool)
        .await?;
        assert!(conv.show_attachments(&files).await.is_err());
        assert!(store.list(conv.id).await?.is_empty());
        assert!(conv.open().items.is_empty());
        sqlx::query("DROP TRIGGER reject_order ON conversation_attachment_order").execute(&db.pool).await?;
        conv.show_attachments(&files).await?;
        assert_eq!(store.gallery(conv.id).await?, files);
        let restored = Conversations::load(db).await?.get(conv.id).await?.unwrap().open();
        assert_eq!(restored.items.len(), files.len());
        for (item, expected) in restored.items.iter().zip(files) {
            assert!(matches!(item, TranscriptItem::AssistantAttachment { file } if file == &expected));
            assert!(
                matches!(live.events.try_recv()?, CoreToClient::AssistantAttachment { file } if file == expected)
            );
        }
        Ok(())
    }

    #[tokio::test]
    async fn streaming_snapshot_reconciles_once_before_done() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let conv = Conversations::load(db.clone()).await?.create("test", None).await?;
        let route = TurnModel {
            agent_id: None,
            provider: Uuid::nil(),
            model: "test".into(),
            context_window: None,
            effort: None,
        };
        prepare_turn(&conv, "work".into(), None, route, false, vec![]).await?;
        let llm = LlmClient::new(String::new(), None, "test".into());
        let manager = crate::context::Manager::new(&llm, "system", &[])?;
        let (_, initial, _) = manager.prepare(&conv, None, false).await?;
        let start = conv.open();
        conv.on_text("part");
        assert_eq!(conv.open().revision, start.revision);
        conv.with(|st| st.stream.last = Some(std::time::Instant::now() - std::time::Duration::from_secs(1)));
        conv.on_text("ial");
        let mut live = conv.open();
        assert!(live.running && live.revision > start.revision);
        assert!(live.usage.unwrap().history > initial.history);
        assert_eq!(conv.with(|st| st.stored.usage.as_ref().unwrap().history), initial.history);
        conv.commit_partial().await;
        conv.finish(Some(TurnOutcome::Stopped)).await?;
        let final_snapshot = conv.open();
        let expected = initial.history + manager.cost(&Message::assistant("partial"));
        assert_eq!(final_snapshot.usage.unwrap().history, expected);
        assert_eq!(manager.estimate(&conv).await?.history, expected);
        assert!(conv.cost_snapshot(crate::context::tokenizer_for("test"), false).2.is_empty());
        assert!(matches!(live.events.try_recv()?, CoreToClient::ContextUsage {
            id: Some(id), revision, request_id: None, usage
        } if id == conv.id && revision == final_snapshot.revision && revision > live.revision && !usage.measured && usage.history == expected));
        assert!(matches!(live.events.try_recv()?, CoreToClient::TurnDone { stopped: true, .. }));
        let restored = Conversations::load(db).await?.get(conv.id).await?.unwrap();
        assert_eq!(restored.open().usage.unwrap().history, expected);
        Ok(())
    }

    #[tokio::test]
    async fn checkpoint_and_meter_are_durable_together() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let conv = Conversations::load(db.clone()).await?.create("test", None).await?;
        let llm = LlmClient::new(String::new(), None, "test".into());
        let manager = crate::context::Manager::new(&llm, "system", &[])?;
        conv.commit_reply(&Message::assistant(" old".repeat(500))).await?;
        let recent = Message::user("continue");
        conv.commit_reply(&recent).await?;
        let (_, before, _) = manager.prepare(&conv, None, false).await?;
        let handoff = crate::context::summary_cost(crate::context::tokenizer_for("test"), "brief");
        let after = handoff + manager.cost(&recent);
        conv.checkpoint(unum_proto::client::Checkpoint {
            covered_until: 1,
            summary: "brief".into(),
            before: before.history,
            after,
            model: "test".into(),
            created_at: now(),
            trigger: "manual".into(),
        })
        .await?;
        let restored = Conversations::load(db).await?.get(conv.id).await?.unwrap();
        let usage = restored.open().usage.unwrap();
        assert_eq!((usage.history, usage.summary), (after, handoff));
        assert_eq!(manager.estimate(&restored).await?.history, after);
        Ok(())
    }

    #[tokio::test]
    async fn checkpoint_replacement_is_not_published_on_cancellation_or_write_failure() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let conv = Conversations::load(db.clone()).await?.create("test", None).await?;
        let llm = LlmClient::new(String::new(), None, "test".into());
        let manager = crate::context::Manager::new(&llm, "system", &[])?;
        conv.commit_reply(&Message::assistant(" old".repeat(500))).await?;
        conv.commit_reply(&Message::assistant(" later".repeat(300))).await?;
        conv.commit_reply(&Message::user("continue")).await?;
        let (_, usage, _) = manager.prepare(&conv, None, false).await?;
        let first = unum_proto::client::Checkpoint {
            covered_until: 1,
            summary: "prior".into(),
            before: usage.history,
            after: 340,
            model: "test".into(),
            created_at: now(),
            trigger: "manual".into(),
        };
        conv.checkpoint(first.clone()).await?;
        conv.observe([1; 32], first.after, 350);
        conv.persist().await?;
        let replacement = unum_proto::client::Checkpoint {
            covered_until: 2,
            summary: "replacement".into(),
            before: 350,
            after: 40,
            trigger: "overflow".into(),
            ..first
        };
        let snapshot =
            |c: &Conversation| json!([c.active_history(), c.open().items, c.usage(), c.observation()]);
        let before = snapshot(&conv);
        let mut live = conv.open();
        // Drop a pending save deterministically, before it can start a transaction.
        {
            let _guard = conv.save.lock().await;
            let mut pending = std::pin::pin!(conv.checkpoint(replacement.clone()));
            assert!(futures::poll!(&mut pending).is_pending());
        }
        assert_eq!(snapshot(&conv), before);
        sqlx::query(
            "CREATE TRIGGER reject_checkpoint BEFORE UPDATE ON conversations
             FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('checkpoint rejected')",
        )
        .execute(&db.pool)
        .await?;
        let err = conv.checkpoint(replacement).await.unwrap_err();
        assert!(format!("{err:#}").contains("checkpoint rejected"));
        assert_eq!(conv.context_revision(), live.revision);
        assert!(live.events.try_recv().is_err());
        assert_eq!(snapshot(&conv), before);
        let restored = Conversations::load(db).await?.get(conv.id).await?.unwrap();
        assert_eq!(snapshot(&restored), before);
        Ok(())
    }

    #[tokio::test]
    async fn captures_follow_tool_batch_and_do_not_create_owner_turns() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let conv = chats.create("test", None).await?;
        let store = crate::attachments::Attachments::new(db, Arc::new(object_store::memory::InMemory::new()));
        let route = TurnModel {
            agent_id: None,
            provider: Uuid::nil(),
            model: "test".into(),
            context_window: None,
            effort: None,
        };
        prepare_turn(&conv, "show me".into(), None, route, false, vec![]).await?;
        let llm = LlmClient::new(String::new(), None, "test".into());
        let manager = crate::context::Manager::new(&llm, "system", &[])?.with_images(&store, true);
        manager.prepare(&conv, None, false).await?;
        let reply = serde_json::from_value(json!({"role":"assistant","tool_calls":[
            {"id":"a","type":"function","function":{"name":"capsule_capture","arguments":"{}"}},
            {"id":"b","type":"function","function":{"name":"time_now","arguments":"{}"}}
        ]}))?;
        conv.commit_reply(&reply).await?;
        let mut png = std::io::Cursor::new(Vec::new());
        image::DynamicImage::new_rgba8(2, 2).write_to(&mut png, image::ImageFormat::Png)?;
        let file = store.stage("capture.png", png.into_inner()).await?;
        conv.show_attachments(std::slice::from_ref(&file)).await?;
        conv.tool_finished(Uuid::new_v4(), "a", true, "attached".into()).await;
        conv.tool_finished(Uuid::new_v4(), "b", false, "cancelled".into()).await;
        conv.commit_tool_media(vec![crate::llm::MediaPart {
            source: Default::default(),
            attachment: file.id,
            mime: file.mime,
            width: 2,
            height: 2,
            data: None,
        }])
        .await;
        let (messages, visible, _) = manager.prepare(&conv, None, false).await?;
        assert_eq!(
            messages.iter().map(|m| m.role.as_str()).collect::<Vec<_>>(),
            ["system", "user", "assistant", "tool", "tool", "user"]
        );
        assert_eq!(messages[3].tool_call_id.as_deref(), Some("a"));
        assert_eq!(messages[4].tool_call_id.as_deref(), Some("b"));
        assert!(is_capture(&messages[5]));
        assert_eq!(messages[5].media[0].attachment, file.id);
        let text = manager.with_images(&store, false);
        let (messages, fallback, _) = text.prepare(&conv, None, false).await?;
        assert!(messages[5].media.is_empty());
        assert!(fallback.history < visible.history);
        assert_eq!(text.estimate(&conv).await?.history, fallback.history);
        conv.finish(Some(TurnOutcome::Completed)).await?;
        let branch = unum_proto::client::BranchRequest {
            turn: 0,
            regenerate: false,
            edited_text: None,
            keep_attachments: None,
        };
        let copy = chats.branch(&conv, &branch, &store).await?;
        let history = copy.active_history().2;
        assert_eq!(history.iter().filter(|m| owner_prompt(m)).count(), 1);
        let copied = history[4].media[0].attachment;
        assert_eq!(copied, file.id);
        store.get(copy.id, copied).await?;
        Ok(())
    }

    #[tokio::test]
    async fn only_committed_tool_results_advance_history() -> Result<()> {
        let conv = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?)
            .await?
            .create("test", None)
            .await?;
        let llm = LlmClient::new(String::new(), None, "test".into());
        let manager = crate::context::Manager::new(&llm, "system", &[])?;
        manager.prepare(&conv, None, false).await?;
        let before = conv.open();
        conv.finish_activity(Uuid::new_v4(), None, true, "nested".into());
        assert_eq!(conv.open().revision, before.revision);
        conv.tool_finished(Uuid::new_v4(), "t", false, "cancelled".into()).await;
        let after = conv.open();
        assert!(after.revision > before.revision);
        let expected = manager.cost(&Message::tool("t", "cancelled"));
        assert_eq!(after.usage.unwrap().history, expected);
        assert_eq!(manager.estimate(&conv).await?.history, expected);
        Ok(())
    }

    #[tokio::test]
    async fn restart_preserves_results_but_blocks_uncertain_calls() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let route = TurnModel {
            agent_id: None,
            provider: Uuid::nil(),
            model: "test".into(),
            context_window: None,
            effort: None,
        };
        for completed in [true, false] {
            let conversations = Conversations::load(db.clone()).await?;
            let conv = conversations.create("test", None).await?;
            prepare_turn(&conv, "work".into(), None, route.clone(), false, vec![]).await?;
            let llm = LlmClient::new(String::new(), None, "test".into());
            let manager = crate::context::Manager::new(&llm, "system", &[])?;
            manager.prepare(&conv, None, false).await?;
            let msg = serde_json::from_value(
                json!({"role":"assistant","tool_calls":[{"id":"t","type":"function","function":{"name":"env_exec","arguments":"{}"}}]}),
            )?;
            conv.commit_reply(&msg).await?;
            let id = Uuid::new_v4();
            let before = now();
            conv.tool_started(id, "env_exec", &json!({}));
            // Each call is timed from its own start, not from the turn's.
            let started = conv.with(|st| match st.stored.items.last() {
                Some(TranscriptItem::Tool { started_at, .. }) => *started_at,
                _ => None,
            });
            assert!(started.is_some_and(|t| t >= before));
            if completed {
                conv.tool_finished(id, "t", true, "saved".into()).await;
            }
            let restored = Conversations::load(db.clone()).await?.get(conv.id).await?.unwrap();
            assert!(!restored.open().running);
            assert_eq!(restored.open().usage.unwrap().history, manager.estimate(&restored).await?.history);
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
        let route = TurnModel {
            agent_id: None,
            provider: Uuid::nil(),
            model: "test".into(),
            context_window: None,
            effort: None,
        };
        prepare_turn(c, "message".into(), None, route, false, vec![]).await
    }

    #[tokio::test]
    async fn main_conversation_is_permanent_and_owner_scoped() -> Result<()> {
        let db = Db::connect_until(&unum_test_db::fresh().await?, 51).await?;
        let ordinary = Uuid::new_v4();
        sqlx::query(
            "INSERT INTO conversations(id,owner_id,title,created_at,updated_at) VALUES($1,$2,'Unum',1,1)",
        )
        .bind(ordinary.to_string())
        .bind(db.owner.to_string())
        .execute(&db.pool)
        .await?;
        db.migrate().await?;
        let other = Uuid::new_v4();
        sqlx::query("INSERT INTO accounts(id,email,display_name,role,status) VALUES($1,'second@example.invalid','Second','user','active')")
            .bind(other.to_string()).execute(&db.pool).await?;
        let chats = Conversations::load(db.clone()).await?;
        let page = chats
            .page(PageRequest::try_from(unum_proto::client::ConversationPageQuery::default()).unwrap())
            .await?;
        assert!(matches!(page.items.as_slice(), [s] if s.id == ordinary && !s.is_main));
        let main = page.main.unwrap();
        assert!(main.is_main && main.project.is_none() && main.title == "Unum");
        let second = chats.scoped(other);
        assert!(matches!(second.list().await?.as_slice(), [s] if s.is_main && s.id != main.id));
        assert!(second.get(main.id).await?.is_none());
        assert!(!chats.delete(main.id).await?);
        let c = chats.get(main.id).await?.unwrap();
        send(&c).await?;
        c.finish(Some(TurnOutcome::Completed)).await?;
        assert!(!chats.archive(c.id).await? && !chats.delete(c.id).await?);
        let files =
            crate::attachments::Attachments::new(db.clone(), Arc::new(object_store::memory::InMemory::new()));
        let req = serde_json::from_value(serde_json::json!({"turn":0,"regenerate":false}))?;
        let fork = chats.branch(&c, &req, &files).await?;
        assert!(!fork.summary().is_main && chats.delete(fork.id).await?);
        db.migrate().await?;
        let restored = Conversations::load(db).await?;
        let reopened = restored.get(main.id).await?.unwrap();
        assert!(reopened.summary().is_main && reopened.summary().title == "Unum");
        assert_eq!(reopened.active_history().2.len(), 1);
        assert_eq!(restored.list().await?.iter().filter(|s| s.is_main).count(), 1);
        Ok(())
    }

    #[tokio::test]
    async fn archive_windows_are_exclusive_and_never_read_restored_chats() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        let c = chats.create("many turns", None).await?;
        for _ in 0..3 {
            send(&c).await?;
            c.finish(Some(TurnOutcome::Completed)).await?;
        }
        assert!(chats.archive(c.id).await?);
        let latest = chats.transcript_window(c.id, true, None, 2, Window::Turns).await?.unwrap();
        assert_eq!((latest.item_start, latest.turn_start, latest.items.len()), (1, 1, 2));
        let first =
            chats.transcript_window(c.id, true, Some(latest.item_start), 2, Window::Turns).await?.unwrap();
        assert_eq!((first.item_start, first.turn_start, first.items.len()), (0, 0, 1));
        assert!(chats.transcript_window(c.id, true, Some(4), 2, Window::Turns).await?.is_none());
        assert!(chats.restore(c.id).await?);
        assert!(chats.transcript_window(c.id, true, None, 2, Window::Turns).await?.is_none());
        Ok(())
    }

    #[tokio::test]
    async fn archive_retires_handles_and_restores_history_after_restart() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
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
        assert!(chats.get(id).await?.is_none());
        assert!(send(&old).await.is_err());
        let chats = Conversations::load(db).await?;
        assert!(matches!(chats.list().await?.as_slice(), [main] if main.is_main));
        let listing = chats.archived().await?;
        assert_eq!(listing.days, 0);
        assert_eq!(listing.conversations[0].conversation.id, id);
        assert_eq!(chats.archived_items(id).await?.unwrap().len(), 1);
        assert!(chats.restore(id).await?);
        assert!(!chats.restore(id).await?);
        assert!(chats.archived_items(id).await?.is_none());
        let fresh = chats.get(id).await?.unwrap();
        assert_eq!(fresh.with(|s| (s.status.result_seq, s.status.read_seq)), (seq, seq));
        assert_eq!(fresh.active_history().2.len(), 1);
        assert!(send(&old).await.is_err());
        send(&fresh).await?;
        fresh.finish(Some(TurnOutcome::Completed)).await?;
        old.persist().await?;
        assert_eq!(
            Conversations::load(chats.db.clone()).await?.get(id).await?.unwrap().open().items.len(),
            2
        );
        Ok(())
    }

    #[tokio::test]
    async fn archive_and_turn_admission_are_exclusive() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        let scheduled = chats.create_run("task", None, true).await?;
        assert!(chats.archive(scheduled.id).await.is_err());
        let c = chats.create("chat", None).await?;
        let (archive, turn) = tokio::join!(chats.archive(c.id), send(&c));
        assert!(matches!((archive, turn), (Ok(true), Err(_)) | (Err(_), Ok(()))));
        Ok(())
    }

    #[tokio::test]
    async fn archive_cleanup_is_scoped_and_keeps_attachments() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let project = Uuid::new_v4();
        seed_project(&db, project).await?;
        let scoped = chats.create("project", Some(project)).await?.id;
        let global = chats.create("global", None).await?.id;
        sqlx::query("INSERT INTO attachments (id, conversation_id, name, mime, size, created_at,owner_id) VALUES ('file',$1,'a','text/plain',1,0,$2)")
            .bind(global.to_string()).bind(db.owner.to_string()).execute(&db.pool).await?;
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
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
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
        assert!(chats.get(active).await?.is_some());
        Ok(())
    }
}
