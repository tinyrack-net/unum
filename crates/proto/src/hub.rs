//! core <-> env-hub control API (HTTP + JSON, bearer token).

use serde::{Deserialize, Serialize};

use crate::{AccessMode, Capability};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderKind {
    /// Container managed by env-hub. `runtime` selects runc or runsc (gVisor).
    Docker,
    /// A machine running envd on its own (e.g. the desktop app). env-hub
    /// cannot snapshot or rebuild it.
    Node,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CreateEnvRequest {
    pub name: String,
    pub provider: ProviderKind,
    /// Docker: OCI runtime name (`runc`, `runsc`). Defaults to the hub setting.
    #[serde(default)]
    pub runtime: Option<String>,
    /// Docker: image. Defaults to the hub's sandbox image.
    #[serde(default)]
    pub image: Option<String>,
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
    /// Provisioned but envd has not connected yet.
    Starting,
    Connected,
    Disconnected,
    Repairing,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnvInfo {
    pub name: String,
    pub provider: ProviderKind,
    pub runtime: Option<String>,
    pub state: EnvState,
    pub mode: AccessMode,
    pub capabilities: Vec<Capability>,
    pub roots: Vec<String>,
    /// Snapshot labels, newest last.
    pub snapshots: Vec<String>,
    pub os: Option<String>,
    pub hostname: Option<String>,
}

/// Recovery ladder. Each level preserves less state than the previous one.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "level", rename_all = "snake_case")]
pub enum RepairLevel {
    /// L0: kill every process started by envd. Preserves everything.
    KillProcesses,
    /// L1/L2: restart the environment (container). Preserves disk.
    Restart,
    /// L3: recreate the system layer from a snapshot. Keeps /workspace.
    Rollback { snapshot: Option<String> },
    /// L4: recreate from the base image. Keeps /workspace.
    Rebuild,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RepairRequest {
    #[serde(flatten)]
    pub level: RepairLevel,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SnapshotRequest {
    pub label: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ErrorBody {
    pub error: String,
}
