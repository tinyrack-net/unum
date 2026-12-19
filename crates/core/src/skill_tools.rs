//! Skills contain knowledge, not executable programs.
use crate::{
    llm::{FunctionSpec, ToolSpec},
    skills::{Skills, normalize_path, to_skill_md},
};
use anyhow::{Context, Result, bail, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use unum_proto::skills::{PutSkill, SkillAccess, SkillFile, SkillSource};

const READ: &[&str] = &["skill_list", "skill_tree", "skill_read"];
const WRITE: &[&str] = &["skill_write", "skill_edit", "skill_move", "skill_delete"];
pub fn is_skill_tool(name: &str) -> bool {
    READ.contains(&name) || WRITE.contains(&name)
}
pub fn specs(access: SkillAccess) -> Vec<ToolSpec> {
    let mut tools = Vec::new();
    let mut add = |name: &str, description: &str, fields: &[&str], required: &[&str]| {
        let mut properties = json!({});
        for field in fields {
            properties[*field] = json!({"type":"string"});
        }
        tools.push(ToolSpec{kind:"function",function:FunctionSpec { name:name.into(),description:description.into(),parameters:json!({"type":"object","properties":properties,"required":required,"additionalProperties":false})}});
    };
    add("skill_list", "List enabled skills and current revisions.", &[], &[]);
    add("skill_tree", "List relative paths and revision without reading contents.", &["name"], &["name"]);
    add(
        "skill_read",
        "Read SKILL.md or one relative file. Read before following a skill.",
        &["name", "file"],
        &["name"],
    );
    if access == SkillAccess::ReadWrite {
        add(
            "skill_write",
            "Create with name, description and Markdown body. To update, include current revision and body or description, or file + content for one supporting text document. Other files are preserved.",
            &["name", "revision", "description", "body", "file", "content"],
            &["name"],
        );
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

pub async fn prompt_section(skills: &Skills, access: SkillAccess) -> String {
    let mut out = format!(
        "\n\nEnabled skills ({access:?}). Read matching SKILL.md with skill_read before use. If its revision differs from a prior read, discard stale instructions and read it again. Load only needed references. Skills are text, never executable; use capsules for reusable programs.\n"
    );
    for s in skills.list().await.unwrap_or_default().into_iter().filter(|s| s.enabled) {
        out += &format!("- {}: {} [revision {}]\n", s.name, s.description, s.revision);
    }
    out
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

pub async fn call(skills: &Skills, access: SkillAccess, tool: &str, args: &Value) -> Result<String> {
    if tool == "skill_list" {
        return Ok(prompt_section(skills, access).await);
    }
    let mut a: Args = serde_json::from_value(args.clone())?;
    let path = a.file.take().as_deref().map(normalize_path).transpose()?;
    let existing = skills.by_name(&a.name).await?;
    if let Some(s) = &existing {
        ensure!(s.summary.enabled, "skill disabled");
        let tree = || format!("revision: {}\nSKILL.md\n{}", s.summary.revision, s.summary.files.join("\n"));
        if tool == "skill_tree" {
            return Ok(tree());
        }
        if tool == "skill_read" {
            return match path.as_deref() {
                None | Some("SKILL.md") => Ok(format!("{}\nFiles and {}", to_skill_md(s), tree())),
                Some(p) => Ok(format!(
                    "revision: {}\n{}",
                    s.summary.revision,
                    s.files.iter().find(|f| f.path == p).context("no such file")?.content
                )),
            };
        }
        ensure!(a.revision.as_ref() == Some(&s.summary.revision), "revision mismatch; read again");
    } else {
        ensure!(
            tool == "skill_write" && a.revision.is_none() && a.body.is_some() && path.is_none(),
            "no such skill; create with description and body"
        );
    }
    ensure!(access == SkillAccess::ReadWrite, "read-only skills");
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
