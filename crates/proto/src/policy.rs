//! Saved permission policy.
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Decision {
    Auto,
    Ask,
    Deny,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Mode {
    Ask,
    Smart,
    Auto,
    Deny,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Policy {
    #[serde(default)]
    pub rules: BTreeMap<String, Decision>,
    /// Revision of the profile set used for this turn.
    #[serde(skip)]
    pub agent_revision: u64,
    /// Active profile. These and the parent guards never cross the wire.
    #[serde(skip)]
    pub agent_overrides: BTreeMap<String, Decision>,
    /// Each ancestor resolves against the global policy, even with no overrides.
    #[serde(skip)]
    pub parent_guards: Vec<BTreeMap<String, Decision>>,
    /// Turn-local restrictions, never persisted or accepted from clients.
    #[serde(skip)]
    pub ceilings: Vec<BTreeMap<String, Decision>>,
    /// Parent identity for refreshing restrictions during detached work.
    #[serde(skip)]
    pub delegated_by: Option<uuid::Uuid>,
    pub mode: Mode,
    #[serde(default)]
    pub revision: u64,
}
impl Default for Policy {
    fn default() -> Self {
        Self {
            delegated_by: None,
            agent_revision: 0,
            agent_overrides: BTreeMap::new(),
            parent_guards: Vec::new(),
            ceilings: Vec::new(),
            rules: BTreeMap::new(),
            mode: Mode::Auto,
            revision: 0,
        }
    }
}

/// One row of `GET /api/settings/policy/tools`: a permission the owner can set,
/// whether or not the tool is available right now.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PolicyTool {
    /// Exact rule key.
    pub key: String,
    /// Wildcard rule key that owns `key`.
    pub group: String,
    pub description: String,
    /// Descriptive only. It does not change how the policy treats a built-in.
    pub read_only: bool,
    /// What the saved global policy decides, without agent overrides.
    pub global: Decision,
}
