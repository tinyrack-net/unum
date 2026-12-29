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
    /// Used by every agent that inherits. Always present in responses. Older
    /// clients omit it, which keeps the stored value.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub global_instructions: Option<Instructions>,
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

    /// The one text that applies to this agent: global or its own, never both.
    pub fn instructions(&self, agent: &AgentProfile) -> Instructions {
        if agent.inherits() {
            self.global_instructions.clone().unwrap_or_default()
        } else {
            agent.own_instructions()
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AgentProfile {
    pub id: Uuid,
    pub name: String,
    pub description: String,
    /// The agent's own text. Kept, but unused, while it inherits.
    pub instructions: String,
    /// Use the global instructions instead of the agent's own. Always present
    /// in responses; older clients omit it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inherit_instructions: Option<bool>,
    pub model: Option<AgentModel>,
    pub allow_subagent: bool,
    /// Sparse overrides. Missing keys inherit; an explicit Auto grants access for this profile.
    pub permissions: BTreeMap<String, Decision>,
    /// Whether agents may edit this agent's own text with tools.
    #[serde(default)]
    pub agent_edit: bool,
    /// Controls instructions, not availability of the profile.
    pub enabled: bool,
}

impl AgentProfile {
    pub fn inherits(&self) -> bool {
        self.inherit_instructions.unwrap_or(false)
    }

    pub fn own_instructions(&self) -> Instructions {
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

/// Diagnostics for the first interactive turn of a new global chat.
#[derive(Debug, Serialize, Deserialize)]
pub struct AgentPreview {
    pub prompt: String,
    /// Concatenate text verbatim, including inter-block whitespace.
    pub blocks: Vec<PreviewBlock>,
    pub tools: Vec<PreviewTool>,
    pub skills: Vec<PreviewSkill>,
    pub bindings: Vec<String>,
    pub excluded: Vec<PreviewExclusion>,
    /// Estimated fixed prefix, including direct tool definitions.
    pub tokens: Option<usize>,
}
#[derive(Debug, Serialize, Deserialize)]
pub struct PreviewBlock {
    pub id: String,
    pub text: String,
}
#[derive(Debug, Serialize, Deserialize)]
pub struct PreviewTool {
    pub name: String,
    pub description: String,
    pub parameters: serde_json::Value,
    pub direct: bool,
    pub code: bool,
}
#[derive(Debug, Serialize, Deserialize)]
pub struct PreviewSkill {
    pub name: String,
    pub description: String,
    pub body: String,
    pub source: crate::skills::SkillSource,
}
#[derive(Debug, Serialize, Deserialize)]
pub struct PreviewExclusion {
    pub name: String,
    pub reason: ExclusionReason,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ExclusionReason {
    Policy,
    Context,
    Dependency,
    Disabled,
}
