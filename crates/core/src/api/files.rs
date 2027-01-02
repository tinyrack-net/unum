use super::*;

#[derive(serde::Deserialize)]
pub(super) struct UploadQuery {
    name: String,
}
// Typed, in-process calls only. No URI, query string, headers or bearer extraction.
pub(crate) async fn connect_upload(
    scope: AppState,
    session: Session,
    name: String,
    data: Vec<u8>,
) -> Response {
    upload_attachment(
        Extension(scope),
        Authed(session),
        axum::extract::Query(UploadQuery { name }),
        data.into(),
    )
    .await
    .into_response()
}

pub(crate) async fn connect_discard(scope: AppState, session: Session, id: Uuid) -> Response {
    discard_attachment(Extension(scope), Authed(session), Path(id)).await.into_response()
}

pub(super) async fn upload_attachment(
    Extension(app): Extension<AppState>,
    _: Authed,
    axum::extract::Query(q): axum::extract::Query<UploadQuery>,
    data: axum::body::Bytes,
) -> ApiResult<unum_proto::client::Attachment> {
    app.attachments.upload(&q.name, data.to_vec()).await.map(Json).map_err(upload_error)
}

fn upload_error(error: anyhow::Error) -> ApiError {
    match error.downcast_ref::<crate::attachments::InvalidUpload>() {
        Some(input) => ApiError::new(StatusCode::BAD_REQUEST, input),
        None => ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "File upload failed."),
    }
}

#[test]
fn upload_errors_only_expose_input_validation() {
    let invalid = crate::attachments::InvalidUpload("The file is empty.".into());
    let error = upload_error(invalid.into());
    assert_eq!(error.0, StatusCode::BAD_REQUEST);
    assert_eq!(error.1, "The file is empty.");
    let error = upload_error(anyhow::anyhow!("private database diagnostic"));
    assert_eq!(error.0, StatusCode::INTERNAL_SERVER_ERROR);
    assert_eq!(error.1, "File upload failed.");
}

pub(super) async fn download_attachment(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    headers: axum::http::HeaderMap,
) -> Result<Response, ApiError> {
    let a = app
        .attachments
        .find(id)
        .await?
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "no such attachment"))?;
    Ok(app.attachments.stream(&a, &headers).await?)
}
pub(super) async fn attachment_thumbnail(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<Response, ApiError> {
    use axum::http::header;
    let png = app
        .attachments
        .thumbnail(id, Some(&app.browsers))
        .await
        .map_err(|_| ApiError::new(StatusCode::NOT_FOUND, "thumbnail unavailable"))?;
    Ok((
        [
            (header::CONTENT_TYPE, "image/png"),
            (header::CONTENT_DISPOSITION, "attachment"),
            (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
            (header::CACHE_CONTROL, "private, no-store"),
        ],
        png,
    )
        .into_response())
}

pub(super) async fn discard_attachment(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    app.attachments.discard(id).await?;
    Ok(StatusCode::NO_CONTENT)
}
pub(super) async fn conversation_files(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    axum::extract::Query(q): axum::extract::Query<unum_proto::client::GalleryQuery>,
) -> ApiResult<unum_proto::client::GalleryPage> {
    let page = crate::attachments::GalleryRequest::new(id, q).map_err(bad_request)?;
    Ok(Json(app.attachments.gallery_page(page).await?))
}

pub(super) async fn file_detail(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<unum_proto::client::FileTransfer> {
    app.attachments
        .file_detail(id)
        .await?
        .map(Json)
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "no such file"))
}

pub(super) async fn file_timeline(
    Extension(app): Extension<AppState>,
    _: Authed,
    axum::extract::Query(q): axum::extract::Query<unum_proto::client::FileTimelineQuery>,
) -> ApiResult<unum_proto::client::FileTimeline> {
    let page = crate::attachments::TimelineRequest::new(q).map_err(bad_request)?;
    Ok(Json(app.attachments.timeline_page(page).await?))
}
pub(super) async fn file_retention(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(policy): Json<unum_proto::client::FileRetention>,
) -> Result<StatusCode, ApiError> {
    app.attachments.set_days(policy.days).await.map_err(bad_request)?;
    Ok(StatusCode::NO_CONTENT)
}
pub(super) async fn keep_file(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(request): Json<unum_proto::client::FileKeep>,
) -> Result<StatusCode, ApiError> {
    app.attachments.keep(id, request.kept).await.map_err(bad_request)?;
    Ok(StatusCode::NO_CONTENT)
}
pub(super) async fn remove_file(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    app.attachments.remove(id).await.map_err(bad_request)?;
    Ok(StatusCode::NO_CONTENT)
}
