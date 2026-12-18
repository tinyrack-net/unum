//! Skills: reusable instructions with attached files.
//!
//! A skill is a `SKILL.md` (instructions) plus files such as scripts or
//! templates. The agent always sees each enabled skill's name and description;
//! it reads the instructions and files when a task calls for them and copies
//! files into an environment to run them. core never runs skill files.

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
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SkillFile {
    /// Relative path, e.g. `scripts/report.py`.
    pub path: String,
    pub content: String,
}

/// A whole skill, as edited in Settings.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Skill {
    #[serde(flatten)]
    pub summary: SkillSummary,
    /// Instructions (the body of SKILL.md, markdown).
    pub body: String,
    pub files: Vec<SkillFile>,
}

/// `POST /api/skills`, `PUT /api/skills/{id}`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PutSkill {
    pub name: String,
    pub description: String,
    pub body: String,
    #[serde(default = "yes")]
    pub enabled: bool,
    #[serde(default)]
    pub files: Vec<SkillFile>,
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
