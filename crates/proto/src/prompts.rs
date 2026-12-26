//! Texts Unum inserts into every agent's system prompt. A PUT replaces the
//! collection at the supplied revision; array order is insertion order.
use serde::{Deserialize, Serialize};

pub const MAX_CONTENT_CHARS: usize = 32 * 1024;
pub const MAX_NAME_CHARS: usize = 128;
pub const MAX_CUSTOM_BLOCKS: usize = 64;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PromptKind {
    /// Built-in literal text.
    Fixed,
    /// Built-in template, inserted only when its feature applies to the turn.
    Dynamic,
    /// Literal text added by the user.
    Custom,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PromptBlocks {
    pub revision: u64,
    pub blocks: Vec<PromptBlock>,
    /// Read-only texts sent outside the system prompt, in display order.
    pub references: Vec<PromptReferences>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PromptReferences {
    pub id: String,
    pub prompts: Vec<PromptReference>,
}

/// Runtime values appear as `{{name}}`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PromptReference {
    pub id: String,
    pub content: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PromptBlock {
    pub id: String,
    pub kind: PromptKind,
    pub name: Option<String>,
    pub enabled: bool,
    pub content: String,
    pub default_content: Option<String>,
    /// The edited text was based on a different default than the current one.
    pub default_changed: bool,
    pub variables: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PutPromptBlocks {
    pub revision: u64,
    pub blocks: Vec<PutPromptBlock>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PutPromptBlock {
    pub id: String,
    pub enabled: bool,
    #[serde(default)]
    pub name: Option<String>,
    /// None follows the built-in default.
    #[serde(default)]
    pub content: Option<String>,
}
