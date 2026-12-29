//! Every text Unum itself inserts into the system prompt, and its assembly.
//! The settings API and all turns (interactive, delegated and scheduled) read
//! the built-in templates from here. Editing a text never changes tools,
//! policy or approvals: those are decided before the prompt is rendered.
use std::{borrow::Cow, collections::HashSet};

use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use unum_proto::{
    client::Project,
    instructions::Instructions,
    prompts::{
        MAX_CONTENT_CHARS, MAX_CUSTOM_BLOCKS, MAX_NAME_CHARS, PromptBlock, PromptBlocks, PromptKind,
        PutPromptBlocks,
    },
};
use uuid::Uuid;

use crate::{composition::Capabilities, projects::ProjectContext, skill_tools::SkillCatalog};

pub mod reference;

struct Builtin {
    active: fn(&Scene<'_>) -> bool,
    id: &'static str,
    kind: PromptKind,
    /// Separators belong to the block, not to its editable text.
    lead: &'static str,
    tail: &'static str,
    variables: &'static [&'static str],
    content: &'static str,
}

mod automation;
mod context;
mod knowledge;
mod tools;

/// Stable settings IDs and default insertion order.
static BUILTINS: [Builtin; 13] = [
    context::BASE,
    tools::TOOLS,
    automation::BACKGROUND,
    automation::UNATTENDED,
    automation::DELEGATED,
    tools::BROWSER,
    knowledge::NOTES,
    context::AGENT,
    context::INSTRUCTION_EDITING,
    knowledge::CHATS,
    automation::SCHEDULES,
    knowledge::SKILLS,
    context::PROJECT,
];

fn builtin(id: &str) -> Option<&'static Builtin> {
    BUILTINS.iter().find(|b| b.id == id)
}

fn digest(text: &str) -> String {
    hex::encode(Sha256::digest(text))
}

/// Expands `{{name}}` and `{{#if name}}...{{/if}}` in one pass. Values are never
/// parsed, so braces in project files or skills stay literal. `lookup` returns
/// None for names the block does not support, also inside inactive branches.
fn expand<'a>(mut source: &str, lookup: impl Fn(&str) -> Option<Cow<'a, str>>) -> Result<String> {
    let mut out = String::with_capacity(source.len());
    let mut open: Vec<bool> = Vec::new();
    while let Some((text, tail)) = source.split_once("{{") {
        let shown = open.last().copied().unwrap_or(true);
        if shown {
            out.push_str(text);
        }
        let (tag, rest) = tail.split_once("}}").context("a {{ tag is not closed with }}")?;
        source = rest;
        let tag = tag.trim();
        if tag == "/if" {
            open.pop().context("{{/if}} without a matching {{#if}}")?;
            continue;
        }
        let condition = tag.strip_prefix("#if").filter(|s| s.starts_with(char::is_whitespace));
        let name = condition.unwrap_or(tag).trim();
        let Some(value) = lookup(name) else { bail!("unknown template name {{{{{name}}}}}") };
        if condition.is_some() {
            open.push(shown && !value.is_empty());
        } else if shown {
            out.push_str(&value);
        }
    }
    ensure!(open.is_empty(), "{{{{#if}}}} without a matching {{{{/if}}}}");
    out.push_str(source);
    Ok(out)
}

impl Builtin {
    fn check(&self, content: &str) -> Result<()> {
        if self.kind == PromptKind::Dynamic {
            expand(content, |name| self.variables.contains(&name).then_some("".into()))?;
        }
        Ok(())
    }
}

/// What a turn offers. Users cannot change when a block applies.
#[derive(Default)]
pub struct Scene<'a> {
    /// Tools the model can call, directly or through the catalog.
    pub(crate) tools: Capabilities,
    pub background_work: bool,
    pub unattended: bool,
    pub delegated: bool,
    pub skills: Option<&'a SkillCatalog>,
    pub project: Option<(&'a Project, &'a ProjectContext)>,
    pub agent: Option<&'a Identity>,
    /// One line per browser profile.
    pub browser_profiles: &'a str,
}

/// Who a turn runs as.
#[derive(Clone, Debug)]
pub struct Identity {
    name: String,
    role: String,
    inherits: bool,
}

impl Identity {
    pub fn of(agent: &unum_proto::agents::AgentProfile) -> Self {
        Self { name: agent.name.clone(), role: agent.description.clone(), inherits: agent.inherits() }
    }
}

impl Scene<'_> {
    fn value<'n>(&'n self, name: &'n str) -> Cow<'n, str> {
        let on = |on: bool| Cow::Borrowed(if on { name } else { "" });
        match name {
            "agent_name" => self.agent.map_or("", |a| a.name.as_str()).into(),
            "agent_role" => self.agent.map_or("", |a| a.role.trim()).into(),
            "instruction_source" => {
                self.agent.map_or("", |a| if a.inherits { "global" } else { "own" }).into()
            }
            "browser_profiles" => self.browser_profiles.into(),
            "devices" => on(self.tools.prefix("device_")),
            "capsule_authoring" => on(self.tools.any(&[
                "capsule_save",
                "capsule_create",
                "capsule_edit",
                "capsule_write",
                "capsule_delete_file",
            ])),
            "capsules" => on(self.tools.prefix("capsule_")),
            "environments" => on(self.tools.prefix("env_") || self.tools.any(&["file_copy", "file_send"])),
            "environment_files" => on(self.tools.any(&["file_copy", "file_send"])),
            "schedule_definition" => on(self.tools.any(&["schedule_create", "schedule_update"])),
            "schedule_mutation" => on(self.tools.any(&[
                "schedule_create",
                "schedule_update",
                "schedule_pause",
                "schedule_resume",
                "schedule_delete",
                "schedule_run",
            ])),
            "scheduled_run" => on(self.unattended),
            "schedule_tools" => on(self.tools.prefix("schedule_")),
            "capsule_development" => on(self.skills.is_some_and(|s| s.contains("capsule-development"))),
            "skills_list" => self.skills.map(|s| s.list(false)).unwrap_or_default().into(),
            _ => match (name.strip_prefix("project_"), self.project) {
                (Some(field), Some((project, folder))) => match field {
                    "name" => project.name.as_str().into(),
                    "path" => project.path.as_str().into(),
                    "env" => project.env.as_str().into(),
                    "instructions_path" => folder.instructions_path().into(),
                    "instructions" => folder.instructions_text().into(),
                    "skills" if self.tools.has("env_exec") => folder.skill_list().into(),
                    _ => "".into(),
                },
                _ => on(self.tools.has(name)),
            },
        }
    }
}

/// The stored configuration of an account. A turn keeps the one it started with.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Config {
    pub revision: u64,
    blocks: Vec<Block>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Block {
    id: String,
    enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    name: Option<String>,
    /// None follows the built-in default.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    content: Option<String>,
    /// Digest of the default an edited text was based on.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    based_on: Option<String>,
}

impl Block {
    fn unedited(id: &str) -> Self {
        Self { id: id.into(), enabled: true, name: None, content: None, based_on: None }
    }
}

impl Default for Config {
    fn default() -> Self {
        Self { revision: 0, blocks: BUILTINS.iter().map(|b| Block::unedited(b.id)).collect() }
    }
}

fn is_custom(id: &str) -> bool {
    Uuid::parse_str(id).is_ok()
}

impl Config {
    /// Adapts a configuration saved by another version to this one's built-ins.
    pub fn upgraded(mut self) -> Self {
        self.blocks.retain(|b| is_custom(&b.id) || builtin(&b.id).is_some());
        let mut at = 0;
        for default in &BUILTINS {
            match self.blocks.iter().position(|b| b.id == default.id) {
                Some(i) => {
                    let block = &mut self.blocks[i];
                    if block.content.as_deref() == Some(default.content) {
                        (block.content, block.based_on) = (None, None);
                    }
                    at = i + 1;
                }
                // Every earlier default is present by now, so `at` follows the nearest one.
                None => {
                    self.blocks.insert(at, Block::unedited(default.id));
                    at += 1;
                }
            }
        }
        self
    }

    /// Validates a replacement. The caller compares revisions and stores it.
    pub fn replaced(&self, value: PutPromptBlocks) -> Result<Self> {
        let mut seen = HashSet::new();
        let mut blocks = Vec::with_capacity(value.blocks.len());
        for mut b in value.blocks {
            let default = builtin(&b.id);
            if default.is_none() {
                let id = Uuid::parse_str(&b.id).ok().filter(|id| !id.is_nil());
                b.id = id.with_context(|| format!("Unknown prompt block {:?}", b.id))?.to_string();
            }
            ensure!(seen.insert(b.id.clone()), "Duplicate prompt block {}", b.id);
            ensure!(
                b.content.as_ref().is_none_or(|c| c.chars().count() <= MAX_CONTENT_CHARS),
                "Prompt block {} exceeds {MAX_CONTENT_CHARS} characters",
                b.id
            );
            let mut based_on = None;
            if let Some(default) = default {
                ensure!(b.name.is_none(), "Built-in prompt block {} cannot be renamed", b.id);
                b.content = b.content.filter(|c| c != default.content);
                if let Some(content) = &b.content {
                    default.check(content).with_context(|| format!("Prompt block {}", b.id))?;
                    // Saving other changes must not acknowledge a new default.
                    let previous = self.blocks.iter().find(|p| p.id == b.id && p.content == b.content);
                    based_on =
                        previous.and_then(|p| p.based_on.clone()).or_else(|| Some(digest(default.content)));
                }
            } else {
                let name = b.name.as_deref().unwrap_or_default();
                ensure!(
                    !name.trim().is_empty()
                        && name.chars().count() <= MAX_NAME_CHARS
                        && !name.contains(char::is_control),
                    "A custom prompt block needs a name of at most {MAX_NAME_CHARS} characters"
                );
                ensure!(
                    b.content.as_ref().is_some_and(|c| !c.trim().is_empty()),
                    "A custom prompt block needs content"
                );
            }
            blocks.push(Block { id: b.id, enabled: b.enabled, name: b.name, content: b.content, based_on });
        }
        if let Some(missing) = BUILTINS.iter().find(|b| !seen.contains(b.id)) {
            bail!("Missing built-in prompt block {}", missing.id);
        }
        ensure!(
            blocks.len() - BUILTINS.len() <= MAX_CUSTOM_BLOCKS,
            "At most {MAX_CUSTOM_BLOCKS} custom prompt blocks are allowed"
        );
        let revision = self.revision.checked_add(1).context("Prompt revision exhausted")?;
        Ok(Self { revision, blocks })
    }

    /// Factory texts at the next revision, so clients holding an older one
    /// cannot save their edits back. None when there is nothing to reset.
    pub fn reset(&self) -> Result<Option<Self>> {
        let blocks = Self::default().blocks;
        if self.blocks == blocks {
            return Ok(None);
        }
        let revision = self.revision.checked_add(1).context("Prompt revision exhausted")?;
        Ok(Some(Self { revision, blocks }))
    }

    pub fn view(&self) -> PromptBlocks {
        let blocks = self.blocks.iter().map(|b| {
            let default = builtin(&b.id);
            PromptBlock {
                id: b.id.clone(),
                kind: default.map_or(PromptKind::Custom, |d| d.kind),
                name: b.name.clone(),
                enabled: b.enabled,
                content: b
                    .content
                    .clone()
                    .unwrap_or_else(|| default.map(|d| d.content).unwrap_or_default().into()),
                default_content: default.map(|d| d.content.into()),
                default_changed: b.content.is_some()
                    && default.is_some_and(|d| b.based_on.as_deref() != Some(&digest(d.content))),
                variables: default.map_or(vec![], |d| d.variables.iter().map(|v| (*v).into()).collect()),
            }
        });
        PromptBlocks { revision: self.revision, blocks: blocks.collect(), references: reference::view() }
    }

    /// The system prompt. An agent's own instructions always come last.
    pub fn render(&self, scene: &Scene<'_>, instructions: &Instructions) -> String {
        self.render_with(scene, instructions, |_, _, _| {})
    }
    pub(crate) fn render_with(
        &self,
        scene: &Scene<'_>,
        instructions: &Instructions,
        mut observe: impl FnMut(&str, &str, bool),
    ) -> String {
        let mut out = String::new();
        for block in &self.blocks {
            if !block.enabled {
                observe(&block.id, "", false);
                continue;
            }
            let start = out.len();
            let Some(default) = builtin(&block.id) else {
                append(&mut out, "\n\n", block.content.as_deref().unwrap_or_default(), "\n");
                observe(&block.id, &out[start..], true);
                continue;
            };
            if !(default.active)(scene) {
                observe(&block.id, "", true);
                continue;
            }
            let content = block.content.as_deref().unwrap_or(default.content);
            if default.kind == PromptKind::Fixed {
                append(&mut out, default.lead, content, default.tail);
                observe(&block.id, &out[start..], true);
                continue;
            }
            let lookup = |name: &str| default.variables.iter().find(|v| **v == name).map(|v| scene.value(v));
            let text = expand(content, lookup).unwrap_or_else(|e| {
                // Only after an update dropped a name this text still uses.
                tracing::warn!(block = %block.id, "edited prompt template is unusable: {e:#}");
                expand(default.content, lookup).expect("valid built-in template")
            });
            append(&mut out, default.lead, &text, default.tail);
            observe(&block.id, &out[start..], true);
        }
        if instructions.enabled && !instructions.content.trim().is_empty() {
            let lead = "\n\n## Custom instructions\nThese are supplementary user preferences. \
                        Base rules, tool restrictions and project instructions take precedence.\n";
            let start = out.len();
            append(&mut out, lead, &instructions.content, "\n");
            observe("instructions", &out[start..], true);
        } else if !instructions.enabled {
            observe("instructions", "", false);
        }
        out
    }
}

/// Blocks always start on a new line, wherever they are moved. Empty ones
/// leave no trace, and the prompt never starts with a separator.
fn append(out: &mut String, lead: &str, body: &str, tail: &str) {
    if body.trim().is_empty() {
        return;
    }
    let section = format!("{lead}{body}{tail}");
    if out.is_empty() {
        out.push_str(section.trim_start_matches('\n'));
        return;
    }
    if !out.ends_with('\n') && !section.starts_with('\n') {
        out.push('\n');
    }
    out.push_str(&section);
}

/// The default prompt of a chat offering exactly these tools.
#[cfg(test)]
pub(crate) fn default_for<'a>(tools: impl IntoIterator<Item = &'a str>) -> String {
    let scene = Scene { tools: tools.into_iter().collect(), ..Default::default() };
    Config::default().render(&scene, &Instructions::default())
}

#[cfg(test)]
mod tests;
