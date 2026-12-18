//! Saved permission policy. A missing mode denotes a pre-mode policy.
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
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Policy {
    #[serde(default)]
    pub rules: BTreeMap<String, Decision>,
    #[serde(default = "legacy_default")]
    pub default: Decision,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<Mode>,
    #[serde(default)]
    pub revision: u64,
}
fn legacy_default() -> Decision {
    Decision::Auto
}
impl Default for Policy {
    fn default() -> Self {
        Self { rules: BTreeMap::new(), default: Decision::Ask, mode: Some(Mode::Smart), revision: 0 }
    }
}
