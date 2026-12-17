//! Conversations: stored transcripts and the turn that may be running.
//!
//! A turn runs in its own task, not in the WebSocket that started it. A
//! client that reloads, or another device, opens the conversation again and
//! receives the transcript so far followed by the live events of the running
//! turn. Each conversation is one JSON file in the data directory.

use std::{
    collections::HashMap,
    path::PathBuf,
    sync::{Arc, Mutex},
    time::{SystemTime, UNIX_EPOCH},
};

use agent_proto::client::{ConversationSummary, CoreToClient, TranscriptItem};
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use tokio::sync::{RwLock, broadcast, watch};
use tracing::warn;
use uuid::Uuid;

use crate::{hub::HubClient, llm::LlmClient, llm::Message};

/// Events buffered per conversation for slow listeners.
const EVENT_BUFFER: usize = 4096;

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Stored {
    summary: ConversationSummary,
    /// Model-facing history without the system prompt.
    history: Vec<Message>,
    /// Client-facing transcript.
    items: Vec<TranscriptItem>,
}

struct State {
    stored: Stored,
    running: bool,
    /// Assistant text streamed in the current step, not yet committed.
    partial: Option<String>,
    deleted: bool,
}

pub struct Conversation {
    pub id: Uuid,
    path: PathBuf,
    state: Mutex<State>,
    events: broadcast::Sender<CoreToClient>,
    stop: watch::Sender<bool>,
    /// Serializes file writes so an older snapshot never lands last.
    save: tokio::sync::Mutex<()>,
}

pub struct Conversations {
    dir: PathBuf,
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
    pub async fn load(dir: PathBuf) -> Result<Self> {
        tokio::fs::create_dir_all(&dir).await.with_context(|| format!("create {}", dir.display()))?;
        let mut map = HashMap::new();
        let mut entries = tokio::fs::read_dir(&dir).await?;
        while let Some(entry) = entries.next_entry().await? {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("json") {
                continue;
            }
            match tokio::fs::read(&path)
                .await
                .map_err(anyhow::Error::from)
                .and_then(|b| serde_json::from_slice::<Stored>(&b).map_err(anyhow::Error::from))
            {
                Ok(stored) => {
                    let c = Conversation::new(path, stored);
                    map.insert(c.id, Arc::new(c));
                }
                Err(e) => warn!(path = %path.display(), "skipping unreadable conversation: {e:#}"),
            }
        }
        Ok(Self { dir, map: RwLock::new(map) })
    }

    /// Newest first.
    pub async fn list(&self) -> Vec<ConversationSummary> {
        let map = self.map.read().await;
        let mut list: Vec<_> = map.values().map(|c| c.summary()).collect();
        list.sort_by(|a, b| b.updated_at.cmp(&a.updated_at).then(b.created_at.cmp(&a.created_at)));
        list
    }

    pub async fn get(&self, id: Uuid) -> Option<Arc<Conversation>> {
        self.map.read().await.get(&id).cloned()
    }

    /// Creates a conversation titled after its first message.
    pub async fn create(&self, first_message: &str) -> Result<Arc<Conversation>> {
        let id = Uuid::new_v4();
        let now = now();
        let stored = Stored {
            summary: ConversationSummary {
                id,
                title: title_from(first_message),
                created_at: now,
                updated_at: now,
            },
            history: vec![],
            items: vec![],
        };
        let c = Arc::new(Conversation::new(self.dir.join(format!("{id}.json")), stored));
        c.persist().await?;
        self.map.write().await.insert(id, c.clone());
        Ok(c)
    }

    /// Deletes a conversation, stopping its turn if one is running.
    pub async fn delete(&self, id: Uuid) -> Result<bool> {
        let Some(c) = self.map.write().await.remove(&id) else { return Ok(false) };
        c.state.lock().unwrap().deleted = true;
        c.stop.send_replace(true);
        let _guard = c.save.lock().await;
        match tokio::fs::remove_file(&c.path).await {
            Ok(()) => Ok(true),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(true),
            Err(e) => Err(e.into()),
        }
    }
}

/// What a client receives when it opens a conversation.
pub struct Opened {
    pub items: Vec<TranscriptItem>,
    pub running: bool,
    pub events: broadcast::Receiver<CoreToClient>,
}

impl Conversation {
    fn new(path: PathBuf, stored: Stored) -> Self {
        let (events, _) = broadcast::channel(EVENT_BUFFER);
        let (stop, _) = watch::channel(false);
        Self {
            id: stored.summary.id,
            path,
            state: Mutex::new(State { stored, running: false, partial: None, deleted: false }),
            events,
            stop,
            save: tokio::sync::Mutex::new(()),
        }
    }

    pub fn summary(&self) -> ConversationSummary {
        self.state.lock().unwrap().stored.summary.clone()
    }

    /// Transcript so far plus a subscription to what follows. Taken under one
    /// lock with every emit, so no event falls between the two.
    pub fn open(&self) -> Opened {
        let st = self.state.lock().unwrap();
        let mut items = st.stored.items.clone();
        if let Some(p) = st.partial.as_ref().filter(|p| !p.is_empty()) {
            items.push(TranscriptItem::Assistant { text: p.clone() });
        }
        Opened { items, running: st.running, events: self.events.subscribe() }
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
        let _guard = self.save.lock().await;
        let bytes = {
            let st = self.state.lock().unwrap();
            if st.deleted {
                return Ok(());
            }
            serde_json::to_vec(&st.stored)?
        };
        let tmp = self.path.with_extension("json.tmp");
        tokio::fs::write(&tmp, bytes).await?;
        tokio::fs::rename(&tmp, &self.path).await?;
        Ok(())
    }

    async fn persist_logged(&self) {
        if let Err(e) = self.persist().await {
            warn!(id = %self.id, "saving conversation failed: {e:#}");
        }
    }

    // ---- turn steps, used by the agent loop

    pub(crate) fn history(&self) -> Vec<Message> {
        self.state.lock().unwrap().stored.history.clone()
    }

    pub(crate) fn stop_signal(&self) -> watch::Receiver<bool> {
        self.stop.subscribe()
    }

    pub(crate) fn on_text(&self, text: &str) {
        self.with(|st| {
            if st.partial.is_none() {
                st.partial = Some(String::new());
                self.emit_locked(st, CoreToClient::AssistantStart);
            }
            st.partial.as_mut().unwrap().push_str(text);
            self.emit_locked(st, CoreToClient::AssistantDelta { text: text.to_string() });
        });
    }

    /// Commits the model's reply of one step.
    pub(crate) async fn commit_reply(&self, reply: &Message) {
        self.with(|st| {
            st.stored.history.push(reply.clone());
            let streamed = st.partial.take().unwrap_or_default();
            let text =
                if streamed.trim().is_empty() { reply.content.clone().unwrap_or_default() } else { streamed };
            if !text.trim().is_empty() {
                st.stored.items.push(TranscriptItem::Assistant { text });
            }
        });
        self.persist_logged().await;
    }

    /// Keeps text streamed before a stop or an error as an assistant message.
    pub(crate) async fn commit_partial(&self) {
        let changed = self.with(|st| {
            let Some(text) = st.partial.take().filter(|t| !t.trim().is_empty()) else { return false };
            st.stored.history.push(Message::assistant(text.clone()));
            st.stored.items.push(TranscriptItem::Assistant { text });
            true
        });
        if changed {
            self.persist_logged().await;
        }
    }

    pub(crate) fn tool_started(&self, id: Uuid, name: &str, arguments: &serde_json::Value) {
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

    pub(crate) async fn tool_finished(&self, id: Uuid, call_id: &str, ok: bool, output: String) {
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
            st.stored.history.push(Message::tool(call_id, output.clone()));
            self.emit_locked(st, CoreToClient::ToolResult { id, ok, output });
        });
        self.persist_logged().await;
    }

    pub(crate) async fn error(&self, message: String) {
        self.with(|st| {
            st.stored.items.push(TranscriptItem::Error { message: message.clone() });
            self.emit_locked(st, CoreToClient::Error { message });
        });
        self.persist_logged().await;
    }

    async fn finish(&self, stopped: bool) {
        self.with(|st| {
            st.running = false;
            st.partial = None;
            st.stored.summary.updated_at = now();
            self.emit_locked(st, CoreToClient::TurnDone { stopped });
        });
        self.persist_logged().await;
    }
}

/// Starts a turn in the background. Fails when one is already running.
pub async fn start_turn(conv: Arc<Conversation>, hub: HubClient, llm: LlmClient, text: String) -> Result<()> {
    conv.with(|st| {
        if st.running {
            bail!("a reply is still in progress");
        }
        st.running = true;
        st.partial = None;
        st.stored.summary.updated_at = now();
        st.stored.history.push(Message::user(text.clone()));
        st.stored.items.push(TranscriptItem::User { text });
        Ok(())
    })?;
    conv.stop.send_replace(false);
    conv.persist_logged().await;
    tokio::spawn(async move {
        let stopped = match crate::agent::run(&conv, &hub, &llm).await {
            Ok(stopped) => stopped,
            Err(e) => {
                warn!(id = %conv.id, "turn failed: {e:#}");
                conv.commit_partial().await;
                conv.error(format!("{e:#}")).await;
                false
            }
        };
        conv.finish(stopped).await;
    });
    Ok(())
}
