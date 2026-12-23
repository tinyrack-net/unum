use super::*;
use crate::features::notes::Notes;
use axum::extract::Query;
use unum_proto::features::*;
pub(super) async fn settings(Extension(app): Extension<AppState>, _: Authed) -> ApiResult<FeatureSettings> {
    Ok(Json(app.store.features().await?))
}
pub(super) async fn configure(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(patch): Json<FeaturePatch>,
) -> ApiResult<FeatureSettings> {
    let _guard = app.store.features_lock.lock().await;
    let s = app.store.features().await?.patched(patch);
    app.store.set_features(&s).await?;
    Ok(Json(s))
}
fn scope(app: &UserScope, q: NoteScope) -> Notes<'_> {
    Notes { db: &app.store.db, project: q.project_id }
}
pub(super) async fn search(
    Extension(app): Extension<AppState>,
    _: Authed,
    Query(q): Query<NoteScope>,
    Json(req): Json<SearchNotes>,
) -> ApiResult<Hits> {
    Ok(Json(scope(&app, q).search(req).await.map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e))?))
}
pub(super) async fn read(
    Extension(app): Extension<AppState>,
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
    Extension(app): Extension<AppState>,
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
    Extension(app): Extension<AppState>,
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
