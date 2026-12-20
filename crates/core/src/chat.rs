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
        Activity, ContextUsage, ConversationActivity, ConversationState, ConversationSummary, CoreToClient,
        Phase, RequestKind, RequestResponse, RequestState, TranscriptItem, TurnModel, TurnOutcome,
    },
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
    /// Next-input estimate for committed history only.
    #[serde(default)]
    usage: Option<ContextUsage>,
    #[serde(default)]
    observation: Option<Observation>,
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
                    let missing = Message::tool(call.id, INTERRUPTED);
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
        self.items.push(TranscriptItem::Error { message: INTERRUPTED.into() });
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

struct State {
    fixed_cost: Option<([u8; 32], usize)>,
    costs: Costs,
    stream: StreamCost,
    revision: u64,
    status: ConversationActivity,
    stored: Stored,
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

impl State {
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
                    if c.covered_until <= self.stored.history.len() =>
                {
                    Some((c.covered_until, c.summary.clone()))
                }
                _ => None,
            })
            .unwrap_or_default()
    }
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
    /// Loads every conversation. A personal server holds few enough that
    /// keeping them in memory is simpler than paging.
    pub async fn load(db: Db) -> Result<Self> {
        let rows = sqlx::query(
            "SELECT id, title, created_at, updated_at, history, items, project_id, scheduled, running, usage, activity FROM conversations",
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
            Stored {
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
            observation: None,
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
                observation: None,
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

    /// Deletes a conversation, stopping its turn if one is running.
    pub async fn delete(&self, id: Uuid) -> Result<bool> {
        self.remove(id, false).await
    }
    pub async fn delete_scheduled(&self, id: Uuid) -> Result<bool> {
        self.remove(id, true).await
    }
    async fn remove(&self, id: Uuid, scheduled_only: bool) -> Result<bool> {
        let Some(c) = self.get(id).await else { return Ok(false) };
        let _guard = c.save.lock().await;
        if c.with(|st| st.deleted || (scheduled_only && !st.stored.scheduled)) {
            return Ok(false);
        }
        let mut map = self.map.write().await;
        sqlx::query("DELETE FROM conversations WHERE id = $1")
            .bind(id.to_string())
            .execute(&self.db.pool)
            .await?;
        c.with(|st| st.deleted = true);
        c.stop();
        map.remove(&id);
        self.sidebar.remove(id);
        Ok(true)
    }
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
        scheduled: row.try_get::<i64, _>("scheduled")? != 0,
        summary: ConversationSummary {
            id: row.get::<String, _>("id").parse()?,
            title: row.get("title"),
            created_at: row.get::<i64, _>("created_at") as u64,
            updated_at: row.get::<i64, _>("updated_at") as u64,
            project: row.get::<Option<String>, _>("project_id").and_then(|p| p.parse().ok()),
        },
        history: serde_json::from_str(&row.get::<String, _>("history"))?,
        items: serde_json::from_str(&row.get::<String, _>("items"))?,
        observation: saved.as_ref().and_then(|p| p.observation.clone()),
        usage: saved.map(|p| p.usage),
    })
}

/// What a client receives when it opens a conversation.
pub struct Opened {
    pub usage: Option<ContextUsage>,
    pub revision: u64,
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
                fixed_cost: None,
                costs: Costs::default(),
                stream: StreamCost::default(),
                revision: 0,
                status: ConversationActivity { id: stored.summary.id, ..Default::default() },
                stored,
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
                observation: None,
                usage: None,
            },
            self.sidebar.clone(),
        );
        child.ephemeral = true;
        child
    }

    pub(crate) fn publish_run(&self, run: &unum_proto::subagents::Run) {
        self.with(|st| {
            if let Some(TranscriptItem::Subagent { run: old }) = st
                .stored
                .items
                .iter_mut()
                .rev()
                .find(|i| matches!(i,TranscriptItem::Subagent{run:r} if r.id==run.id))
            {
                old.clone_from(run);
            } else {
                st.stored.items.push(TranscriptItem::Subagent { run: run.clone() });
            }
            self.emit_locked(st, CoreToClient::Subagent { run: run.clone() });
        });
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
        self.stop.send_replace(true);
    }

    fn emit_locked(&self, _st: &State, ev: CoreToClient) {
        let _ = self.events.send(ev);
    }

    fn with<R>(&self, f: impl FnOnce(&mut State) -> R) -> R {
        f(&mut self.state.lock().unwrap())
    }

    async fn persist(&self) -> Result<()> {
        self.save_with(None, None, None).await
    }

    // Stage the timeline marker and checkpoint in the same existing row. Publish only
    // after a successful write, while still holding the per-conversation save lock.
    async fn save_with(
        &self,
        checkpoint: Option<unum_proto::client::Checkpoint>,
        file: Option<unum_proto::client::Attachment>,
        after: Option<ContextUsage>,
    ) -> Result<()> {
        let guard = self.save.lock().await;
        self.save_locked(&guard, checkpoint, file, after).await
    }

    async fn save_locked(
        &self,
        _guard: &tokio::sync::MutexGuard<'_, ()>,
        checkpoint: Option<unum_proto::client::Checkpoint>,
        file: Option<unum_proto::client::Attachment>,
        after: Option<ContextUsage>,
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
                after
                    .as_ref()
                    .or(st.stored.usage.as_ref())
                    .map(|usage| {
                        serde_json::to_string(&SavedProjection {
                            usage: usage.clone(),
                            observation: if checkpoint.is_some() {
                                None
                            } else {
                                st.stored.observation.clone()
                            },
                        })
                    })
                    .transpose()?,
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
                st.stored.observation = None;
                st.stored.usage = after;
                self.publish_usage(st);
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

    #[cfg(test)]
    pub(crate) fn active_history(&self) -> (usize, String, Vec<Message>) {
        self.with(|st| {
            let (offset, summary) = st.handoff();
            (offset, summary, st.stored.history[offset..].to_vec())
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
            let costs = st.costs.values[offset..].to_vec();
            let messages = st.stored.history[offset..]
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
            for (i, cost) in costs.iter().enumerate() {
                // A removed attachment or changed vision capability alters projection.
                if st.stored.history[offset + i].images.is_empty() {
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
        self.save_with(Some(cp), None, after).await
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
            let cost = crate::context::message_cost(crate::context::tokenizer_for(&model), &message);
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
            st.costs.values[len - 1] = cost;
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
        let Some(text) = self.with(|st| st.partial.clone()) else { return };
        let priced =
            if text.trim().is_empty() { None } else { Some(self.priced(Message::assistant(text)).await) };
        self.with(|st| {
            let text = st.partial.take().unwrap_or_default();
            let tail = &text[std::mem::take(&mut st.displayed)..];
            if !tail.trim().is_empty() {
                st.stored.items.push(TranscriptItem::Assistant { text: tail.to_owned() });
            }
            if let Some(priced) = priced {
                self.append(st, priced);
            } else if std::mem::take(&mut st.stream).tokens != 0 {
                self.publish_usage(st);
            }
        });
        self.persist_logged().await;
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
        self.save_with(None, Some(file), None).await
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
        let priced = self.priced(Message::tool(call_id, output.clone())).await;
        self.finish_activity(id, Some(priced), ok, output);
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
            for item in st.stored.items.iter_mut().rev() {
                if let TranscriptItem::Tool { id: tid, ok: o, output: out, .. } = item
                    && *tid == id
                {
                    *o = Some(ok);
                    *out = Some(output.clone());
                    break;
                }
            }
            self.emit_locked(st, CoreToClient::ToolResult { id, ok, output });
            if let Some(priced) = priced {
                self.append(st, priced);
            }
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
        if let Err(error) = self.save_locked(&guard, None, None, None).await {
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
            st.stored.usage.clone(),
        );
        st.begin();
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
    if let Err(e) = conv.save_locked(&guard, None, None, None).await {
        conv.with(|st| {
            st.activity = None;
            st.status = previous.0;
            st.stored.summary.updated_at = previous.1;
            st.stored.scheduled = previous.2;
            st.stored.items.truncate(previous.3);
            st.stored.history.truncate(previous.4);
            st.stored.usage = previous.5;
            conv.publish_usage(st);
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
    // Also covers a stop between retries, outside the streaming select.
    conv.commit_partial().await;
    if let Err(e) = &outcome {
        warn!(id=%conv.id,"turn failed: {e:#}");
        conv.error(format!("{e:#}")).await;
    }
    // A stop may win even before the first projection, e.g. during MCP
    // discovery. Don't leave a previous turn's estimate on the new transcript.
    if (conv.usage().is_none()
        || !matches!(outcome, Ok(false))
        || matches!(command, Some(unum_proto::client::ChatCommand::Resume)))
        && let Ok(Ok(usage)) =
            tokio::time::timeout(std::time::Duration::from_secs(2), crate::agent::usage(&turn)).await
    {
        conv.set_usage(usage);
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
    async fn streaming_snapshot_reconciles_once_before_done() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let conv = Conversations::load(db.clone()).await?.create("test", None).await?;
        let route = TurnModel { provider: Uuid::nil(), model: "test".into(), context_window: None };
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
        let restored = Conversations::load(db).await?.get(conv.id).await.unwrap();
        assert_eq!(restored.open().usage.unwrap().history, expected);
        Ok(())
    }

    #[tokio::test]
    async fn checkpoint_and_meter_are_durable_together() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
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
        let restored = Conversations::load(db).await?.get(conv.id).await.unwrap();
        let usage = restored.open().usage.unwrap();
        assert_eq!((usage.history, usage.summary), (after, handoff));
        assert_eq!(manager.estimate(&restored).await?.history, after);
        Ok(())
    }

    #[tokio::test]
    async fn only_committed_tool_results_advance_history() -> Result<()> {
        let conv =
            Conversations::load(Db::connect("sqlite::memory:").await?).await?.create("test", None).await?;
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
        let db = Db::connect("sqlite::memory:").await?;
        let route = TurnModel { provider: Uuid::nil(), model: "test".into(), context_window: None };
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
            conv.tool_started(id, "env_exec", &json!({}));
            if completed {
                conv.tool_finished(id, "t", true, "saved".into()).await;
            }
            let restored = Conversations::load(db.clone()).await?.get(conv.id).await.unwrap();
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
