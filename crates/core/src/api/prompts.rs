//! Texts inserted into the system prompt of every agent of the account.
use super::*;
use axum::extract::rejection::JsonRejection;
use unum_proto::prompts::{MAX_CONTENT_CHARS, PromptBlocks, PutPromptBlocks};

/// Every block at its limit, in four-byte characters, with room for JSON escapes.
pub(super) const MAX_BODY: usize = 128 * MAX_CONTENT_CHARS * 4;

pub(super) async fn read(Extension(app): Extension<AppState>, _: Authed) -> ApiResult<PromptBlocks> {
    Ok(Json(app.store.prompts().await?.view()))
}

/// Discards every edit and custom text of the account.
pub(super) async fn reset(Extension(app): Extension<AppState>, _: Authed) -> ApiResult<PromptBlocks> {
    Ok(Json(app.store.reset_prompts().await?.view()))
}

pub(super) async fn save(
    Extension(app): Extension<AppState>,
    _: Authed,
    body: Result<Json<PutPromptBlocks>, JsonRejection>,
) -> ApiResult<PromptBlocks> {
    let Json(value) = body.map_err(|e| match e.status() {
        StatusCode::UNPROCESSABLE_ENTITY => ApiError::new(StatusCode::BAD_REQUEST, e.body_text()),
        status => ApiError::new(status, e.body_text()),
    })?;
    let saved = app.store.set_prompts(value).await.map_err(|e| {
        if e.is::<crate::store::PromptRevisionConflict>() {
            ApiError::new(StatusCode::CONFLICT, e)
        } else if e.is::<sqlx::Error>() || e.is::<serde_json::Error>() {
            e.into()
        } else {
            ApiError::new(StatusCode::BAD_REQUEST, format!("{e:#}"))
        }
    })?;
    Ok(Json(saved.view()))
}
