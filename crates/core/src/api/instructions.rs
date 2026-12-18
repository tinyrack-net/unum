use super::*;
use agent_proto::instructions::{Diagnostics, Instructions, Prompt};

pub(super) fn routes() -> Router<AppState> {
    Router::new()
        .route("/settings/instructions", get(read).put(save))
        .route("/diagnostics", axum::routing::put(enable))
        .route("/conversations/{id}/prompt", get(last))
        .route("/conversations/{id}/prompt/preview", get(preview))
        .layer(axum::middleware::map_response(|mut response: Response| async move {
            response
                .headers_mut()
                .insert(axum::http::header::CACHE_CONTROL, axum::http::HeaderValue::from_static("no-store"));
            response
        }))
}
async fn read(State(app): State<AppState>, _: Authed) -> ApiResult<Instructions> {
    Ok(Json(app.store.instructions().await?))
}
async fn save(
    State(app): State<AppState>,
    _: Authed,
    Json(value): Json<Instructions>,
) -> ApiResult<Instructions> {
    app.store.set_instructions(&value).await.map_err(bad_request)?;
    Ok(Json(value))
}
async fn enable(State(app): State<AppState>, Authed(s): Authed, Json(d): Json<Diagnostics>) -> StatusCode {
    app.diagnostics.set(s.id, d.enabled);
    StatusCode::NO_CONTENT
}
async fn conversation(app: &App, s: Uuid, id: Uuid) -> Result<Arc<Conversation>, ApiError> {
    if !app.diagnostics.enabled(s) {
        return Err(ApiError::new(StatusCode::FORBIDDEN, "Diagnostics disabled"));
    }
    app.conversations
        .get(id)
        .await
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "Conversation not found"))
}
async fn last(
    State(app): State<AppState>,
    Authed(s): Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<Option<Prompt>> {
    conversation(&app, s.id, id).await?;
    Ok(Json(app.diagnostics.latest(s.id, id)))
}
async fn preview(State(app): State<AppState>, Authed(s): Authed, Path(id): Path<Uuid>) -> ApiResult<Prompt> {
    let conv = conversation(&app, s.id, id).await?;
    let settings = app.store.llm().await?;
    let (provider, model) = match conv.selection() {
        ModelSelection::Default => (settings.default_id, None),
        ModelSelection::Pinned { provider, model, .. } => (provider, Some(model)),
    };
    // Only model identity is needed for token estimation. Do not load credentials into the client.
    let default = if provider.is_nil() {
        settings.setup.map(|p| p.model)
    } else {
        settings.providers.into_iter().find(|p| p.id == provider).map(|p| p.model)
    }
    .ok_or_else(|| ApiError::new(StatusCode::CONFLICT, "Provider removed"))?;
    let llm = LlmClient::new(String::new(), None, model.unwrap_or(default));
    let deps = turn_deps(&app, &conv, llm, s.id).await?;
    let prompt = crate::agent::preview(&deps.turn(&conv)).await?;
    if !app.diagnostics.enabled(s.id) {
        return Err(ApiError::new(StatusCode::FORBIDDEN, "Diagnostics disabled"));
    }
    Ok(Json(prompt))
}
