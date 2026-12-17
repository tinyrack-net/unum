//! Flutter client <-> core protocol (WebSocket, JSON text frames).

use serde::{Deserialize, Serialize};
use uuid::Uuid;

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
