//! Skills contain knowledge, not executable programs.
pub(crate) mod builtins;

use crate::{
    composition::Capabilities,
    llm::{FunctionSpec, ToolSpec},
    policy::{self, Decision, Policy},
    skills::{Skills, normalize_path, to_skill_md},
};
use anyhow::{Context, Result, bail, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use unum_proto::skills::{PutSkill, SkillAccess, SkillFile, SkillSource, SkillSummary};

// Only direct model reads have activation semantics. Keep raw reads for code and references.
const LOADED: &str = "Skill loaded into active context:\n";

fn main_document(args: &Value) -> bool {
    args["file"].as_str().is_none_or(|path| normalize_path(path).is_ok_and(|p| p == "SKILL.md"))
}

pub(crate) fn model_read(args: &Value, output: String, unchanged: bool) -> String {
    if !main_document(args) {
        return output;
    }
    if unchanged {
        return format!(
            "Skill {} is already loaded and unchanged. Its instructions remain in context.",
            args["name"]
        );
    }
    format!("{LOADED}{output}")
}

// Use the actual model history, not the UI transcript or a session-wide cache.
// Rendered SKILL.md includes the name, revision, capability projection and file list.
// Reference documents are literal file reads, not activations.
pub(crate) fn already_loaded(history: &[crate::llm::Message], args: &Value, output: &str) -> bool {
    if !main_document(args) {
        return false;
    }
    let mut calls = &[][..];
    for message in history {
        if message.role != "tool" {
            calls = message.tool_calls.as_slice();
        } else if message.content.as_deref().is_some_and(|text| {
            // Accept existing histories without rewriting any cached prefix.
            text == output || text.strip_prefix(LOADED) == Some(output)
        }) && calls.iter().any(|call| {
            call.function.name == "skill_read" && message.tool_call_id.as_deref() == Some(call.id.as_str())
        }) {
            return true;
        }
    }
    false
}

const READ: &[&str] = &["skill_list", "skill_tree", "skill_read"];
const WRITE: &[&str] = &["skill_write", "skill_edit", "skill_move", "skill_delete"];
pub fn is_skill_tool(name: &str) -> bool {
    READ.contains(&name) || WRITE.contains(&name)
}

/// Resource rules are access levels, independent of approval mode and tool rules.
#[derive(Clone, Copy)]
pub struct Permissions<'a> {
    policy: &'a Policy,
    caps: Option<&'a Capabilities>,
    fallback: SkillAccess,
}

const USER: &str = "skill:user:*";
const SYSTEM: &str = "skill:system:*";
const PROJECT: &str = "skill:project:*";

impl<'a> Permissions<'a> {
    pub fn new(policy: &'a Policy, fallback: SkillAccess) -> Self {
        Self { policy, fallback, caps: None }
    }

    pub(crate) fn with_capabilities(mut self, caps: &'a Capabilities) -> Self {
        self.caps = Some(caps);
        self
    }

    fn access(self, group: &str, id: Option<uuid::Uuid>) -> Option<SkillAccess> {
        let key = id.map(|id| format!("skill:{id}"));
        let fallback = match self.fallback {
            SkillAccess::Read => Decision::Ask,
            SkillAccess::ReadWrite => Decision::Auto,
        };
        match policy::skill_decision(self.policy, group, key.as_deref(), fallback) {
            Decision::Deny => None,
            Decision::Ask => Some(SkillAccess::Read),
            Decision::Auto => Some(SkillAccess::ReadWrite),
        }
    }

    pub fn project(self) -> bool {
        self.access(PROJECT, None).is_some()
    }

    pub fn allowed(self, skill: &SkillSummary) -> Option<SkillAccess> {
        if !skill.enabled {
            return None;
        }
        match skill.source {
            SkillSource::System => self.access(SYSTEM, Some(skill.id)).map(|_| SkillAccess::Read),
            SkillSource::Agent | SkillSource::User => self.access(USER, Some(skill.id)),
        }
    }

    pub async fn catalog(self, skills: &Skills) -> Result<SkillCatalog> {
        let entries =
            skills.summaries().await?.into_iter().filter_map(|s| self.allowed(&s).map(|a| (s, a))).collect();
        let mut catalog = SkillCatalog {
            entries,
            create: self.access(USER, None) == Some(SkillAccess::ReadWrite),
            hints: builtins::HINTS.to_vec(),
        };
        if let Some(caps) = self.caps {
            catalog.compose(caps);
        }
        Ok(catalog)
    }
}

/// The skill tools for a given access; `(true, true, true)` is all of them.
pub(crate) fn specs(read: bool, create: bool, update: bool) -> Vec<ToolSpec> {
    let mut tools = Vec::new();
    let mut add = |name: &str, description: &str, fields: &[&str], required: &[&str]| {
        let mut properties = json!({});
        for field in fields {
            properties[*field] = json!({"type":"string"});
        }
        tools.push(ToolSpec{kind:"function",function:FunctionSpec { name:name.into(),description:description.into(),parameters:json!({"type":"object","properties":properties,"required":required,"additionalProperties":false})}});
    };
    if read {
        add("skill_list", "List enabled skills and current revisions.", &[], &[]);
        add("skill_tree", "List relative paths and revision without reading contents.", &["name"], &["name"]);
        add(
            "skill_read",
            "Load SKILL.md or read one relative file. Loaded skills remain available across turns while in context. Repeating an unchanged SKILL.md read returns status only, not the body.",
            &["name", "file"],
            &["name"],
        );
    }
    if create || update {
        add(
            "skill_write",
            match (create, update) {
                (true, true) => {
                    "Create with name, description and Markdown body. To update, include current revision and body or description, or file + content for one supporting text document. Other files are preserved."
                }
                (true, false) => "Create with name, description and Markdown body.",
                _ => {
                    "Update a writable skill with current revision and body or description, or file + content for one supporting text document."
                }
            },
            &["name", "revision", "description", "body", "file", "content"],
            &["name"],
        );
    }
    if update {
        add(
            "skill_edit",
            "Replace exactly one occurrence in the Markdown body or a supporting file.",
            &["name", "revision", "file", "old_text", "new_text"],
            &["name", "revision", "old_text", "new_text"],
        );
        add(
            "skill_move",
            "Move one supporting document to a new relative path.",
            &["name", "revision", "file", "to"],
            &["name", "revision", "file", "to"],
        );
        add(
            "skill_delete",
            "Delete one supporting file, or the whole skill if file is omitted. Only on explicit request.",
            &["name", "revision", "file"],
            &["name", "revision"],
        );
    }
    tools
}

pub struct SkillCatalog {
    entries: Vec<(SkillSummary, SkillAccess)>,
    create: bool,
    hints: Vec<(&'static str, &'static str)>,
}

impl SkillCatalog {
    pub(crate) fn restrict_prompt_to(&self, initial: &Self) -> Self {
        let entries = self
            .entries
            .iter()
            .filter(|(s, _)| {
                initial.entries.iter().any(|(old, _)| old.id == s.id && old.revision == s.revision)
            })
            .cloned()
            .collect();
        Self { entries, create: self.create, hints: self.hints.clone() }
    }

    pub fn readable(&self) -> bool {
        !self.entries.is_empty()
    }

    pub fn contains(&self, name: &str) -> bool {
        self.summaries().any(|s| s.name == name)
    }

    /// Narrow an already authorized catalog for this turn. Never grants access.
    pub(crate) fn compose(&mut self, caps: &Capabilities) {
        self.hints.retain(|(tool, _)| caps.has("skill_read") && caps.has(tool));
        self.entries.retain_mut(|(summary, _)| builtins::compose(summary, caps));
    }

    pub fn add_hints(&self, runtime: &mut [ToolSpec]) {
        for spec in runtime {
            let name = spec.function.name.as_str();
            if let Some((_, skill)) =
                self.hints.iter().find(|(tool, skill)| *tool == name && self.contains(skill))
            {
                spec.function.description.push_str(&format!(" Reference: {skill} skill."));
            }
        }
    }

    pub fn summaries(&self) -> impl Iterator<Item = &SkillSummary> {
        self.entries.iter().map(|(s, _)| s)
    }

    pub fn specs(&self) -> Vec<ToolSpec> {
        let update = self.entries.iter().any(|(_, a)| *a == SkillAccess::ReadWrite);
        specs(self.readable(), self.create, update)
    }

    /// One line per skill, for the system prompt and `skill_list`.
    pub fn list(&self, revisions: bool) -> String {
        let line = |(s, access): &(SkillSummary, SkillAccess)| {
            let revision = if revisions { format!(" [revision {}]", s.revision) } else { String::new() };
            format!("- {}: {} [{access:?}]{revision}", s.name, s.description)
        };
        self.entries.iter().map(line).collect::<Vec<_>>().join("\n")
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Args {
    name: String,
    revision: Option<String>,
    file: Option<String>,
    description: Option<String>,
    body: Option<String>,
    content: Option<String>,
    old_text: Option<String>,
    new_text: Option<String>,
    to: Option<String>,
}
fn edit(req: &mut PutSkill, tool: &str, path: Option<String>, a: Args) -> Result<()> {
    let main = path.as_deref().unwrap_or("SKILL.md") == "SKILL.md";
    let index = req.files.iter().position(|f| Some(&f.path) == path.as_ref());
    match tool {
        "skill_write" if main => {
            ensure!(
                a.content.is_none() && (a.body.is_some() || a.description.is_some()),
                "provide body or description"
            );
            if let Some(body) = a.body {
                req.body = body;
            }
            if let Some(desc) = a.description {
                req.description = desc;
            }
        }
        "skill_write" => {
            ensure!(a.body.is_none() && a.description.is_none(), "write one file at a time");
            let content = a.content.context("missing content")?;
            if let Some(i) = index {
                req.files[i].content = content;
            } else {
                req.files.push(SkillFile { path: path.context("missing path")?, content });
            }
        }
        "skill_edit" => {
            let target =
                if main { &mut req.body } else { &mut req.files[index.context("no such file")?].content };
            let old = a.old_text.context("missing old_text")?;
            ensure!(!old.is_empty() && target.matches(&old).count() == 1, "old_text must match exactly once");
            *target = target.replacen(&old, &a.new_text.context("missing new_text")?, 1);
        }
        "skill_move" => {
            req.files[index.context("no such supporting file")?].path = a.to.context("missing destination")?
        }
        "skill_delete" => {
            req.files.remove(index.context("no such supporting file")?);
        }
        _ => bail!("unknown operation"),
    }
    Ok(())
}

impl Permissions<'_> {
    pub async fn call(self, skills: &Skills, tool: &str, args: &Value) -> Result<String> {
        if tool == "skill_list" {
            let catalog = self.catalog(skills).await?;
            ensure!(catalog.readable(), "skills unavailable");
            return Ok(format!("\n\nEnabled skills:\n{}\n", catalog.list(true)));
        }
        let mut a: Args = serde_json::from_value(args.clone())?;
        let path = a.file.take().as_deref().map(normalize_path).transpose()?;
        let mut existing = skills.by_name(&a.name).await?;
        if let Some(s) = &mut existing {
            let access = self.allowed(&s.summary).context("skill unavailable")?;
            let projection = self.caps.filter(|_| s.summary.source == SkillSource::System);
            if let Some(caps) = projection {
                ensure!(builtins::compose(&mut s.summary, caps), "skill unavailable");
            }
            let tree =
                || format!("revision: {}\nSKILL.md\n{}", s.summary.revision, s.summary.files.join("\n"));
            if tool == "skill_tree" {
                return Ok(tree());
            }
            if tool == "skill_read" {
                let render = |source: &str| match projection {
                    Some(caps) => builtins::render(source, caps),
                    None => source.to_owned(),
                };
                return Ok(match path.as_deref() {
                    None | Some("SKILL.md") => format!("{}\nFiles and {}", render(&to_skill_md(s)), tree()),
                    Some(p) => {
                        ensure!(s.summary.files.iter().any(|name| name == p), "no such file");
                        let file = s.files.iter().find(|f| f.path == p).context("no such file")?;
                        format!("revision: {}\n{}", s.summary.revision, render(&file.content))
                    }
                });
            }
            ensure!(access == SkillAccess::ReadWrite, "read-only skill");
            ensure!(a.revision.as_ref() == Some(&s.summary.revision), "revision mismatch; read again");
        } else {
            ensure!(
                tool == "skill_write" && a.revision.is_none() && a.body.is_some() && path.is_none(),
                "no such skill; create with description and body"
            );
            ensure!(self.access(USER, None) == Some(SkillAccess::ReadWrite), "skill creation unavailable");
        }
        let id = existing.as_ref().map(|s| s.summary.id);
        if tool == "skill_delete" && path.is_none() {
            ensure!(
                skills.delete(id.context("missing skill")?, a.revision.as_deref()).await?,
                "changed or read-only skill"
            );
            return Ok(format!("Deleted skill {}", a.name));
        }
        let mut req = PutSkill {
            name: a.name.clone(),
            revision: a.revision.take(),
            enabled: true,
            metadata: None,
            description: String::new(),
            body: String::new(),
            files: vec![],
            directories: None,
        };
        if let Some(s) = existing {
            req.description = s.summary.description;
            req.body = s.body;
            req.files = s.files;
        }
        edit(&mut req, tool, path, a)?;
        let saved = skills.put(id, req, SkillSource::Agent).await?;
        Ok(format!("Saved skill {} revision: {}", saved.summary.name, saved.summary.revision))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use Decision::{Ask, Auto, Deny};
    use SkillAccess::{Read, ReadWrite};

    #[test]
    fn activation_requires_full_matching_body_in_active_history() {
        use crate::llm::Message;
        let args = json!({"name":"guide"});
        let mut request = Message::assistant("");
        request.tool_calls.push(
            serde_json::from_value(json!({
                "id":"a", "function":{"name":"skill_read", "arguments":args.to_string()}
            }))
            .unwrap(),
        );
        let body = "guide\nFiles and revision: 1\nSKILL.md";
        let mut history = [request, Message::tool("a", body), Message::user("continue")];
        assert!(already_loaded(&history, &args, body));
        assert!(already_loaded(&history, &json!({"name":"guide","file":"SKILL.md"}), body));
        assert!(!already_loaded(&history, &args, "new revision"));
        assert!(!already_loaded(&history, &json!({"name":"guide","file":"ref.md"}), body));
        assert!(!already_loaded(&history[2..], &args, body));
        let loaded = model_read(&args, body.into(), false);
        history[1] = Message::tool("a", &loaded);
        assert!(already_loaded(&history, &json!({"name":"guide","file":"./SKILL.md"}), body));
        assert!(!already_loaded(&history, &args, "new revision"));
        assert!(!already_loaded(&history[2..], &args, body));
        let status = model_read(&args, body.into(), true);
        assert!(status.contains("guide") && !status.contains("revision: 1"));
        history[1] = Message::tool("a", status);
        assert!(!already_loaded(&history, &args, body));
        let reference = json!({"name":"guide","file":"references/example.md"});
        assert_eq!(model_read(&reference, body.into(), false), body);
        history[1] = Message::tool("a", body);
        history[0].tool_calls[0].function.name = "env_exec".into();
        assert!(!already_loaded(&history, &args, body));
    }

    #[tokio::test]
    async fn skill_defaults_groups_and_profile_overrides() -> Result<()> {
        let skills = Skills::new(crate::db::Db::connect(&unum_test_db::fresh().await?).await?);
        let mut p = Policy::default();
        let access = Permissions::new(&p, Read);
        assert!(access.project());
        assert_eq!(access.access(USER, None), Some(Read));
        assert_eq!(Permissions::new(&p, ReadWrite).access(USER, None), Some(ReadWrite));
        p.rules.insert("skill:*".into(), Deny);
        let access = Permissions::new(&p, ReadWrite);
        assert!(!access.project());
        let catalog = access.catalog(&skills).await?;
        assert!(catalog.specs().is_empty());
        assert!(catalog.list(false).is_empty());
        let mut runtime = crate::runtime::specs();
        catalog.add_hints(&mut runtime);
        assert!(!runtime.iter().any(|s| s.function.description.contains("capsule-development")));
        p.rules.insert(PROJECT.into(), Ask);
        p.rules.insert(SYSTEM.into(), Auto);
        let access = Permissions::new(&p, ReadWrite);
        assert!(access.project());
        let catalog = access.catalog(&skills).await?;
        assert!(catalog.contains("runtime"));
        assert_eq!(catalog.specs().len(), READ.len());
        let system = skills.by_name("runtime").await?.unwrap().summary;
        assert_eq!(access.allowed(&system), Some(Read));
        let args = json!({"name":"runtime", "revision":system.revision,"body":"replacement"});
        assert!(access.call(&skills, "skill_write", &args).await.is_err());
        p.rules.insert(format!("skill:{}", system.id), Deny);
        assert!(!Permissions::new(&p, Read).catalog(&skills).await?.contains("runtime"));
        p.rules.insert(USER.into(), Auto);
        let access = Permissions::new(&p, Read);
        assert_eq!(access.catalog(&skills).await?.specs().len(), READ.len() + 1);
        access
            .call(&skills, "skill_write", &json!({"name":"guide","description":"desc","body":"hello"}))
            .await?;
        let agent = skills.by_name("guide").await?.unwrap().summary;
        assert_eq!(agent.source, SkillSource::Agent);
        assert_eq!(access.allowed(&agent), Some(ReadWrite));
        let key = format!("skill:{}", agent.id);
        p.rules.insert(key.clone(), Auto);
        policy::apply_agent(&mut p, &[(USER.into(), Ask)].into());
        assert_eq!(Permissions::new(&p, ReadWrite).allowed(&agent), Some(Read));
        policy::apply_agent(&mut p, &[(key, Deny)].into());
        assert_eq!(Permissions::new(&p, ReadWrite).allowed(&agent), None);
        policy::apply_agent(&mut p, &[("skill:*".into(), Deny)].into());
        assert!(!Permissions::new(&p, ReadWrite).project());
        Ok(())
    }

    #[tokio::test]
    async fn exact_skill_exception_filters_metadata_and_rechecks_mutations() -> Result<()> {
        let skills = Skills::new(crate::db::Db::connect(&unum_test_db::fresh().await?).await?);
        let req =
            serde_json::from_value(json!({"name":"guide","description":"secret marker","body":"hello"}))?;
        let s = skills.put(None, req, SkillSource::User).await?.summary;
        let args = json!({"name":"guide","revision":s.revision,"body":"replacement"});
        let mut p = Policy::default();
        p.rules.insert("skill:*".into(), Deny);
        p.rules.insert(USER.into(), Deny);
        p.rules.insert(SYSTEM.into(), Ask);
        let access = Permissions::new(&p, ReadWrite);
        assert!(!access.catalog(&skills).await?.list(false).contains("secret marker"));
        assert!(!access.call(&skills, "skill_list", &json!({})).await?.contains(&s.revision));
        for tool in ["skill_read", "skill_tree", "skill_write", "skill_delete"] {
            assert!(access.call(&skills, tool, &args).await.is_err());
        }
        let key = format!("skill:{}", s.id);
        p.rules.insert(key.clone(), Ask);
        let access = Permissions::new(&p, ReadWrite);
        assert!(access.catalog(&skills).await?.list(false).contains("secret marker"));
        assert!(access.call(&skills, "skill_read", &args).await?.contains("hello"));
        for tool in WRITE {
            assert_eq!(access.call(&skills, tool, &args).await.unwrap_err().to_string(), "read-only skill");
        }
        p.rules.insert(key.clone(), Deny);
        policy::apply_agent(&mut p, &[(key.clone(), Auto)].into());
        let access = Permissions::new(&p, Read);
        let catalog = access.catalog(&skills).await?;
        assert_eq!(catalog.specs().len(), READ.len() + WRITE.len());
        assert!(!catalog.create);
        let create = json!({"name":"other","description":"desc","body":"test"});
        assert!(access.call(&skills, "skill_write", &create).await.is_err());
        // Neither a broader child grant nor an exact one can lift a parent restriction.
        let mut child = p.clone();
        policy::delegate(&mut child, &[(USER.into(), Auto)].into());
        assert!(Permissions::new(&child, Read).call(&skills, "skill_write", &create).await.is_err());
        let mut parent = p.clone();
        policy::apply_agent(&mut parent, &[(USER.into(), Ask)].into());
        policy::delegate(&mut parent, &[(key, Auto)].into());
        let worker = Permissions::new(&parent, ReadWrite);
        assert!(worker.call(&skills, "skill_read", &args).await?.contains("hello"));
        assert!(worker.call(&skills, "skill_write", &args).await.is_err());
        access.call(&skills, "skill_write", &args).await?;
        assert!(skills.set_enabled(s.id, false).await?);
        assert!(!access.catalog(&skills).await?.contains("guide"));
        assert!(access.call(&skills, "skill_read", &args).await.is_err());
        Ok(())
    }
}
