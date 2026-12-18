use serde::{Deserialize, Serialize};
use uuid::Uuid;
#[derive(Serialize, Deserialize)]
pub struct NoteScope {
    pub project_id: Option<Uuid>,
    pub revision: Option<i64>,
}

#[derive(Debug, Default, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Access {
    #[default]
    Off,
    Read,
    ReadWrite,
}

#[derive(Serialize, Deserialize)]
#[serde(default)]
pub struct FeatureSettings {
    pub notes: Access,
    pub subagents: SubagentSettings,
}

impl Default for FeatureSettings {
    fn default() -> Self {
        Self { notes: Access::ReadWrite, subagents: SubagentSettings::default() }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct SubagentSettings {
    pub enabled: bool,
    pub max_concurrent: u32,
    pub max_steps: u32,
    pub max_runs_per_turn: u32,
    pub agents: Vec<crate::subagents::Definition>,
}

impl Default for SubagentSettings {
    fn default() -> Self {
        Self {
            enabled: false,
            max_concurrent: 3,
            max_steps: 20,
            max_runs_per_turn: 6,
            agents: crate::subagents::defaults(),
        }
    }
}

#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FeaturePatch {
    pub notes: Option<Access>,
    pub subagents: Option<SubagentPatch>,
}

#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SubagentPatch {
    pub enabled: Option<bool>,
    pub max_concurrent: Option<u32>,
    pub max_steps: Option<u32>,
    pub max_runs_per_turn: Option<u32>,
    pub agents: Option<Vec<crate::subagents::Definition>>,
}

impl FeatureSettings {
    pub fn patched(self, patch: FeaturePatch) -> Result<Self, &'static str> {
        let old = self.subagents;
        let p = patch.subagents.unwrap_or_default();
        let subagents = SubagentSettings {
            agents: p.agents.unwrap_or(old.agents),
            enabled: p.enabled.unwrap_or(old.enabled),
            max_concurrent: p.max_concurrent.unwrap_or(old.max_concurrent),
            max_steps: p.max_steps.unwrap_or(old.max_steps),
            max_runs_per_turn: p.max_runs_per_turn.unwrap_or(old.max_runs_per_turn),
        };
        crate::subagents::validate(&subagents.agents)?;
        if !(1..=8).contains(&subagents.max_concurrent) {
            return Err("max_concurrent must be between 1 and 8");
        }
        if !(1..=40).contains(&subagents.max_steps) {
            return Err("max_steps must be between 1 and 40");
        }
        if !(1..=16).contains(&subagents.max_runs_per_turn) {
            return Err("max_runs_per_turn must be between 1 and 16");
        }
        Ok(Self { notes: patch.notes.unwrap_or(self.notes), subagents })
    }
}

#[derive(Serialize, Deserialize)]
pub struct Note {
    pub id: Uuid,
    pub project_id: Option<Uuid>,
    pub title: String,
    pub content: String,
    pub revision: i64,
    pub created_at: i64,
    pub updated_at: i64,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WriteNote {
    pub id: Option<Uuid>,
    pub revision: Option<i64>,
    pub title: String,
    pub content: String,
}
#[derive(Serialize, Deserialize, Default)]
#[serde(default, deny_unknown_fields)]
pub struct SearchNotes {
    pub query: String,
    pub limit: Option<u32>,
    pub offset: u32,
}
#[derive(Serialize, Deserialize)]
pub struct NoteHit {
    pub id: Uuid,
    pub project_id: Option<Uuid>,
    pub title: String,
    pub excerpt: String,
    pub updated_at: i64,
}
#[derive(Serialize, Deserialize)]
pub struct Hits {
    pub results: Vec<NoteHit>,
    pub has_more: bool,
}
