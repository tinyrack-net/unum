//! Agent tools for skills. Reading is always available; writing only when
//! the user allows it in Settings → Skills. Files are copied into an
//! environment to run there; core never runs them.

use agent_proto::{
    envd::Op,
    skills::{PutSkill, SkillAccess, SkillFile, SkillSource},
};
use anyhow::{Context, Result, anyhow, bail};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::{
    hub::HubClient,
    llm::{FunctionSpec, ToolSpec},
    skills::Skills,
};

fn spec(name: &'static str, description: &'static str, parameters: Value) -> ToolSpec {
    ToolSpec { kind: "function", function: FunctionSpec { name, description, parameters } }
}

pub fn specs(access: SkillAccess) -> Vec<ToolSpec> {
    let mut v = vec![
        spec(
            "skill_read",
            "Read a skill's instructions (SKILL.md), or one of its files with `file`. Read the instructions before following a skill.",
            json!({"type": "object", "properties": {
                "name": {"type": "string"}, "file": {"type": "string"}
            }, "required": ["name"]}),
        ),
        spec(
            "skill_install",
            "Copy a skill's files into an environment so you can run them. Writes to <dir>/<file path>; dir defaults to /workspace/.skills/<name>.",
            json!({"type": "object", "properties": {
                "name": {"type": "string"}, "env": {"type": "string"}, "dir": {"type": "string"}
            }, "required": ["name", "env"]}),
        ),
    ];
    if access == SkillAccess::ReadWrite {
        v.push(spec(
            "skill_write",
            "Create or replace a skill. Use for procedures worth reusing. name: lowercase-with-dashes. description: when to use it, one sentence. body: markdown instructions. files: optional supporting files (scripts, templates).",
            json!({"type": "object", "properties": {
                "name": {"type": "string"}, "description": {"type": "string"}, "body": {"type": "string"},
                "files": {"type": "array", "items": {"type": "object", "properties": {
                    "path": {"type": "string"}, "content": {"type": "string"}
                }, "required": ["path", "content"]}}
            }, "required": ["name", "description", "body"]}),
        ));
        v.push(spec(
            "skill_delete",
            "Delete a skill. Only when the user asks.",
            json!({"type": "object", "properties": {"name": {"type": "string"}}, "required": ["name"]}),
        ));
    }
    v
}

pub fn is_skill_tool(name: &str) -> bool {
    matches!(name, "skill_read" | "skill_install" | "skill_write" | "skill_delete")
}

/// The block added to the system prompt: enabled skills by name and
/// description only.
pub async fn prompt_section(skills: &Skills, access: SkillAccess, allowed: Option<&[uuid::Uuid]>) -> String {
    let rule = match access {
        SkillAccess::ReadWrite => "You may save procedures worth reusing with skill_write.",
        SkillAccess::Read => {
            "You cannot create or change skills; the user manages them in Settings. Files in an \
             environment are not skills, so do not imitate one there."
        }
    };
    let Ok(list) = skills.list().await else { return String::new() };
    let enabled: Vec<_> =
        list.into_iter().filter(|s| s.enabled && allowed.is_none_or(|ids| ids.contains(&s.id))).collect();
    let mut s = format!("\n\nSkills: saved procedures stored by AGENT. {rule}\n");
    if enabled.is_empty() {
        s += "No skills are saved yet.\n";
        return s;
    }
    s += "When a task matches a skill's description, call skill_read for its instructions first and follow them.\n";
    for k in enabled {
        s += &format!("- {}: {}\n", k.name, k.description);
    }
    s
}

#[derive(Deserialize)]
struct NameArg {
    name: String,
}

pub async fn call(
    skills: &Skills,
    hub: &HubClient,
    access: SkillAccess,
    name: &str,
    args: &Value,
    allowed: Option<&[uuid::Uuid]>,
) -> Result<String> {
    let parse = |v: &Value| v.clone();
    match name {
        "skill_read" => {
            #[derive(Deserialize)]
            struct A {
                name: String,
                file: Option<String>,
            }
            let a: A = serde_json::from_value(parse(args)).context("invalid arguments")?;
            let skill = skills.by_name(&a.name).await?.ok_or_else(|| anyhow!("no skill named {}", a.name))?;
            if allowed.is_some_and(|ids| !ids.contains(&skill.summary.id)) {
                bail!("Skill unavailable");
            }
            if !skill.summary.enabled {
                bail!("the skill {} is turned off", a.name);
            }
            match a.file {
                Some(path) => skill
                    .files
                    .into_iter()
                    .find(|f| f.path == path.trim_start_matches("./"))
                    .map(|f| f.content)
                    .ok_or_else(|| anyhow!("{} has no file {path}", a.name)),
                None => {
                    let mut out = crate::skills::to_skill_md(&skill);
                    if !skill.files.is_empty() {
                        out += "\nFiles (read with `file`, or copy with skill_install):\n";
                        for f in &skill.files {
                            out += &format!("- {} ({} bytes)\n", f.path, f.content.len());
                        }
                    }
                    Ok(out)
                }
            }
        }
        "skill_install" => {
            #[derive(Deserialize)]
            struct A {
                name: String,
                env: String,
                dir: Option<String>,
            }
            let a: A = serde_json::from_value(parse(args)).context("invalid arguments")?;
            let skill = skills.by_name(&a.name).await?.ok_or_else(|| anyhow!("no skill named {}", a.name))?;
            if skill.files.is_empty() {
                return Ok(format!("{} has no files to install.", a.name));
            }
            let dir = a.dir.unwrap_or_else(|| format!("/workspace/.skills/{}", a.name));
            let dir = dir.trim_end_matches('/');
            for f in &skill.files {
                let r = hub
                    .op(
                        &a.env,
                        &Op::WriteFile { path: format!("{dir}/{}", f.path), content: f.content.clone() },
                    )
                    .await?;
                if let agent_proto::envd::OpResult::Err { message } = r {
                    bail!("writing {}: {message}", f.path);
                }
            }
            Ok(format!(
                "Copied {} file(s) of {} to {dir} on {}: {}",
                skill.files.len(),
                a.name,
                a.env,
                skill.files.iter().map(|f| f.path.as_str()).collect::<Vec<_>>().join(", ")
            ))
        }
        "skill_write" if access == SkillAccess::ReadWrite => {
            #[derive(Deserialize)]
            struct A {
                name: String,
                description: String,
                body: String,
                #[serde(default)]
                files: Vec<SkillFile>,
            }
            let a: A = serde_json::from_value(parse(args)).context("invalid arguments")?;
            let existing = skills.by_name(a.name.trim()).await?;
            let req = PutSkill {
                name: a.name,
                description: a.description,
                body: a.body,
                enabled: existing.as_ref().is_none_or(|s| s.summary.enabled),
                files: a.files,
            };
            let saved = skills.put(existing.map(|s| s.summary.id), req, SkillSource::Agent).await?;
            Ok(format!("Saved skill {} ({} file(s)).", saved.summary.name, saved.files.len()))
        }
        "skill_delete" if access == SkillAccess::ReadWrite => {
            let a: NameArg = serde_json::from_value(parse(args)).context("invalid arguments")?;
            let skill = skills.by_name(&a.name).await?.ok_or_else(|| anyhow!("no skill named {}", a.name))?;
            if !skills.delete(skill.summary.id).await? {
                bail!("skill is read-only or unavailable");
            }
            Ok(format!("Deleted skill {}.", a.name))
        }
        "skill_write" | "skill_delete" => bail!("the user allows reading skills only"),
        other => bail!("unknown skill tool {other}"),
    }
}
