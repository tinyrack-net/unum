use super::*;

// Availability and authorization must not depend on the cached model prefix.
pub(super) async fn registry(turn: &Turn<'_>) -> Result<AgentManifest> {
    manifest(turn, None).await
}

pub(super) async fn manifest(
    turn: &Turn<'_>,
    preview: Option<&unum_proto::agents::AgentProfiles>,
) -> Result<AgentManifest> {
    let policy = &turn.policy;
    let unattended = turn.conv.unattended();
    let delegated = policy.delegated_by.is_some();
    let mut specs = tools::specs();
    if delegated && turn.conv.background_worker {
        specs.push(crate::subagents::notify_spec());
    }
    specs.extend(user_tools());
    specs.extend(turn.runtime.capsule_specs().await?);
    let mut skills = skill_tools::Permissions::new(policy, turn.skill_access).catalog(turn.skills).await?;
    specs.extend(skills.specs());
    let mut runtime = crate::runtime::specs();
    if delegated {
        crate::runtime::remove_worker_outputs(&mut runtime);
    }
    specs.extend(runtime);
    let capture = turn.capture_renderer().is_some();
    if turn.browsers.configured() {
        specs.extend(crate::browser::specs_for_wait(turn.runtime.control.policy().browser_wait_seconds));
    }
    specs.extend(turn.devices.prepare(policy));
    specs.push(time_spec());
    let mut mcp = if preview.is_some() {
        mcp_tools::prepare_with(turn.mcp, turn.mcp_access, true).await
    } else {
        mcp_tools::prepare(turn.mcp, turn.mcp_access).await
    };
    mcp.add_local(turn.hub).await?;
    specs.extend(mcp.specs.iter().cloned());
    let settings = turn.store.features().await?;
    let features = crate::features::Prepared::prepare(&crate::features::Access {
        settings: &settings,
        policy,
        unattended,
    });
    if !delegated && !unattended {
        // The main agent keeps the same policy-filtered tools on report wakes and recovery.
        specs.extend(goal::user_specs(policy));
        let saved;
        let profiles = match preview {
            Some(p) => p,
            None => {
                saved = turn.store.agent_profiles().await?;
                &saved
            }
        };
        specs.extend(crate::subagents::tools(profiles, turn.conv.has_background_work()));
    }
    specs.extend(file_specs());
    specs.extend(features.specs());
    crate::scheduler::tools::prepare(turn, &mut specs).await?;
    specs.retain(|s| {
        let name = s.function.name.as_str();
        available_in_context(name, unattended, delegated, capture)
            && !(delegated && turn.capsule.is_some() && name == "file_send")
    });
    let (catalog, specs, capabilities) = crate::composition::assemble(specs, &mcp, policy, &mut skills)?;
    Ok(AgentManifest { folder: None, capabilities, skills, catalog, specs, mcp, features })
}

pub(super) async fn prepare(turn: &Turn<'_>) -> Result<(String, AgentManifest)> {
    let mut live = registry(turn).await?;
    live.folder = match turn.project {
        Some(p) => {
            let include_skills = skill_tools::Permissions::new(&turn.policy, turn.skill_access).project();
            Some(crate::projects::ProjectContext::load(turn.hub, p, include_skills).await)
        }
        None => None,
    };
    let system = render_manifest(turn, &live, |_, _, _| {}).await?;
    Ok((system, live))
}
pub(super) async fn render_manifest(
    turn: &Turn<'_>,
    live: &AgentManifest,
    observe: impl FnMut(&str, &str, bool),
) -> Result<String> {
    render_manifest_with_skills(turn, live, &live.skills, observe).await
}
pub(super) async fn render_manifest_with_skills(
    turn: &Turn<'_>,
    live: &AgentManifest,
    skills: &skill_tools::SkillCatalog,
    observe: impl FnMut(&str, &str, bool),
) -> Result<String> {
    let browser_profiles = if live.capabilities.prefix("browser_") {
        turn.browsers.profile_list().await?
    } else {
        String::new()
    };
    let scene = crate::prompts::Scene {
        tools: live.capabilities.clone(),
        background_work: turn.conv.has_background_work(),
        unattended: turn.conv.unattended(),
        delegated: turn.policy.delegated_by.is_some(),
        skills: Some(skills),
        project: turn.project.zip(live.folder.as_ref()),
        agent: Some(turn.identity),
        browser_profiles: &browser_profiles,
    };
    Ok(turn.prompts.render_with(&scene, turn.instructions, observe))
}
