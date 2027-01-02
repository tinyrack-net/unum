//! env-hub <-> envd protocol.
//!
//! envd always dials home to env-hub over WebSocket and authenticates with a
//! per-environment token. After the [`Hello`] frame, env-hub sends
//! [`HubToEnvd::Request`] frames and envd answers each with exactly one
//! [`EnvdToHub::Response`] carrying the same id.

use serde::{Deserialize, Serialize};
use uuid::Uuid;

/// Query parameters of the envd WebSocket endpoint.
pub const ENVD_PATH: &str = "/envd/connect";
/// The hub advertises this revision on upgrade; envd confirms it in Hello.
/// Bump for incompatible wire changes, independently of the binary release.
pub const ENVD_PROTOCOL_VERSION: u32 = 1;
pub const ENVD_PROTOCOL_HEADER: &str = "x-unum-envd-protocol";
pub const ENVD_UPDATE_REQUIRED: &str = "Incompatible envd protocol. Update envd and Unum server to matching versions; keep the existing pairing.";

/// Opt in to publishing the local tool catalog during the WebSocket upgrade.
pub const MCP_CAPABILITY: &str = "x-unum-mcp";
/// The hub can read and replace local MCP settings and accepts catalog updates.
pub const MCP_CONFIG_CAPABILITY: &str = "x-unum-mcp-config";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LocalServerState {
    /// Tools are cached and offered.
    Ready,
    /// Turned off in the settings.
    Off,
    /// Discovery failed; see `error`.
    Error,
    /// Enabled but not discovered yet (for example, WSL waits for a refresh).
    Unchecked,
}

/// Per-server summary. Launch settings are only returned by [`Op::McpGet`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LocalServer {
    pub name: String,
    /// `stdio` or `http`.
    pub transport: String,
    pub state: LocalServerState,
    #[serde(default)]
    pub tools: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// Tools found by the last check of a server that is off, for settings only.
    /// They are never part of the offered catalog. Older envds omit this.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_names: Option<Vec<String>>,
}

/// Settings as stored by envd (`mcpServers` entries) with their status.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LocalMcpConfig {
    pub servers: serde_json::Map<String, serde_json::Value>,
    pub status: Vec<LocalServer>,
    /// False when settings were supplied on stdin and cannot be saved.
    pub writable: bool,
    /// False on peers that would probe even disabled edits.
    #[serde(default)]
    pub supports_disabled_save: bool,
    /// Where envd keeps the settings, for display.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
}

/// Keep removals inside this envelope too: an older peer ignoring the
/// field must neither launch a replacement nor remove the original.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DisabledMcpSave {
    pub set: serde_json::Map<String, serde_json::Value>,
    #[serde(default)]
    pub remove: Vec<String>,
}

/// Changes apply atomically. Normal edits and explicit refreshes test servers first.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct LocalMcpUpdate {
    /// Exclusive alternative to a normal update. Never probes servers.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub save_disabled: Option<Box<DisabledMcpSave>>,
    /// Added or replaced entries (`mcpServers` format).
    #[serde(default)]
    pub set: serde_json::Map<String, serde_json::Value>,
    #[serde(default)]
    pub remove: Vec<String>,
    /// Rediscover tools of these unchanged servers.
    #[serde(default)]
    pub refresh: Vec<String>,
    /// Save even when a changed server fails to start; it is shown with its error.
    #[serde(default)]
    pub allow_errors: bool,
}

/// Only public descriptors cross the pairing connection, never launch settings.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LocalTool {
    pub server: String,
    pub name: String,
    #[serde(default)]
    pub description: String,
    pub schema: serde_json::Value,
}

pub const SEARCH_CAPABILITY: &str = "x-unum-folder-search";
pub const READ_BYTES_CAPABILITY: &str = "x-unum-read-bytes";
pub const FOLDER_CAPABILITY: &str = "x-unum-project-folders";

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Hello {
    pub protocol_version: u32,
    pub env_name: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub mcp: Vec<LocalTool>,
    /// Only sent after [`MCP_CONFIG_CAPABILITY`] negotiation.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub mcp_servers: Vec<LocalServer>,
    /// Accepts [`Op::McpGet`] and [`Op::McpUpdate`].
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub mcp_config: bool,
    pub envd_version: String,
    #[serde(default)]
    pub write_bytes: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub read_bytes: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub create_dir: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub search_dirs: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub home: Option<String>,
    pub os: String,
    pub hostname: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum EnvdToHub {
    Hello(Hello),
    Response {
        id: Uuid,
        result: OpResult,
    },
    /// The local MCP catalog changed. Sent before the response that caused it.
    Catalog {
        mcp: Vec<LocalTool>,
        mcp_servers: Vec<LocalServer>,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum HubToEnvd {
    CancelMcp { id: Uuid },
    Request { id: Uuid, op: Op },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum Op {
    McpCall { server: String, tool: String, arguments: serde_json::Value },
    McpGet,
    McpUpdate(LocalMcpUpdate),
    Exec(ExecRequest),
    ReadBytes { path: String },
    WriteBytes { path: String, data: String },
    ReadFile { path: String, max_bytes: Option<u64> },
    WriteFile { path: String, content: String },
    // Old envd ignores the optional field and returns Dir; core pages that reply locally.
    ListDir { path: String, page: Option<FolderWindow> },
    SearchDirs { root: String, query: String, hidden: bool, cursor: Option<Uuid> },
    Stat { path: String },
    CreateDir { path: String },
    Home,
    Status,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecRequest {
    pub cmd: String,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default)]
    pub env: Vec<(String, String)>,
    #[serde(default)]
    pub stdin: Option<String>,
    /// Defaults to [`ExecRequest::DEFAULT_TIMEOUT_SEC`].
    #[serde(default)]
    pub timeout_sec: Option<u64>,
}

impl ExecRequest {
    pub const DEFAULT_TIMEOUT_SEC: u64 = 120;
    pub const MAX_TIMEOUT_SEC: u64 = 1800;
    /// Output beyond this many bytes per stream is truncated.
    pub const MAX_OUTPUT_BYTES: usize = 64 * 1024;
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum OpResult {
    Ok { value: OpValue },
    Err { message: String },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum OpValue {
    Bytes { data: String },
    McpResult { result: serde_json::Value },
    McpConfig(LocalMcpConfig),
    Exec(ExecResult),
    File { content: String, truncated: bool },
    Dir { entries: Vec<DirEntry> },
    Folders(FolderPage),
    Search(DirectoryPage),
    Stat(DirEntry),
    Home { path: String },
    Status(EnvdStatus),
    Done,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecResult {
    /// None when the process was killed.
    pub exit_code: Option<i32>,
    pub stdout: String,
    pub stderr: String,
    pub truncated: bool,
    pub timed_out: bool,
    pub duration_ms: u64,
}

/// Random access for a scrollbar, unlike the forward-only recursive search.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct FolderWindow {
    pub offset: usize,
    pub limit: usize,
    pub hidden: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FolderPage {
    pub names: Vec<String>,
    pub total: usize,
}

impl FolderWindow {
    pub const MAX_LIMIT: usize = 128;

    /// Same ordering and filtering for local, WSL and legacy envd replies.
    pub fn select(self, mut names: Vec<String>) -> FolderPage {
        if !self.hidden {
            names.retain(|name| !name.starts_with('.'));
        }
        let total = names.len();
        let start = self.offset.min(total);
        let end = (start + self.limit.clamp(1, Self::MAX_LIMIT)).min(total);
        // Partition before sorting so a random jump doesn't sort the whole directory.
        let mut keyed: Vec<_> = names.into_iter().map(|name| (name.to_lowercase(), name)).collect();
        if end < total {
            keyed.select_nth_unstable(end);
        }
        keyed.truncate(end);
        if start > 0 && start < end {
            keyed.select_nth_unstable(start);
        }
        keyed[start..].sort_unstable();
        FolderPage { names: keyed.into_iter().skip(start).map(|(_, name)| name).collect(), total }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DirectoryPage {
    pub paths: Vec<String>,
    pub cursor: Option<Uuid>,
    pub truncated: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DirEntry {
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub hidden: bool,
    pub name: String,
    pub is_dir: bool,
    pub size: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnvdStatus {
    pub uptime_sec: u64,
    pub running_processes: usize,
    pub load_avg_1m: Option<f64>,
    pub mem_available_kb: Option<u64>,
    pub disk_free_kb: Option<u64>,
}

#[cfg(test)]
mod folder_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn folder_windows_are_optional_and_bounded() {
        let old: Op = serde_json::from_value(json!({"op":"list_dir", "path":"/"})).unwrap();
        assert!(matches!(old, Op::ListDir { page: None, .. }));
        let window = FolderWindow { offset: 1, limit: usize::MAX, hidden: false };
        let mut names = vec!["Same".to_owned(), "same".to_owned(), ".hidden".to_owned()];
        names.extend((0..256).rev().map(|i| format!("z{i:03}")));
        let page = window.select(names);
        assert_eq!(page.total, 258);
        assert_eq!(page.names.len(), FolderWindow::MAX_LIMIT);
        assert_eq!(page.names[0], "same");
        assert_eq!(page.names[1], "z000");
    }
}
