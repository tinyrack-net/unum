use super::*;
use unum_proto::agents::AgentProfiles;
use unum_proto::instructions::Diagnostics;

pub(super) fn routes() -> Router {
    Router::new()
        .route("/agents", get(read).put(save))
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
