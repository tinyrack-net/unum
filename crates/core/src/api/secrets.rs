use super::*;

pub(super) async fn list_secrets(
    Extension(app): Extension<AppState>,
    _: Authed,
) -> ApiResult<Vec<SecretInfo>> {
    Ok(Json(app.vault.list().await?))
}

pub(super) async fn create_secret(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(req): Json<PutSecret>,
) -> ApiResult<SecretInfo> {
    Ok(Json(app.vault.create(&req).await?))
}

// Check ownership and obvious conflicts before changing any capsule state.
// The Vault repeats the check while holding its own write lock.
async fn check_secret_edit(app: &AppState, id: Uuid, expected: Option<u64>) -> Result<(), ApiError> {
    let current = app.vault.listed(id).await?;
    if expected.is_some_and(|at| at != current.updated_at) {
        return Err(ApiError::new(StatusCode::CONFLICT, "credential changed; reload before editing"));
    }
    Ok(())
}

pub(super) async fn replace_secret(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    axum::extract::Query(edit): axum::extract::Query<SecretEdit>,
    Json(req): Json<PutSecret>,
) -> ApiResult<SecretInfo> {
    check_secret_edit(&app, id, edit.expected_updated_at).await?;
    if req.fields.is_empty() {
        return Ok(Json(app.vault.update_hints(id, &req, edit.expected_updated_at).await?));
    }
    let guard = crate::runtime::access::begin_credential_edit(&app, id).await?;
    let result = app.vault.replace_checked(id, &req, edit.expected_updated_at).await;
    guard.finish(&app, result.is_ok(), false).await?;
    Ok(Json(result?))
}

pub(super) async fn rename_secret(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    axum::extract::Query(edit): axum::extract::Query<SecretEdit>,
    Json(req): Json<RenameSecret>,
) -> ApiResult<SecretInfo> {
    let expected = edit
        .expected_updated_at
        .ok_or_else(|| ApiError::new(StatusCode::BAD_REQUEST, "expected_updated_at is required"))?;
    Ok(Json(app.vault.rename(id, &req.name, expected).await?))
}

pub(super) async fn delete_secret(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    axum::extract::Query(edit): axum::extract::Query<SecretEdit>,
) -> Result<StatusCode, ApiError> {
    check_secret_edit(&app, id, edit.expected_updated_at).await?;
    let guard = crate::runtime::access::begin_credential_edit(&app, id).await?;
    let result = app.vault.delete_checked(id, edit.expected_updated_at).await;
    guard.finish(&app, result.is_ok(), true).await?;
    result?;
    Ok(StatusCode::NO_CONTENT)
}

/// Current bindings, not request history (which may contain sensitive URLs).
pub(super) async fn secret_usage(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<Vec<SecretUsage>> {
    app.vault.listed(id).await?;
    let mut usage = Vec::new();
    for name in app.runtime.capsule_names().await? {
        let access = crate::runtime::access::load(&app, &name).await?;
        if access.credentials.values().any(|c| c.id == Some(id)) {
            usage.push(SecretUsage::Capsule(name));
        }
    }
    for server in app.mcp.list().await? {
        if server.secret_id == Some(id) {
            usage.push(SecretUsage::Mcp(if server.title.is_empty() { server.name } else { server.title }));
        }
    }
    for provider in app.store.llm().await?.providers {
        if provider.credential == Some(id) {
            usage.push(SecretUsage::Provider(provider.name));
        }
    }
    Ok(Json(usage))
}
