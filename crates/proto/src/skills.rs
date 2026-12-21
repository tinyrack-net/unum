//! Skills are Markdown instructions and supporting text documents.

use serde::{Deserialize, Serialize};
use uuid::Uuid;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SkillSource {
    /// Made or imported by the user.
    User,
    /// Written by the agent.
    Agent,
    /// Immutable instructions shipped with core.
    System,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SkillSummary {
    pub id: Uuid,
    /// Lowercase letters, digits and `-`; unique.
    pub name: String,
    /// When to use the skill. The agent picks skills by this line.
    pub description: String,
    pub enabled: bool,
    pub source: SkillSource,
    /// Attached file paths.
    pub files: Vec<String>,
    pub updated_at: u64,
    pub revision: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SkillFile {
    /// Relative path, e.g. `references/report.md`.
    pub path: String,
    pub content: String,
}

/// A whole skill, as edited in Settings.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Skill {
    #[serde(flatten)]
    pub summary: SkillSummary,
    pub metadata: String,
    /// Instructions (the body of SKILL.md, markdown).
    pub body: String,
    pub files: Vec<SkillFile>,
    /// Explicit relative directory paths without trailing slashes.
    #[serde(default)]
    pub directories: Vec<String>,
}

/// `POST /api/skills`, `PUT /api/skills/{id}`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PutSkill {
    #[serde(default)]
    pub revision: Option<String>,
    #[serde(default)]
    pub metadata: Option<String>,
    pub name: String,
    pub description: String,
    pub body: String,
    #[serde(default = "yes")]
    pub enabled: bool,
    #[serde(default)]
    pub files: Vec<SkillFile>,
    /// Omitted or null preserves existing directories; an empty list clears them.
    #[serde(default)]
    pub directories: Option<Vec<String>>,
}

fn yes() -> bool {
    true
}

/// How much the agent may do with skills (Settings → Skills).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SkillAccess {
    /// Read and use skills.
    Read,
    /// Also create, change and delete skills.
    #[default]
    ReadWrite,
}
