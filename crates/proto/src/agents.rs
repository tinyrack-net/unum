//! Owner-managed agent profiles. A PUT replaces the collection at the supplied revision.
use crate::{instructions::Instructions, policy::Decision};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use uuid::Uuid;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AgentProfiles {
    pub revision: u64,
    pub default_id: Uuid,
    pub agents: Vec<AgentProfile>,
}

impl AgentProfiles {
    /// A conversation may still reference a deleted profile. The store validates
    /// that the default exists before exposing a collection.
    pub fn resolve(&self, id: Option<Uuid>) -> &AgentProfile {
        id.and_then(|id| self.agents.iter().find(|a| a.id == id))
            .or_else(|| self.agents.iter().find(|a| a.id == self.default_id))
            .expect("missing default agent")
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AgentProfile {
    pub id: Uuid,
    pub name: String,
    pub description: String,
    pub instructions: String,
    pub model: Option<AgentModel>,
    pub allow_subagent: bool,
    /// Additional restrictions only; never grants.
    pub permissions: BTreeMap<String, Decision>,
    pub agent_edit: bool,
    /// Controls instructions, not availability of the profile.
    pub enabled: bool,
}

impl AgentProfile {
    pub fn instructions(&self) -> Instructions {
        Instructions {
            enabled: self.enabled,
            content: self.instructions.clone(),
            agent_edit: self.agent_edit,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AgentModel {
    pub provider: Uuid,
    pub model: String,
    /// Thinking level in the provider's own vocabulary. None inherits.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
}
