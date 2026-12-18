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
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Policy {
    #[serde(default)]
    pub rules: BTreeMap<String, Decision>,
    pub mode: Mode,
    #[serde(default)]
    pub revision: u64,
}
impl Default for Policy {
    fn default() -> Self {
        Self { rules: BTreeMap::new(), mode: Mode::Auto, revision: 0 }
    }
}
