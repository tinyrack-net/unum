//! Wire types shared by every AGENT component.
//!
//! * [`envd`]: env-hub <-> envd (the daemon inside every execution environment)
//! * [`hub`]: core <-> env-hub control API
//! * [`client`]: Flutter client <-> core
//! * [`browser`]: browser sessions (env-hub, browser-hub, vault)
//! * [`vault`]: core <-> vault (sealed secrets)
//! * [`skills`]: skills shared by core and the client
//! * [`mcp`]: remote MCP servers

pub mod browser;
pub mod client;
pub mod device;
pub mod envd;
pub mod features;
pub mod hub;
pub mod mcp;
pub mod policy;
pub mod runtime;
pub mod schedules;
pub mod skills;
pub mod subagents;
pub mod vault;

use serde::{Deserialize, Serialize};

/// What an execution environment can do. The agent only sees tools that the
/// environment's capabilities allow.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Capability {
    Exec,
    FsRead,
    FsWrite,
    Snapshot,
    Rebuild,
    Browser,
}

/// Access mode enforced locally by envd. A sandbox always runs `ReadWrite`;
/// "My Computer" lets the user choose.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum AccessMode {
    ReadOnly,
    #[default]
    ReadWrite,
}

impl AccessMode {
    pub fn capabilities(self) -> Vec<Capability> {
        match self {
            AccessMode::ReadOnly => vec![Capability::FsRead],
            AccessMode::ReadWrite => {
                vec![Capability::Exec, Capability::FsRead, Capability::FsWrite]
            }
        }
    }
}
