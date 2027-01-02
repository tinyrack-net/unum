use super::*;

pub(super) async fn list_projects(
    Extension(app): Extension<AppState>,
    _: Authed,
    axum::extract::Query(query): axum::extract::Query<unum_proto::client::ProjectPageQuery>,
) -> Result<Response, ApiError> {
    if query.limit.is_none() && query.cursor.is_none() {
        return Ok(Json(app.projects.list().await?).into_response());
    }
    let page = crate::projects::ProjectRequest::try_from(query)
        .map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e))?;
    Ok(Json(app.projects.page(page).await?).into_response())
}

pub(super) async fn project_conversation_count(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<i64> {
    Ok(Json(app.conversations.project_count(id).await?))
}

pub(super) async fn get_project(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<Json<Project>, ApiError> {
    app.projects
        .get(id)
        .await?
        .map(Json)
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "no such project"))
}

pub(super) async fn create_project(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(req): Json<PutProject>,
) -> Result<Json<Project>, ApiError> {
    app.projects
        .create(&app.hub, &req)
        .await
        .map(Json)
        .map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, format!("{e:#}")))
}

pub(super) async fn rename_project(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(req): Json<PutProject>,
) -> Result<Json<Project>, ApiError> {
    match app.projects.rename(id, &req.name).await {
        Ok(Some(p)) => Ok(Json(p)),
        Ok(None) => Err(ApiError::new(StatusCode::NOT_FOUND, "no such project")),
        Err(e) => Err(ApiError::new(StatusCode::BAD_REQUEST, format!("{e:#}"))),
    }
}

/// Deletes the project and its conversations. Files in the folder are not
/// touched.
pub(super) async fn delete_project(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if !app.projects.delete(id).await? {
        return Err(ApiError::new(StatusCode::NOT_FOUND, "no such project"));
    }
    for cid in app.conversations.project_ids(id).await? {
        app.conversations.delete(cid).await?;
        app.browsers.close(cid).await;
    }
    app.conversations.delete_project_archives(id).await?;
    let _ = app.archives().send(());
    Ok(StatusCode::NO_CONTENT)
}
