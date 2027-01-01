//! Turn-local projections only; storage and exports keep the complete documents.
use super::{Capabilities, SkillSource, SkillSummary, WRITE};

pub(super) const HINTS: &[(&str, &str)] = &[
    ("runtime_run", "runtime"),
    ("dry_run", "runtime"),
    ("fetch", "fetch"),
    ("capsule_save", "capsule-development"),
    ("capsule_create", "capsule-development"),
    ("capsule_write", "capsule-development"),
    ("capsule_edit", "capsule-development"),
];

const DEBUG: &[&str] = &["capsule_read", "capsule_save", "capsule_capture", "capsule_preview"];

pub(super) fn compose(summary: &mut SkillSummary, caps: &Capabilities) -> bool {
    if summary.source != SkillSource::System {
        return true;
    }
    let description = match summary.name.as_str() {
        "runtime" if caps.any(&["runtime_run", "dry_run"]) => {
            "JavaScript code mode, tool calls and execution limits."
        }
        "files"
            if caps.any(&[
                "file_list",
                "file_search",
                "file_read",
                "file_copy",
                "file_preview",
                "file_write",
                "file_edit",
                "file_send",
            ]) =>
        {
            "Files, attachment IDs and supported operations."
        }
        "fetch" if caps.has("fetch") => "Scoped HTTP(S) requests and Vault authentication.",
        "skill-development" if caps.any(WRITE) => "Markdown skills, supporting documents and revision rules.",
        "capsule-development"
            if caps.any(DEBUG)
                || caps.any(&[
                    "capsule_create",
                    "capsule_write",
                    "capsule_edit",
                    "capsule_delete_file",
                    "capsule_validate",
                ]) =>
        {
            summary.files.retain(|path| path != "references/debugging.md" || caps.any(DEBUG));
            "Stateless capsule source, views, automation and permissions."
        }
        _ => return false,
    };
    summary.description = description.into();
    true
}

/// A Markdown comment gates the following paragraph (through the next blank
/// line). Only embedded system documents use this syntax, never user text.
pub(crate) fn render(source: &str, caps: &Capabilities) -> String {
    source
        .replace("\r\n", "\n")
        .split("\n\n")
        .filter_map(|paragraph| {
            let Some((header, body)) = paragraph.split_once('\n') else { return Some(paragraph) };
            let Some(names) = header.strip_prefix("<!-- requires: ").and_then(|s| s.strip_suffix(" -->"))
            else {
                return Some(paragraph);
            };
            names.split_whitespace().all(|name| caps.has(name)).then_some(body)
        })
        .collect::<Vec<_>>()
        .join("\n\n")
}
#[cfg(test)]
mod tests {
    use super::*;
    use crate::{db::Db, policy::Policy, skill_tools::Permissions, skills::Skills};
    use anyhow::Result;
    use serde_json::json;
    use unum_proto::skills::SkillAccess;

    #[tokio::test]
    async fn composed_prompt_list_and_direct_reads_agree() -> Result<()> {
        let skills = Skills::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let policy = Policy::default();
        let permissions = Permissions::new(&policy, SkillAccess::Read);
        let caps = ["skill_list", "skill_read", "skill_tree", "file_read", "runtime_run", "browser_snapshot"]
            .into_iter()
            .collect();
        let mut catalog = permissions.catalog(&skills).await?;
        catalog.compose(&caps);
        let access = permissions.with_capabilities(&caps);
        let list = access.call(&skills, "skill_list", &json!({})).await?;
        assert_eq!(list, format!("\n\nEnabled skills:\n{}\n", catalog.list(true)));
        assert_eq!(catalog.summaries().count(), 2);
        for hidden in ["fetch", "capsule-development", "skill-development"] {
            assert!(!catalog.contains(hidden));
            for tool in ["skill_tree", "skill_read"] {
                assert!(access.call(&skills, tool, &json!({"name":hidden})).await.is_err());
            }
        }
        let files = access.call(&skills, "skill_read", &json!({"name":"files"})).await?;
        assert!(files.contains("file_read"));
        assert!(!files.contains("file_send") && !files.contains("file_preview"));
        let runtime = access.call(&skills, "skill_read", &json!({"name":"runtime"})).await?;
        assert!(runtime.contains("browser.document()"));
        for absent in ["browser_click", "env_list", "dry_run", "<!-- requires:"] {
            assert!(!runtime.contains(absent));
        }
        let mut specs = crate::runtime::specs();
        catalog.add_hints(&mut specs);
        assert!(specs.iter().any(|s| s.function.name == "runtime_run"
            && s.function.description.contains("Reference: runtime skill")));
        let mut no_read = permissions.catalog(&skills).await?;
        no_read.compose(&["runtime_run"].into_iter().collect());
        let mut specs = crate::runtime::specs();
        no_read.add_hints(&mut specs);
        assert!(!specs.iter().any(|s| s.function.description.contains("Reference:")));
        Ok(())
    }

    #[tokio::test]
    async fn references_are_filtered_without_changing_originals() -> Result<()> {
        let skills = Skills::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let policy = Policy::default();
        let permissions = Permissions::new(&policy, SkillAccess::Read);
        let caps = ["skill_read", "skill_tree", "capsule_create"].into_iter().collect();
        let access = permissions.with_capabilities(&caps);
        let args = json!({"name":"capsule-development"});
        let storage = json!({"name":"capsule-development", "file":"references/storage.md"});
        assert!(permissions.call(&skills, "skill_read", &storage).await.is_err());
        let debug = json!({"name":"capsule-development", "file":"references/debugging.md"});
        for tool in ["skill_tree", "skill_read"] {
            assert!(!access.call(&skills, tool, &args).await?.contains("debugging.md"));
        }
        assert!(access.call(&skills, "skill_read", &debug).await.is_err());
        let tools = json!({"name":"capsule-development", "file":"references/tools.md"});
        let text = access.call(&skills, "skill_read", &tools).await?;
        assert!(text.contains("capsule_create") && !text.contains("capsule_save"));
        let caps = ["skill_read", "capsule_capture"].into_iter().collect();
        let text = permissions.with_capabilities(&caps).call(&skills, "skill_read", &debug).await?;
        assert!(text.contains("capsule_capture") && !text.contains("capsule_preview"));
        assert!(permissions.call(&skills, "skill_read", &debug).await?.contains("capsule_preview"));
        Ok(())
    }

    #[tokio::test]
    async fn custom_skills_are_literal_even_with_no_related_tools() -> Result<()> {
        let skills = Skills::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let policy = Policy::default();
        let caps = ["skill_read"].into_iter().collect();
        let access = Permissions::new(&policy, SkillAccess::Read).with_capabilities(&caps);
        assert!(access.catalog(&skills).await?.specs().is_empty());
        let body = "<!-- requires: runtime_run -->\nliteral text";
        let input = serde_json::from_value(json!({"name":"guide", "description":"custom", "body":body}))?;
        skills.put(None, input, SkillSource::User).await?;
        assert!(access.catalog(&skills).await?.contains("guide"));
        assert!(access.call(&skills, "skill_read", &json!({"name":"guide"})).await?.contains(body));
        Ok(())
    }
}
