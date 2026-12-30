//! Read-only composition. Uses an ephemeral global draft and cached schemas only.
use super::*;
use unum_proto::agents::{
    AgentPreview, AgentProfile, AgentProfiles, ExclusionReason as Reason, PreviewBlock, PreviewExclusion,
    PreviewSkill, PreviewTool,
};

pub(crate) async fn build(
    turn: &Turn<'_>,
    profiles: &AgentProfiles,
    agent: &AgentProfile,
) -> Result<AgentPreview> {
    let app = turn.server;
    let live = manifest(turn, Some(profiles)).await?;
    let caps = &live.capabilities;
    let mut blocks = vec![];
    let mut excluded = vec![];
    let prompt = render_manifest(turn, &live, |id, text, enabled| {
        if text.is_empty() {
            excluded.push(PreviewExclusion {
                name: id.into(),
                reason: if enabled { Reason::Context } else { Reason::Disabled },
            })
        } else {
            blocks.push(PreviewBlock { id: id.into(), text: text.into() })
        }
    })
    .await?;
    let code = caps.has("runtime_run");
    let b = live.bindings(true);
    let bindings = [
        (b.search, "tools.search"),
        (b.call, "tools.call"),
        (b.document, "browser.document"),
        (b.document, "browser.page"),
        (b.document && caps.has("browser_open"), "browser.open"),
        (b.read, "files.read"),
        (b.read, "files.readText"),
        (b.write, "files.write"),
        (b.write, "files.writeText"),
        (b.fetch, "fetch"),
    ]
    .into_iter()
    .filter(|(on, _)| code && *on)
    .map(|(_, name)| name.into())
    .collect();
    let tools = live
        .specs
        .iter()
        .map(|s| (s, true))
        .chain(live.catalog.specs().map(|s| (s, false)))
        .map(|(spec, direct)| {
            let f = &spec.function;
            PreviewTool {
                name: f.name.clone(),
                description: f.description.clone(),
                parameters: f.parameters.clone(),
                direct,
                code: code && crate::runtime::callable(&f.name),
            }
        })
        .collect();
    let permissions = skill_tools::Permissions::new(&turn.policy, turn.skill_access);
    let mut skills = vec![];
    for summary in app.skills.summaries().await? {
        let reason = if !summary.enabled {
            Reason::Disabled
        } else if permissions.allowed(&summary).is_none() || !caps.has("skill_read") {
            Reason::Policy
        } else if let Some(entry) =
            live.skills.summaries().find(|s| s.id == summary.id && s.revision == summary.revision)
        {
            let Some(skill) =
                app.skills.get(entry.id).await?.filter(|s| s.summary.revision == entry.revision)
            else {
                continue;
            };
            let body = if entry.source == unum_proto::skills::SkillSource::System {
                skill_tools::builtins::render(&skill.body, caps)
            } else {
                skill.body
            };
            skills.push(PreviewSkill {
                name: entry.name.clone(),
                description: entry.description.clone(),
                source: entry.source,
                body,
            });
            continue;
        } else {
            Reason::Dependency
        };
        excluded.push(PreviewExclusion { name: summary.name, reason });
    }
    for spec in builtins()
        .into_iter()
        .chain(app.runtime.capsule_specs().await?)
        .chain(app.devices.prepare(&Policy::default()))
        .chain(live.mcp.specs.iter().cloned())
    {
        let name = &spec.function.name;
        if caps.has(name) {
            continue;
        }
        let mut candidates = vec![spec.clone()];
        crate::catalog::Catalog::authorize_specs(&mut candidates, &live.mcp, &turn.policy);
        let reason = if matches!(name.as_str(), "subagent_notify" | "capsule_capture")
            || crate::subagents::is_tool(name)
        {
            Reason::Context
        } else if candidates.is_empty() {
            Reason::Policy
        } else if name == "goal_create" || skill_tools::is_skill_tool(name) {
            Reason::Dependency
        } else {
            Reason::Disabled
        };
        excluded.push(PreviewExclusion { name: name.clone(), reason });
    }
    let tokenizer = crate::context::tokenizer_for(agent.model.as_ref().map_or("", |m| m.model.as_str()));
    let tokens = Some(crate::context::prefix_cost(tokenizer, &prompt, &serde_json::to_string(&live.specs)?));
    Ok(AgentPreview { prompt, blocks, tools, skills, bindings, excluded, tokens })
}
