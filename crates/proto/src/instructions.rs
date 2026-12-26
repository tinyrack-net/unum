use serde::{Deserialize, Serialize};

pub const MAX_CHARS: usize = 16_000;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Instructions {
    pub enabled: bool,
    pub content: String,
    /// Lets any agent edit this text with tools. Older clients omit it, which
    /// turns editing off (the safe direction).
    #[serde(default)]
    pub agent_edit: bool,
}
impl Default for Instructions {
    fn default() -> Self {
        Self { enabled: true, content: String::new(), agent_edit: false }
    }
}

/// Which stored text an agent edit targets.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum InstructionScope {
    /// Shared by every agent that inherits.
    Global,
    /// One agent's own text, which replaces the global one.
    Agent,
}

/// Agent edit of the instructions. `revision` comes from `agent_read`.
/// Supply either `content` (replace all) or `old` and `new` (replace one
/// exact, unique passage).
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct EditInstructions {
    pub scope: InstructionScope,
    /// Name of the agent, only with the agent scope.
    #[serde(default)]
    pub agent: Option<String>,
    pub revision: String,
    #[serde(default)]
    pub content: Option<String>,
    #[serde(default)]
    pub old: Option<String>,
    #[serde(default)]
    pub new: Option<String>,
}

#[derive(Serialize, Deserialize)]
pub struct Diagnostics {
    pub enabled: bool,
}
