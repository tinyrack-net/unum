//! Remote MCP servers as managed in Settings → MCP.

use serde::{Deserialize, Serialize};
use uuid::Uuid;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum McpAuth {
    None,
    /// A static token or header value kept in the vault.
    Token,
    /// OAuth 2.1, tokens kept and refreshed by the vault.
    Oauth,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum McpStatus {
    /// Tools are loaded and usable.
    Connected,
    /// The server wants a sign-in (OAuth) or a token.
    NeedsAuth,
    /// The last attempt failed; see `last_error`.
    Error,
    /// Turned off by the user.
    Disabled,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct McpTool {
    pub name: String,
    #[serde(default)]
    pub description: String,
    /// The server marks the tool read-only (`annotations.readOnlyHint`).
    #[serde(default)]
    pub read_only: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct McpServer {
    pub id: Uuid,
    /// Prefix of the tools the agent sees: `mcp__<name>__<tool>`.
    pub name: String,
    pub title: String,
    pub url: String,
    pub auth: McpAuth,
    /// Vault secret with the token or OAuth tokens. Never a value.
    pub secret_id: Option<Uuid>,
    pub enabled: bool,
    /// `user` or `agent`.
    pub source: String,
    pub status: McpStatus,
    /// The last connection result whether or not the server is on. Settings can
    /// check a server that is off; only `status` offers its tools to the agent.
    pub connection: McpStatus,
    pub tools: Vec<McpTool>,
    pub last_error: Option<String>,
}

/// `POST /api/mcp` and `PUT /api/mcp/{id}`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PutMcpServer {
    pub title: String,
    /// Optional; derived from the title when empty.
    #[serde(default)]
    pub name: Option<String>,
    pub url: String,
    pub auth: McpAuth,
    /// For `token`: the header to send (default `Authorization`).
    #[serde(default)]
    pub auth_header: Option<String>,
    /// For `token`: value template with `{token}` (default `Bearer {token}`).
    #[serde(default)]
    pub auth_scheme: Option<String>,
    /// For `token`: the token itself. Goes to the vault; never stored here.
    #[serde(default)]
    pub token: Option<String>,
    /// User-selected shared token; never owned by the server connection.
    #[serde(default)]
    pub secret_id: Option<Uuid>,
    #[serde(default = "yes")]
    pub enabled: bool,
}

fn yes() -> bool {
    true
}

/// `POST /api/mcp/{id}/connect`: starts an OAuth sign-in.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct McpConnect {
    /// Open this in a browser window; it returns to core's callback.
    pub authorize_url: String,
}

/// What the agent may do with MCP servers (Settings → MCP).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum McpAccess {
    /// Use connected servers only.
    Use,
    /// Also add servers (the user still signs in or enters tokens).
    #[default]
    Manage,
}
