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
                "Find global and current project notes. Empty query lists recent notes.",
                json!({"query":{"type":"string"},"offset":{"type":"integer","minimum":0},"limit":{"type":"integer","minimum":1,"maximum":50}}),
                json!([]),
            ),
            Self::Read => ("Read one note and its revision.", json!({"id":{"type":"string"}}), json!(["id"])),
            Self::Write => (
                "Create a note, or replace it with both id and revision. Markdown up to 32768 bytes.",
                json!({"id":{"type":"string"},"revision":{"type":"integer"},"title":{"type":"string","maxLength":160},"content":{"type":"string"}}),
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
        out.push_str("In project chats save only to the current project. Save durable decisions and preferences, especially when asked. Prefer updating existing notes to duplicates. Never store secrets, temporary progress or copies of project instructions or skills.\n");
    }
    out
}
pub(super) async fn call(tool: Tool, turn: &Turn<'_>, args: &Value) -> Result<String> {
    let notes = Notes { db: &turn.store.db, project: turn.project.map(|p| p.id) };
    Ok(match tool {
        Tool::Search => serde_json::to_string(&notes.search(serde_json::from_value(args.clone())?).await?)?,
        Tool::Read => serde_json::to_string(
            &notes.read(serde_json::from_value(args["id"].clone())?).await?.context("note not found")?,
        )?,
        Tool::Write => {
            let n = notes
                .write(serde_json::from_value(args.clone())?)
                .await?
                .context("note unavailable or changed; read again")?;
            json!({"id":n.id,"revision":n.revision}).to_string()
        }
    })
}
