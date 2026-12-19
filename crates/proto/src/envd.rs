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
/// Older hubs reject unknown Hello fields. Opt in during the WebSocket upgrade.
pub const MCP_CAPABILITY: &str = "x-unum-mcp";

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
    pub env_name: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub mcp: Vec<LocalTool>,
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
    Response { id: Uuid, result: OpResult },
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
    Exec(ExecRequest),
    ReadBytes { path: String },
    WriteBytes { path: String, data: String },
    ReadFile { path: String, max_bytes: Option<u64> },
    WriteFile { path: String, content: String },
    ListDir { path: String },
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
    Exec(ExecResult),
    File { content: String, truncated: bool },
    Dir { entries: Vec<DirEntry> },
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
