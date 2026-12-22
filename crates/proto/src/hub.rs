//! Environment registry and pairing types.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderKind {
    /// Deployment-provided sandbox. Not selectable by pairing clients.
    Sandbox,
    Node,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WslOrigin {
    pub parent_env: String,
    pub distribution: String,
    pub version: u8,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CreateEnvRequest {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wsl: Option<WslOrigin>,
    pub name: String,
    pub provider: ProviderKind,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CreateEnvResponse {
    pub env: EnvInfo,
    /// Node only: token the user pastes into envd. Shown once.
    pub pairing_token: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EnvState {
    Connected,
    Disconnected,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnvEnabled {
    pub enabled: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnvDetails {
    pub display_name: String,
    pub description: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnvInfo {
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub mcp_tools: std::collections::BTreeMap<String, Vec<String>>,
    /// Local MCP servers last reported by the environment, kept while offline.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub mcp_servers: Vec<crate::envd::LocalServer>,
    /// The connected envd lets clients edit its local MCP settings.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub mcp_config: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wsl: Option<WslOrigin>,
    pub display_name: String,
    pub description: String,
    pub enabled: bool,
    pub name: String,
    pub provider: ProviderKind,
    pub state: EnvState,
    pub os: Option<String>,
    pub hostname: Option<String>,
    #[serde(default)]
    pub create_dir: bool,
    #[serde(default)]
    pub home: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ErrorBody {
    pub error: String,
}
