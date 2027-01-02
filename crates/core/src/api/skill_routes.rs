use super::*;

#[derive(serde::Serialize, serde::Deserialize)]
pub(super) struct SkillAccessBody {
    access: SkillAccess,
}

pub(super) async fn get_skill_access(
    Extension(app): Extension<AppState>,
    _: Authed,
) -> ApiResult<SkillAccessBody> {
    Ok(Json(SkillAccessBody { access: app.store.skill_access().await }))
}

pub(super) async fn put_skill_access(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(b): Json<SkillAccessBody>,
) -> ApiResult<SkillAccessBody> {
    app.store.set_skill_access(b.access).await?;
    Ok(Json(b))
}

pub(super) async fn list_skills(
    Extension(app): Extension<AppState>,
    _: Authed,
) -> ApiResult<Vec<SkillSummary>> {
    Ok(Json(app.skills.list().await?))
}

pub(super) async fn get_skill(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<Skill> {
    app.skills.get(id).await?.map(Json).ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "no such skill"))
}

pub(super) async fn create_skill(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(req): Json<PutSkill>,
) -> ApiResult<Skill> {
    Ok(Json(app.skills.put(None, req, SkillSource::User).await.map_err(bad_request)?))
}

pub(super) async fn update_skill(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(req): Json<PutSkill>,
) -> ApiResult<Skill> {
    Ok(Json(app.skills.put(Some(id), req, SkillSource::User).await.map_err(bad_request)?))
}

pub(super) async fn set_skill_enabled(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(b): Json<EnabledBody>,
) -> Result<StatusCode, ApiError> {
    if app.skills.set_enabled(id, b.enabled).await? {
        Ok(StatusCode::NO_CONTENT)
    } else {
        Err(ApiError::new(StatusCode::NOT_FOUND, "no such skill"))
    }
}

pub(super) async fn delete_skill(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if app.skills.delete(id, None).await? {
        Ok(StatusCode::NO_CONTENT)
    } else {
        Err(ApiError::new(StatusCode::NOT_FOUND, "no such skill"))
    }
}

/// Body: the zip file itself. An existing skill with the same name is
/// replaced.
pub(super) async fn import_skill(
    Extension(app): Extension<AppState>,
    _: Authed,
    body: axum::body::Bytes,
) -> ApiResult<Skill> {
    let mut req = crate::skills::import_zip(&body).map_err(bad_request)?;
    let existing = app.skills.by_name(&req.name).await?.map(|s| {
        req.revision = Some(s.summary.revision);
        s.summary.id
    });
    Ok(Json(app.skills.put(existing, req, SkillSource::User).await.map_err(bad_request)?))
}

pub(super) async fn export_skill(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<Response, ApiError> {
    let skill =
        app.skills.get(id).await?.ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "no such skill"))?;
    let bytes = crate::skills::export_zip(&skill)?;
    Ok((
        [
            (axum::http::header::CONTENT_TYPE, "application/zip".to_string()),
            (
                axum::http::header::CONTENT_DISPOSITION,
                format!("attachment; filename=\"{}.zip\"", skill.summary.name),
            ),
        ],
        bytes,
    )
        .into_response())
}
