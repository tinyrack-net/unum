use super::*;

pub(crate) async fn turn_deps(
    app: &AppState,
    conv: &Conversation,
    llm: LlmClient,
    agent_id: Option<Uuid>,
) -> anyhow::Result<chat::TurnDeps> {
    let profiles = app.store.agent_profiles().await?;
    deps_for_profiles(app, conv, llm, agent_id, &profiles).await
}

pub(super) async fn deps_for_profiles(
    app: &AppState,
    conv: &Conversation,
    llm: LlmClient,
    agent_id: Option<Uuid>,
    profiles: &unum_proto::agents::AgentProfiles,
) -> anyhow::Result<chat::TurnDeps> {
    let profile = profiles.resolve(agent_id);
    anyhow::ensure!(agent_id.is_none_or(|id| id == profile.id), "Agent removed. Select another agent.");
    let instructions = profiles.instructions(profile);
    let mut policy = app.store.policy().await?;
    policy.agent_revision = profiles.revision;
    crate::policy::apply_agent(&mut policy, &profile.permissions);
    Ok(chat::TurnDeps {
        agent_id: profile.id,
        session: None,
        identity: crate::prompts::Identity::of(profile),
        instructions,
        prompts: app.store.prompts().await?,
        server: app.clone(),
        hub: app.hub.clone(),
        llm,
        runtime: app.runtime.clone(),
        store: app.store.clone(),
        policy,
        skills: app.skills.clone(),
        skill_access: app.store.skill_access().await,
        mcp: app.mcp.clone(),
        mcp_access: app.store.mcp_access().await,
        browsers: app.browsers.clone(),
        vault: app.vault.clone(),
        devices: app.devices.clone(),
        project: match conv.summary().project {
            Some(pid) => Some(
                app.projects
                    .get(pid)
                    .await?
                    .ok_or_else(|| anyhow::anyhow!("This conversation's project was deleted."))?,
            ),
            None => None,
        },
    })
}

pub(crate) async fn profile_llm(
    app: &AppState,
    profile: &unum_proto::agents::AgentProfile,
    conversation: Uuid,
) -> anyhow::Result<LlmClient> {
    let settings = app.store.llm().await?;
    let (provider, model) = match &profile.model {
        Some(m) => settings.find(m.provider).map(|p| (p, m.model.as_str())),
        None => settings.selected(),
    }
    .ok_or_else(|| anyhow::anyhow!("Configure a model for this agent"))?;
    Ok(LlmClient::for_model(provider, &app.vault, conversation, &app.models, model.to_owned(), None)
        .with_effort(profile.model.as_ref().and_then(|m| m.effort.clone())))
}

/// The client for a conversation's next turn, by id, and the route to save.
///
/// A conversation keeps the model it used last. Only a removed provider
/// moves it to the default model.
pub(super) async fn resolve_model(
    app: &AppState,
    conv: Option<&Conversation>,
    selection: Option<ModelSelection>,
) -> Result<(impl Fn(Uuid) -> LlmClient + use<>, TurnModel), String> {
    let settings = app.store.llm().await.map_err(|_| "the server is not set up".to_owned())?;
    let profiles = app.store.agent_profiles().await.map_err(|_| "Could not load agents")?;
    let previous = conv.and_then(|c| c.route());
    let requested = match &selection {
        Some(ModelSelection::Agent { agent_id }) => Some(*agent_id),
        Some(ModelSelection::Pinned { agent_id, .. }) => *agent_id,
        _ => None,
    };
    let prior = previous.as_ref().and_then(|m| m.agent_id);
    let profile = profiles.resolve(requested.or(prior));
    if requested.is_some_and(|id| id != profile.id) {
        return Err("Agent removed. Select another agent.".into());
    }
    let agent_id = Some(profile.id);
    let saved = match selection {
        Some(ModelSelection::Pinned { provider, model, context_window, effort, .. }) => {
            let model = model.trim();
            if model.is_empty() || model.len() > 512 || model.chars().any(char::is_control) {
                return Err("Choose a valid model ID.".into());
            }
            if !settings.providers.iter().any(|p| p.id == provider) {
                return Err("This provider was removed. Choose another model and resend.".into());
            }
            if context_window.is_some_and(|n| !(1024..=100_000_000).contains(&n)) {
                return Err("Invalid context window".into());
            }
            if effort.as_deref().is_some_and(|e| !crate::llm::effort::valid(e)) {
                return Err("Invalid thinking level".into());
            }
            Some(TurnModel { agent_id, provider, model: model.to_owned(), context_window, effort })
        }
        _ if requested.is_none() && previous.is_some() && prior.is_none_or(|id| id == profile.id) => previous,
        _ => match &profile.model {
            Some(m) if !settings.providers.iter().any(|p| p.id == m.provider) => {
                return Err("This agent’s provider was removed. Choose another model.".into());
            }
            Some(m) => Some(TurnModel {
                agent_id,
                provider: m.provider,
                model: m.model.clone(),
                context_window: None,
                effort: None,
            }),
            None => None,
        },
    };
    let (connection, model, override_window) =
        settings.route(saved.as_ref()).ok_or_else(|| "Configure a default model".to_owned())?;
    let effort = saved.as_ref().filter(|m| m.provider == connection.id).and_then(|m| m.effort.clone());
    // The agent's level belongs to the agent's model, not to one picked over it.
    let level = effort.clone().or_else(|| {
        let own = profile.model.as_ref()?;
        (own.provider == connection.id && own.model == model).then(|| own.effort.clone()).flatten()
    });
    let route = TurnModel {
        agent_id,
        provider: connection.id,
        model: model.clone(),
        context_window: override_window,
        effort,
    };
    let connection = connection.clone();
    let app = app.clone();
    Ok((
        move |id| {
            LlmClient::for_model(&connection, &app.vault, id, &app.models, model.clone(), override_window)
                .with_effort(level.clone())
        },
        route,
    ))
}

pub(crate) async fn queue_deps(
    app: &AppState,
    conv: &Conversation,
) -> anyhow::Result<(chat::TurnDeps, TurnModel)> {
    let (llm_for, route) = resolve_model(app, Some(conv), None).await.map_err(anyhow::Error::msg)?;
    Ok((turn_deps(app, conv, llm_for(conv.id), route.agent_id).await?, route))
}

/// Context usage of the next request of `conv` (or of a new conversation in
/// `project`) with the model `llm_for` builds.
pub(super) async fn estimate_usage(
    app: &AppState,
    conv: Option<&Conversation>,
    project: Option<Uuid>,
    agent_id: Option<Uuid>,
    llm_for: impl Fn(Uuid) -> LlmClient,
) -> Result<unum_proto::client::ContextUsage, String> {
    let draft;
    let conv = match conv {
        Some(c) => c,
        None => {
            draft = app.conversations.draft(project);
            &draft
        }
    };
    let deps = turn_deps(app, conv, llm_for(conv.id), agent_id).await.map_err(|e| format!("{e:#}"))?;
    crate::agent::usage(&deps.turn(conv)).await.map_err(|e| format!("{e:#}"))
}
