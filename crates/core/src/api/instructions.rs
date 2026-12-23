use super::*;
use unum_proto::agents::AgentProfiles;
use unum_proto::instructions::{Diagnostics, Instructions, Prompt};

pub(super) fn routes() -> Router {
    Router::new()
        .route("/agents", get(read).put(save))
        .route("/diagnostics", axum::routing::put(enable))
        .route("/diagnostics/prompt", get(preview))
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
async fn preview(Extension(app): Extension<AppState>, Authed(s): Authed) -> ApiResult<Prompt> {
    let check = || {
        if app.diagnostics.enabled(s.id) {
            Ok(())
        } else {
            Err(ApiError::new(StatusCode::FORBIDDEN, "Diagnostics disabled"))
        }
    };
    check()?;
    // As with new-chat token estimation, this draft is never registered or persisted.
    let draft = app.conversations.draft(None);
    let llm = LlmClient::new(String::new(), None, String::new());
    let mut deps = turn_deps(&app, &draft, llm, None).await?;
    deps.instructions = Instructions::default();
    let text = crate::agent::preview(&deps.turn(&draft)).await?;
    check()?;
    Ok(Json(Prompt { text }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn replacement_returns_new_revision_and_distinguishes_conflicts() -> anyhow::Result<()> {
        let store = Store::new(crate::db::Db::connect("sqlite::memory:").await?);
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
}
