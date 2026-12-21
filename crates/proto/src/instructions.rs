use serde::{Deserialize, Serialize};

pub const MAX_CHARS: usize = 16_000;

#[derive(Clone, Serialize, Deserialize)]
pub struct Instructions {
    pub enabled: bool,
    pub content: String,
    /// Lets the agent read and edit the instructions with tools. Older
    /// clients omit it, which turns editing off (the safe direction).
    #[serde(default)]
    pub agent_edit: bool,
}
impl Default for Instructions {
    fn default() -> Self {
        Self { enabled: true, content: String::new(), agent_edit: false }
    }
}

/// Agent edit of the instructions. `revision` comes from `instructions_read`.
/// Supply either `content` (replace all) or `old` and `new` (replace one
/// exact, unique passage).
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct EditInstructions {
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

#[derive(Clone, Serialize, Deserialize)]
pub struct Prompt {
    pub text: String,
}
