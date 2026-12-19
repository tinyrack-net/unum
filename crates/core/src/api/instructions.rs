use super::*;
use unum_proto::instructions::{Diagnostics, Instructions, Prompt};

pub(super) fn routes() -> Router<AppState> {
    Router::new()
        .route("/settings/instructions", get(read).put(save))
        .route("/diagnostics", axum::routing::put(enable))
        .route("/diagnostics/prompt", get(preview))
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
async fn preview(State(app): State<AppState>, Authed(s): Authed) -> ApiResult<Prompt> {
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
    let deps = turn_deps_with_instructions(&app, &draft, llm, Instructions::default()).await?;
    let text = crate::agent::preview(&deps.turn(&draft)).await?;
    check()?;
    Ok(Json(Prompt { text }))
}
