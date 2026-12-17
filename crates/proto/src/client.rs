//! Flutter client <-> core protocol.
//!
//! * REST (JSON) under `/api` for setup, auth, settings and environments.
//! * WebSocket `/ws?token=...` for chat (JSON text frames).

use serde::{Deserialize, Serialize};
use uuid::Uuid;

// ---------------------------------------------------------------------------
// Chat

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ClientToCore {
    UserMessage {
        text: String,
    },
    /// Clears the conversation of this connection.
    Reset,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum CoreToClient {
    AssistantMessage {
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
    TurnDone,
    Error {
        message: String,
    },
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
