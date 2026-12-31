//! Wire types shared by every Unum component.
//!
//! * [`envd`]: env-hub <-> envd (the daemon inside every execution environment)
//! * [`hub`]: core <-> env-hub control API
//! * [`client`]: Flutter client <-> core
//! * [`browser`]: browser sessions (browser-hub, vault)
//! * [`vault`]: core <-> vault (sealed secrets)
//! * [`skills`]: skills shared by core and the client
//! * [`mcp`]: remote MCP servers

pub mod agents;
pub mod browser;
pub mod client;
pub mod connect;
pub mod device;
pub mod envd;
pub mod features;
pub mod hub;
pub mod instructions;
pub mod mcp;
pub mod pods;
pub mod policy;
pub mod prompts;
pub mod runtime;
pub mod schedules;
pub mod skills;
pub mod sqlite;
pub mod subagents;
pub mod vault;
