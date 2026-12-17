//! Flutter client <-> core protocol.
//!
//! * REST (JSON) under `/api` for setup, auth, settings and environments.
//! * WebSocket `/ws?token=...` for chat (JSON text frames).

use serde::{Deserialize, Serialize};
use uuid::Uuid;

// ---------------------------------------------------------------------------
// Chat
//
// One WebSocket carries one conversation at a time. The client opens a
// conversation (new or existing); the server replays its transcript, then
// streams each turn. Conversations are stored on the server, so a reload or
// another device can continue them.

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ClientToCore {
    /// Switches this connection to a conversation. `id: None` starts a new
    /// one; it is created on the first message. The server answers with
    /// `Opened` and, for an existing conversation, its transcript.
    Open {
        #[serde(default)]
        id: Option<Uuid>,
    },
    UserMessage {
        text: String,
    },
    /// Cancels the running turn. Text streamed so far is kept.
    Stop,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum CoreToClient {
    /// Answer to `Open`. `items` is the transcript so far; `running` is true
    /// when a turn of this conversation is still in progress.
    Opened {
        #[serde(default)]
        id: Option<Uuid>,
        items: Vec<TranscriptItem>,
        running: bool,
    },
    /// A conversation was created by the first message of a new chat.
    Created {
        conversation: ConversationSummary,
    },
    /// Start of an assistant message. Text follows as `AssistantDelta`.
    AssistantStart,
    AssistantDelta {
        text: String,
    },
    ToolCall {
        id: Uuid,
        name: String,
        arguments: serde_json::Value,
    },
    ToolResult {
        id: Uuid,
        ok: bool,
        output: String,
    },
    /// The agent finished handling the last user message.
    TurnDone {
        /// The turn was cancelled with `Stop`.
        #[serde(default)]
        stopped: bool,
    },
    Error {
        message: String,
    },
}

/// One entry of a stored transcript, as the client renders it.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum TranscriptItem {
    User {
        text: String,
    },
    Assistant {
        text: String,
    },
    Tool {
        id: Uuid,
        name: String,
        arguments: serde_json::Value,
        #[serde(default)]
        ok: Option<bool>,
        #[serde(default)]
        output: Option<String>,
    },
    Error {
        message: String,
    },
}

/// `GET /api/conversations` (newest first).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConversationSummary {
    pub id: Uuid,
    pub title: String,
    pub created_at: u64,
    pub updated_at: u64,
}

// ---------------------------------------------------------------------------
// Setup and auth

/// `GET /api/status` (public).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ServerStatus {
    pub name: String,
    pub version: String,
    /// False until first-run setup is completed.
    pub configured: bool,
    /// LLM defaults from the server environment, used to pre-fill setup.
    pub llm_defaults: LlmDefaults,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LlmDefaults {
    pub base_url: String,
    pub model: String,
    /// The server environment provides an API key.
    pub has_key: bool,
}

/// LLM settings as sent by the client. `api_key: None` keeps the current key
/// (or the server environment key).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LlmSettingsInput {
    pub base_url: String,
    #[serde(default)]
    pub api_key: Option<String>,
    pub model: String,
}

/// LLM settings as returned to the client. The key is never returned.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LlmSettingsView {
    pub base_url: String,
    pub model: String,
    /// `custom`: a key was saved in settings. `server`: the server
    /// environment key is used. `none`: no key.
    pub key_source: String,
}

/// `POST /api/setup` (public, requires the setup code from the server logs).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SetupRequest {
    pub setup_code: String,
    pub password: String,
    pub llm: LlmSettingsInput,
    pub device_name: String,
    /// Create a default sandbox named `sandbox-1`.
    #[serde(default)]
    pub create_sandbox: bool,
}

/// `POST /api/llm/models`: lists models with the given settings. Requires a
/// session or the setup code.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LlmModelsRequest {
    #[serde(default)]
    pub setup_code: Option<String>,
    pub base_url: String,
    #[serde(default)]
    pub api_key: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LoginRequest {
    pub password: String,
    pub device_name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuthResponse {
    pub token: String,
    pub session: SessionView,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionView {
    pub id: Uuid,
    pub name: String,
    pub created_at: u64,
    pub last_seen: u64,
    /// The session making the request.
    pub current: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChangePasswordRequest {
    pub current_password: String,
    pub new_password: String,
}
