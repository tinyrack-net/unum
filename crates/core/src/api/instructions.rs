use super::*;
use unum_proto::agents::AgentProfiles;
use unum_proto::instructions::Diagnostics;

pub(super) fn routes() -> Router {
    Router::new()
        .route("/agents", get(read).put(save))
        .route("/agents/{id}/preview", get(preview))
        .route("/diagnostics", axum::routing::put(enable))
        .route(
            "/prompts",
            get(prompts::read)
                .put(prompts::save)
                .delete(prompts::reset)
                .layer(axum::extract::DefaultBodyLimit::max(prompts::MAX_BODY)),
        )
        .layer(axum::middleware::map_response(|mut response: Response| async move {
            response
                .headers_mut()
                .insert(axum::http::header::CACHE_CONTROL, axum::http::HeaderValue::from_static("no-store"));
            response
        }))
}
async fn read(Extension(app): Extension<AppState>, _: Authed) -> ApiResult<AgentProfiles> {
    Ok(Json(app.store.agent_profiles().await?))
}
async fn save(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(value): Json<AgentProfiles>,
) -> ApiResult<AgentProfiles> {
    save_profiles(&app.store, value).await
}
async fn save_profiles(store: &Store, value: AgentProfiles) -> ApiResult<AgentProfiles> {
    store.set_agent_profiles(value).await.map(Json).map_err(|e| {
        if e.is::<crate::store::AgentRevisionConflict>() {
            ApiError::new(StatusCode::CONFLICT, e)
        } else {
            bad_request(e)
        }
    })
}
async fn enable(
    Extension(app): Extension<AppState>,
    Authed(s): Authed,
    Json(d): Json<Diagnostics>,
) -> StatusCode {
    app.diagnostics.set(s.id, d.enabled);
    StatusCode::NO_CONTENT
}
async fn preview(
    Extension(app): Extension<AppState>,
    Authed(s): Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<unum_proto::agents::AgentPreview> {
    preview_for(&app, s.id, id).await
}
async fn preview_for(app: &AppState, session: Uuid, id: Uuid) -> ApiResult<unum_proto::agents::AgentPreview> {
    let forbidden = || ApiError::new(StatusCode::FORBIDDEN, "Diagnostics required");
    let grant = app.diagnostics.watch(session).ok_or_else(forbidden)?;
    let missing = || ApiError::new(StatusCode::NOT_FOUND, "Agent not found");
    let profiles = app.store.saved_agents().await?.ok_or_else(missing)?;
    let agent = profiles.agents.iter().find(|a| a.id == id).ok_or_else(missing)?;
    let draft = app.conversations.draft(None);
    let mut deps = deps_for_profiles(app, &draft, LlmClient::unconfigured(), Some(id), &profiles).await?;
    deps.session = Some(session);
    let result = crate::agent::preview::build(&deps.turn(&draft), &profiles, agent).await?;
    grant.has_changed().map_err(|_| forbidden())?;
    Ok(Json(result))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn replacement_returns_new_revision_and_distinguishes_conflicts() -> anyhow::Result<()> {
        let store = Store::new(crate::db::Db::connect(&unum_test_db::fresh().await?).await?);
        let mut initial = store.agent_profiles().await?;
        let Ok(Json(saved)) = save_profiles(&store, initial.clone()).await else { panic!("save failed") };
        assert_eq!(saved.revision, initial.revision + 1);
        assert_eq!(save_profiles(&store, initial.clone()).await.unwrap_err().0, StatusCode::CONFLICT);
        initial.revision = saved.revision;
        initial.agents.clear();
        assert_eq!(save_profiles(&store, initial).await.unwrap_err().0, StatusCode::BAD_REQUEST);
        assert_eq!(store.agent_profiles().await?, saved);
        Ok(())
    }

    #[tokio::test]
    async fn preview_requires_same_login_and_exact_saved_profile() -> anyhow::Result<()> {
        let test = crate::test_app::TestApp::new().await?;
        let app = &test.app;
        let session = Uuid::new_v4();
        app.diagnostics.set(session, true);
        let id = Uuid::new_v4();
        assert_eq!(preview_for(app, session, id).await.unwrap_err().0, StatusCode::NOT_FOUND);
        assert!(app.store.saved_agents().await?.is_none());
        let mut profiles = app.store.agent_profiles().await?;
        let mut profile = profiles.agents[0].clone();
        profile.id = id;
        profile.name = "Preview test".into();
        profile.inherit_instructions = Some(false);
        profile.instructions = "Test custom text".into();
        profile.permissions.insert("fetch".into(), unum_proto::policy::Decision::Deny);
        profiles.agents.push(profile);
        let saved = app.store.set_agent_profiles(profiles).await?;
        assert_eq!(preview_for(app, Uuid::new_v4(), id).await.unwrap_err().0, StatusCode::FORBIDDEN);
        assert_eq!(preview_for(app, session, Uuid::new_v4()).await.unwrap_err().0, StatusCode::NOT_FOUND);
        let Ok(Json(p)) = preview_for(app, session, id).await else { panic!("preview failed") };
        let draft = app.conversations.draft(None);
        let mut deps = turn_deps(app, &draft, LlmClient::unconfigured(), Some(id)).await?;
        deps.session = Some(session);
        assert_eq!(p.prompt, crate::agent::system_prompt(&deps.turn(&draft)).await?);
        assert_eq!(p.prompt, p.blocks.iter().map(|b| b.text.as_str()).collect::<String>());
        assert!(p.prompt.contains("Test custom text"));
        assert!(p.tools.iter().all(|t| t.name != "fetch" && t.parameters.is_object()));
        assert!(p.tools.iter().any(|t| t.name == "time_now" && t.direct && t.code));
        assert!(p.tools.iter().any(|t| t.name == "runtime_run" && !t.direct && !t.code));
        assert!(
            p.excluded
                .iter()
                .any(|e| e.name == "fetch" && e.reason == unum_proto::agents::ExclusionReason::Policy)
        );
        assert!(!p.bindings.iter().any(|b| b == "fetch"));
        assert!(p.skills.iter().any(|s| s.name == "runtime" && !s.body.contains("<!-- requires:")));
        assert!(p.skills.iter().all(|s| s.name != "fetch"));
        assert!(p.tokens.unwrap() > 0);
        assert_eq!(app.store.agent_profiles().await?, saved);
        app.diagnostics.set(session, false);
        assert_eq!(preview_for(app, session, id).await.unwrap_err().0, StatusCode::FORBIDDEN);
        Ok(())
    }
}
