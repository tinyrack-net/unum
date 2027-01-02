use super::*;

pub(super) async fn capsule_library(
    Extension(app): Extension<AppState>,
    _: Authed,
    axum::extract::Query(query): axum::extract::Query<unum_proto::capsules::CapsuleLibraryQuery>,
) -> ApiResult<unum_proto::capsules::CapsuleLibrary> {
    use crate::runtime::capsules::LibraryRequest;
    use unum_proto::capsules::CapsuleLibrary;
    let request = LibraryRequest::try_from(query).map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e))?;
    Ok(Json(match request {
        LibraryRequest::Legacy => CapsuleLibrary::List(app.runtime.capsules().await?),
        LibraryRequest::Tools => CapsuleLibrary::List(app.runtime.tool_capsules().await?),
        LibraryRequest::Page(page) => CapsuleLibrary::Page(app.runtime.capsule_page(page).await?),
    }))
}

pub(super) fn capsule_error(e: anyhow::Error) -> ApiError {
    if e.is::<crate::runtime::capsules::Changed>() {
        ApiError::new(StatusCode::CONFLICT, "Capsule changed; reload")
    } else if e.is::<crate::runtime::refresh::NotGranted>() {
        ApiError::new(StatusCode::FORBIDDEN, "Refresh not permitted")
    } else {
        ApiError::new(StatusCode::BAD_REQUEST, "Capsule unavailable or operation not permitted")
    }
}

// Consent is an explicit owner action, never part of portable source. An
// older client that did not show the warning leaves first-open consent pending.
fn execution_consent(headers: &axum::http::HeaderMap) -> bool {
    headers.get("x-unum-capsule-execution").is_some_and(|v| v == "allow")
}
pub(super) async fn import_capsule(
    headers: axum::http::HeaderMap,
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(source): Json<unum_proto::capsules::CapsuleExport>,
) -> ApiResult<unum_proto::capsules::CapsuleSummary> {
    Ok(Json(app.runtime.import_capsule(source, execution_consent(&headers)).await.map_err(capsule_error)?))
}

pub(super) async fn manage_capsule(
    headers: axum::http::HeaderMap,
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    Json(change): Json<unum_proto::capsules::CapsuleManage>,
) -> Result<Response, ApiError> {
    Ok(
        match app
            .runtime
            .manage_capsule(&id, change, execution_consent(&headers))
            .await
            .map_err(capsule_error)?
        {
            Some(summary) => Json(summary).into_response(),
            None => StatusCode::NO_CONTENT.into_response(),
        },
    )
}

pub(super) async fn capsule_history(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
) -> Result<Response, ApiError> {
    let history = app.runtime.capsule_history(&id).await.map_err(capsule_error)?;
    Ok(([("cache-control", "no-store")], Json(history)).into_response())
}

pub(super) async fn capsule_revision(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    axum::extract::Query(query): axum::extract::Query<unum_proto::capsules::CapsuleRevisionQuery>,
) -> Result<Response, ApiError> {
    let source = app.runtime.capsule_revision(&id, query.revision).await.map_err(capsule_error)?;
    Ok(([("cache-control", "no-store")], Json(source)).into_response())
}

pub(super) async fn capsule_access(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
) -> ApiResult<unum_proto::capsules::CapsuleAccess> {
    crate::runtime::access::load(&app, &id).await.map(Json).map_err(capsule_error)
}

pub(super) async fn set_capsule_access(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    Json(change): Json<unum_proto::capsules::CapsuleAccess>,
) -> ApiResult<unum_proto::capsules::CapsuleAccess> {
    crate::runtime::access::save(&app, &id, change).await.map(Json).map_err(capsule_error)
}

pub(super) async fn capsule_permission(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    Json(change): Json<unum_proto::capsules::CapsulePermission>,
) -> Result<StatusCode, ApiError> {
    app.runtime
        .set_capsule_permission(&id, change, &app.store.policy().await?)
        .await
        .map_err(capsule_error)?;
    Ok(StatusCode::NO_CONTENT)
}

// Always JSON, never reflect guest status, content type, cookies or HTML onto Unum's origin.
pub(super) async fn capsule_browser(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    axum::extract::Query(query): axum::extract::Query<unum_proto::capsules::CapsuleBrowserQuery>,
) -> Result<Response, ApiError> {
    let bundle = app.runtime.capsule_browser(&id, query.revision).await.map_err(capsule_error)?;
    Ok(([("cache-control", "no-store")], Json(bundle)).into_response())
}

pub(super) async fn capsule_browser_http(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
    Path(id): Path<String>,
    Json(input): Json<unum_proto::capsules::CapsuleBridgeInput>,
) -> Result<Response, ApiError> {
    let output =
        Box::pin(app.runtime.browser_http(&app, session.id, &id, input)).await.map_err(capsule_error)?;
    Ok(([("cache-control", "no-store")], Json(output)).into_response())
}
pub(super) async fn capsule_browser_stream(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
    Path(id): Path<String>,
    Json(input): Json<unum_proto::capsules::CapsuleStreamRequest>,
) -> Result<Response, ApiError> {
    let reply = app.runtime.deliveries.pull(&app, session.id, &id, input).await.map_err(|e| {
        if e.is::<crate::runtime::capsules::Changed>() {
            capsule_error(e)
        } else {
            ApiError::new(StatusCode::BAD_GATEWAY, "Response stream unavailable")
        }
    })?;
    Ok(([("cache-control", "no-store")], Json(reply)).into_response())
}

pub(super) async fn capsule_http(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    Json(input): Json<unum_proto::capsules::CapsuleHttpInput>,
) -> ApiResult<unum_proto::capsules::CapsuleHttpOutput> {
    Ok(Json(
        app.runtime
            .capsule_http(
                &app,
                &id,
                input,
                crate::runtime::capsules::Access::Owner(&app.store.policy().await?),
            )
            .await
            .map_err(capsule_error)?,
    ))
}

pub(super) async fn start_refresh(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    Json(input): Json<unum_proto::capsules::RefreshStart>,
) -> ApiResult<unum_proto::capsules::RefreshStatus> {
    let status = crate::runtime::refresh::start(&app, &id, input.revision, input.force).await;
    Ok(Json(status.map_err(capsule_error)?))
}

pub(super) async fn refresh_status(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    axum::extract::Query(query): axum::extract::Query<unum_proto::capsules::CapsuleRevisionQuery>,
) -> Result<Response, ApiError> {
    let status = crate::runtime::refresh::status(&app, &id, query.revision).await.map_err(capsule_error)?;
    Ok(([("cache-control", "no-store")], Json(status)).into_response())
}

pub(super) async fn cancel_refresh(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    axum::extract::Query(query): axum::extract::Query<unum_proto::capsules::CapsuleRevisionQuery>,
) -> Result<StatusCode, ApiError> {
    crate::runtime::refresh::cancel(&app, &id, query.revision).await.map_err(capsule_error)?;
    Ok(StatusCode::NO_CONTENT)
}

pub(super) async fn run_capsule(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<String>,
    Json(input): Json<unum_proto::capsules::CapsuleInput>,
) -> ApiResult<unum_proto::capsules::CapsuleView> {
    Ok(Json(
        app.runtime.run_capsule(&app, &id, input, &app.store.policy().await?).await.map_err(capsule_error)?,
    ))
}

pub(super) async fn list_capsules(Extension(app): Extension<AppState>, _: Authed) -> ApiResult<Vec<String>> {
    Ok(Json(app.runtime.schedulable_capsules().await?))
}
pub(super) async fn capsule_info(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
) -> ApiResult<serde_json::Value> {
    Ok(Json(app.runtime.capsule_info(&name).await.map_err(bad_request)?))
}
pub(super) async fn put_capsule_sources(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
    Json(req): Json<unum_proto::runtime::PutCapsuleSources>,
) -> Result<StatusCode, ApiError> {
    app.runtime.save_sources(&name, req).await.map_err(bad_request)?;
    Ok(StatusCode::NO_CONTENT)
}
pub(super) async fn uninstall_capsule(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
) -> Result<StatusCode, ApiError> {
    app.runtime.remove_capsule(&name).await.map_err(bad_request)?;
    Ok(StatusCode::NO_CONTENT)
}
