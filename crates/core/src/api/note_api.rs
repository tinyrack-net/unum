use super::*;
use crate::features::notes::Notes;
use agent_proto::features::*;
use axum::extract::Query;
pub(super) async fn settings(State(app): State<AppState>, _: Authed) -> ApiResult<FeatureSettings> {
    Ok(Json(app.store.features().await?))
}
pub(super) async fn configure(
    State(app): State<AppState>,
    _: Authed,
    Json(patch): Json<FeaturePatch>,
) -> ApiResult<FeatureSettings> {
    // Older clients PUT only notes. Merge both methods under the same lock.
    let _guard = app.store.features_lock.lock().await;
    let s =
        app.store.features().await?.patched(patch).map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e))?;
    app.store.set_features(&s).await?;
    app.store.subagents.refresh(&s.subagents);
    Ok(Json(s))
}
fn scope(app: &App, q: NoteScope) -> Notes<'_> {
    Notes { db: &app.store.db, project: q.project_id }
}
pub(super) async fn search(
    State(app): State<AppState>,
    _: Authed,
    Query(q): Query<NoteScope>,
    Json(req): Json<SearchNotes>,
) -> ApiResult<Hits> {
    Ok(Json(scope(&app, q).search(req).await.map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e))?))
}
pub(super) async fn read(
    State(app): State<AppState>,
    _: Authed,
    Query(q): Query<NoteScope>,
    Path(id): Path<Uuid>,
) -> ApiResult<Note> {
    Ok(Json(
        scope(&app, q)
            .read(id)
            .await?
            .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "Note not found"))?,
    ))
}
fn conflict() -> ApiError {
    ApiError::new(StatusCode::CONFLICT, "Note changed or unavailable. Reopen it before retrying.")
}
pub(super) async fn write(
    State(app): State<AppState>,
    _: Authed,
    Query(q): Query<NoteScope>,
    Json(req): Json<WriteNote>,
) -> ApiResult<Note> {
    Ok(Json(
        scope(&app, q)
            .write(req)
            .await
            .map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e))?
            .ok_or_else(conflict)?,
    ))
}
pub(super) async fn delete(
    State(app): State<AppState>,
    _: Authed,
    Query(q): Query<NoteScope>,
    Path(id): Path<Uuid>,
) -> ApiResult<bool> {
    let rev = q.revision.ok_or_else(conflict)?;
    if !scope(&app, q).delete(id, rev).await? {
        return Err(conflict());
    }
    Ok(Json(true))
}
