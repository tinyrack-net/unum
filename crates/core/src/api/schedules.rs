use super::*;
use crate::scheduler as s;
use agent_proto::schedules::*;
pub(super) async fn unread(State(a): State<AppState>, _: Authed) -> ApiResult<i64> {
    let count = sqlx::query_scalar("SELECT count(*) FROM scheduled_runs WHERE unread=1")
        .fetch_one(&a.store.db.pool)
        .await
        .map_err(anyhow::Error::from)?;
    Ok(Json(count))
}
fn invalid(e: anyhow::Error) -> ApiError {
    ApiError::new(StatusCode::BAD_REQUEST, e)
}
pub(super) async fn index(State(a): State<AppState>, _: Authed) -> ApiResult<Index> {
    let db = &a.store.db;
    Ok(Json(Index { settings: s::settings(db).await?, tasks: s::list(db).await? }))
}
pub(super) async fn configure(
    State(a): State<AppState>,
    _: Authed,
    Json(settings): Json<Settings>,
) -> ApiResult<Settings> {
    s::configure(&a.store.db, &settings).await?;
    Ok(Json(settings))
}
pub(super) async fn preview(_: Authed, Json(t): Json<Trigger>) -> ApiResult<Vec<i64>> {
    Ok(Json(s::preview(&t).map_err(invalid)?))
}
pub(super) async fn create(
    State(a): State<AppState>,
    _: Authed,
    Json(mut d): Json<Definition>,
) -> ApiResult<Uuid> {
    let next = s::validate(&a, &mut d).await.map_err(invalid)?;
    Ok(Json(s::create(&a.store.db, &d, next).await?))
}
pub(super) async fn change(
    State(a): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(req): Json<Change>,
) -> ApiResult<Uuid> {
    s::change(&a, id, req).await.map_err(invalid)?;
    Ok(Json(id))
}
pub(super) async fn history(
    State(a): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    axum::extract::Query(q): axum::extract::Query<History>,
) -> ApiResult<Vec<Run>> {
    Ok(Json(s::history(&a.store.db, id, q.offset.unwrap_or_default()).await?))
}
