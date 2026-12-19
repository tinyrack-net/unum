use super::notes::Notes;
use crate::{
    agent::Turn,
    llm::{FunctionSpec, ToolSpec},
    policy::{self, Decision, Policy},
};
use anyhow::{Context, Result};
use serde_json::{Value, json};
use unum_proto::features::{Access, FeatureSettings};

#[derive(Clone, Copy, PartialEq)]
pub(super) enum Tool {
    Search,
    Read,
    Write,
}
pub(super) const REGISTRY: [Tool; 3] = [Tool::Search, Tool::Read, Tool::Write];
impl Tool {
    pub(super) fn name(self) -> &'static str {
        match self {
            Self::Search => "notes_search",
            Self::Read => "notes_read",
            Self::Write => "notes_write",
        }
    }
    pub(super) fn allowed(self, s: &FeatureSettings, p: &Policy) -> bool {
        let access = match self {
            Self::Search | Self::Read => s.notes != Access::Off,
            Self::Write => s.notes == Access::ReadWrite,
        };
        access && policy::decide(p, self.name(), None, false, false, &Value::Null) != Decision::Deny
    }
    pub(super) fn spec(self) -> ToolSpec {
        let (description, properties, required) = match self {
            Self::Search => (
                "Find notes across all projects and global notes. Empty query lists recent notes.",
                json!({"query":{"type":"string"},"offset":{"type":"integer","minimum":0},"limit":{"type":"integer","minimum":1,"maximum":50}}),
                json!([]),
            ),
            Self::Read => ("Read one note and its revision.", json!({"id":{"type":"string"}}), json!(["id"])),
            Self::Write => (
                "Create a note in this chat’s project by default, or supply project_id (null for global). Replace any note with id and revision, preserving its location. Markdown up to 32768 bytes.",
                json!({"project_id":{"type":["string","null"]},"id":{"type":"string"},"revision":{"type":"integer"},"title":{"type":"string","maxLength":160},"content":{"type":"string"}}),
                json!(["title", "content"]),
            ),
        };
        ToolSpec {
            kind: "function",
            function: FunctionSpec {
                name: self.name().into(),
                description: description.into(),
                parameters: json!({"type":"object","properties":properties,"required":required,"additionalProperties":false}),
            },
        }
    }
}
pub fn instructions(names: &[Tool]) -> String {
    if names.is_empty() {
        return String::new();
    }
    let mut out = include_str!("instructions.md").to_string();
    if names.contains(&Tool::Search) {
        out.push_str("Search for relevant existing notes when needed.\n");
    }
    if names.contains(&Tool::Read) {
        out.push_str("Read relevant notes before relying on them.\n");
    }
    if names.contains(&Tool::Write) {
        out.push_str("Save durable decisions and preferences, especially when asked. Prefer updating existing notes to duplicates. Never store secrets, temporary progress or copies of project instructions or skills.\n");
    }
    out
}
pub(super) async fn call(tool: Tool, turn: &Turn<'_>, args: &Value) -> Result<String> {
    let mut notes = Notes { db: &turn.store.db, project: turn.project.map(|p| p.id) };
    Ok(match tool {
        Tool::Search => {
            serde_json::to_string(&notes.search_all(serde_json::from_value(args.clone())?).await?)?
        }
        Tool::Read => serde_json::to_string(
            &notes.read_any(serde_json::from_value(args["id"].clone())?).await?.context("note not found")?,
        )?,
        Tool::Write => {
            let mut fields = args.clone();
            let target = fields.as_object_mut().context("expected note arguments")?.remove("project_id");
            let input: unum_proto::features::WriteNote = serde_json::from_value(fields)?;
            if let Some(id) = input.id {
                notes.project = notes.read_any(id).await?.context("note not found")?.project_id;
                if let Some(target) = target {
                    anyhow::ensure!(target == json!(notes.project), "cannot move an existing note");
                }
            } else if let Some(target) = target {
                notes.project = serde_json::from_value(target)?;
                if let Some(id) = notes.project {
                    turn.server.projects.get(id).await?.context("unknown project")?;
                }
            }
            let n = notes.write(input).await?.context("note unavailable or changed; read again")?;
            json!({"id":n.id,"revision":n.revision}).to_string()
        }
    })
}
