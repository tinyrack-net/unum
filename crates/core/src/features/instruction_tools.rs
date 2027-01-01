//! Agent access to agent settings and the user's custom instructions.
//!
//! Any agent may edit any text whose own switch allows it. A turn keeps the instructions it
//! started with, so an edit never changes the system prompt (and its cached
//! prefix) mid-turn; it applies from the next user message.
use crate::{
    agent::Turn,
    llm::{FunctionSpec, ToolSpec},
    policy::{self, Decision},
    store::{instructions_revision, named_agent},
};
use anyhow::{Context, Result, bail, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use unum_proto::{
    agents::{AgentProfile, AgentProfiles},
    instructions::{EditInstructions, InstructionScope, Instructions},
};
use uuid::Uuid;

#[derive(Clone, Copy, PartialEq)]
pub(super) enum Tool {
    Read,
    Write,
}
pub(super) const REGISTRY: [Tool; 2] = [Tool::Read, Tool::Write];

impl Tool {
    pub(super) fn name(self) -> &'static str {
        match self {
            Self::Read => "agent_read",
            Self::Write => "instructions_write",
        }
    }
    pub(super) fn allowed(self, a: &super::Access<'_>) -> bool {
        !a.unattended && policy::decide(a.policy, self.name(), None, false, &Value::Null) != Decision::Deny
    }
    pub(super) fn spec(self) -> ToolSpec {
        let (description, parameters) = match self {
            Self::Read => (
                "Read agent settings. Without arguments: the global instructions and every agent's role, model and instruction source, with the current agent marked. With agent (a name): the instructions that agent follows, the instructions_write scope that edits them, and its permission overrides (permission_limits; omitted rules inherit).",
                json!({"type":"object","properties":{"agent":{"type":"string"}},"additionalProperties":false}),
            ),
            Self::Write => (
                "Edit custom instructions. scope global: the text shared by every agent whose instruction source is global. scope agent: the own text of a named agent, current or not, whose instruction source is own. Only the user can change an agent's source, in Settings. Only texts agent_read reports as editable can change. Pass the text's revision from agent_read and either content (replace all) or old and new (replace one exact, unique passage). Up to 16000 characters. Applies from the next user message.",
                json!({"type":"object","properties":{
                    "scope":{"type":"string","enum":["global","agent"]},
                    "agent":{"type":"string","description":"Agent name; required for scope agent"},
                    "revision":{"type":"string"},
                    "content":{"type":"string"},
                    "old":{"type":"string","minLength":1},
                    "new":{"type":"string"}
                },"required":["scope","revision"],"additionalProperties":false}),
            ),
        };
        ToolSpec {
            kind: "function",
            function: FunctionSpec { name: self.name().into(), description: description.into(), parameters },
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReadAgent {
    #[serde(default)]
    agent: Option<String>,
}

fn text(value: &Instructions) -> Value {
    json!({
        "enabled": value.enabled,
        "content": value.content,
        "editable": value.agent_edit,
        "revision": instructions_revision(&value.content),
    })
}

fn summary(profiles: &AgentProfiles, agent: &AgentProfile, current: Uuid) -> Value {
    json!({
        "name": agent.name,
        "role": agent.description,
        "current": agent.id == current,
        "default": agent.id == profiles.default_id,
        "model": agent.model.as_ref().map_or("system default", |m| m.model.as_str()),
        "accepts_delegation": agent.allow_subagent,
        "instruction_source": if agent.inherits() { "global" } else { "own" },
    })
}

fn describe(profiles: &AgentProfiles, current: Uuid, name: Option<&str>) -> Result<Value> {
    let Some(name) = name else {
        let agents: Vec<_> = profiles.agents.iter().map(|a| summary(profiles, a, current)).collect();
        let global = profiles.global_instructions.clone().unwrap_or_default();
        return Ok(json!({"global_instructions": text(&global), "agents": agents}));
    };
    let agent = named_agent(profiles, name)?;
    let mut value = summary(profiles, agent, current);
    // Only the text in effect: an unused own text would look like the one to edit.
    value["instructions"] = text(&profiles.instructions(agent));
    value["instructions"]["edit_scope"] = json!(if agent.inherits() { "global" } else { "agent" });
    value["permission_limits"] = json!(agent.permissions);
    Ok(value)
}

fn target(input: &EditInstructions) -> Result<Option<&str>> {
    match (input.scope, input.agent.as_deref()) {
        (InstructionScope::Global, None) => Ok(None),
        (InstructionScope::Agent, Some(name)) => Ok(Some(name)),
        (InstructionScope::Global, Some(_)) => bail!("agent applies only to scope agent"),
        (InstructionScope::Agent, None) => bail!("scope agent needs the agent's name"),
    }
}

pub(super) async fn call(tool: Tool, turn: &Turn<'_>, args: &Value) -> Result<String> {
    Ok(match tool {
        Tool::Read => {
            let input: ReadAgent = serde_json::from_value(args.clone()).context("invalid arguments")?;
            let profiles = turn.store.agent_profiles().await?;
            describe(&profiles, turn.agent_id, input.agent.as_deref())?.to_string()
        }
        Tool::Write => {
            let input: EditInstructions =
                serde_json::from_value(args.clone()).context("invalid arguments")?;
            let saved = turn
                .store
                .edit_agent_instructions(target(&input)?, &input.revision, |value| {
                    apply(&mut value.content, &input)
                })
                .await?;
            json!({
                "scope": input.scope,
                "agent": input.agent,
                "enabled": saved.enabled,
                "revision": instructions_revision(&saved.content),
                "status": "Saved. Applies from the next user message; this turn keeps the previous instructions."
            })
            .to_string()
        }
    })
}

fn apply(content: &mut String, input: &EditInstructions) -> Result<()> {
    match (&input.content, &input.old, &input.new) {
        (Some(all), None, None) => *content = all.clone(),
        (None, Some(old), Some(new)) => {
            ensure!(!old.is_empty(), "old must not be empty");
            match content.matches(old.as_str()).count() {
                0 => bail!("old text not found; call agent_read again"),
                1 => *content = content.replacen(old.as_str(), new, 1),
                _ => bail!("old text is not unique; include more surrounding text"),
            }
        }
        _ => bail!("supply either content, or both old and new"),
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn edit(content: Option<&str>, old: Option<&str>, new: Option<&str>) -> EditInstructions {
        EditInstructions {
            scope: InstructionScope::Agent,
            agent: None,
            revision: String::new(),
            content: content.map(Into::into),
            old: old.map(Into::into),
            new: new.map(Into::into),
        }
    }

    #[test]
    fn edits_replace_all_or_one_unique_passage() {
        let mut text = "Be brief.\nUse Korean.".to_owned();
        apply(&mut text, &edit(None, Some("Korean"), Some("English"))).unwrap();
        assert_eq!(text, "Be brief.\nUse English.");
        assert!(apply(&mut text, &edit(None, Some("missing"), Some("x"))).is_err());
        let mut twice = "a a".to_owned();
        assert!(apply(&mut twice, &edit(None, Some("a"), Some("b"))).is_err());
        assert_eq!(twice, "a a");
        assert!(apply(&mut text, &edit(Some("x"), Some("a"), Some("b"))).is_err());
        assert!(apply(&mut text, &edit(None, Some("Be"), None)).is_err());
        apply(&mut text, &edit(Some("한글 日本語"), None, None)).unwrap();
        assert_eq!(text, "한글 日本語");
    }

    #[test]
    fn a_target_is_the_global_text_or_one_named_agent() {
        let mut input = edit(Some("x"), None, None);
        assert!(target(&input).is_err());
        input.agent = Some("Reviewer".into());
        assert_eq!(target(&input).unwrap(), Some("Reviewer"));
        input.scope = InstructionScope::Global;
        assert!(target(&input).is_err());
        input.agent = None;
        assert_eq!(target(&input).unwrap(), None);
    }

    #[tokio::test]
    async fn reading_shows_the_current_agent_and_each_source() -> Result<()> {
        let store = crate::store::Store::new(crate::db::Db::connect(&unum_test_db::fresh().await?).await?);
        let mut profiles = store.agent_profiles().await?;
        let mut other = profiles.agents[0].clone();
        other.id = Uuid::new_v4();
        other.name = "Reviewer".into();
        other.instructions = "Be strict.".into();
        other.inherit_instructions = Some(false);
        other.permissions.insert("env_exec".into(), Decision::Deny);
        profiles.agents.push(other.clone());
        let all = describe(&profiles, other.id, None)?;
        assert_eq!(all["global_instructions"]["revision"], instructions_revision(""));
        assert_eq!(all["agents"][0]["instruction_source"], "global");
        assert_eq!(all["agents"][1]["instruction_source"], "own");
        assert_eq!(
            (&all["agents"][0]["current"], &all["agents"][1]["current"]),
            (&json!(false), &json!(true))
        );
        assert!(!all.to_string().contains("Be strict."));
        let one = describe(&profiles, other.id, Some("reviewer"))?;
        assert_eq!(one["instructions"]["content"], "Be strict.");
        assert_eq!(one["instructions"]["edit_scope"], "agent");
        assert_eq!(one["permission_limits"], json!({"env_exec":"deny"}));
        assert!(describe(&profiles, other.id, Some("missing")).is_err());
        profiles.agents[1].inherit_instructions = Some(true);
        profiles.global_instructions.as_mut().unwrap().content = "Shared.".into();
        let one = describe(&profiles, other.id, Some("reviewer"))?;
        assert_eq!(one["instructions"]["content"], "Shared.");
        assert_eq!(one["instructions"]["edit_scope"], "global");
        assert!(!one.to_string().contains("Be strict."));
        Ok(())
    }
}
