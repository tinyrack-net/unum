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
pub struct SubagentSettings {
    pub enabled: bool,
}

impl Default for SubagentSettings {
    fn default() -> Self {
        Self { enabled: true }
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
}

impl FeatureSettings {
    pub fn patched(mut self, patch: FeaturePatch) -> Self {
        if let Some(notes) = patch.notes {
            self.notes = notes;
        }
        if let Some(enabled) = patch.subagents.and_then(|s| s.enabled) {
            self.subagents.enabled = enabled;
        }
        self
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
