use super::*;

pub(super) async fn list_envs(Extension(app): Extension<AppState>, _: Authed) -> Result<Response, ApiError> {
    Ok(Json(app.hub.all().await?).into_response())
}

pub(super) async fn set_env_details(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
    Json(mut body): Json<unum_proto::hub::EnvDetails>,
) -> Result<Response, ApiError> {
    body.display_name = body.display_name.trim().to_owned();
    body.description = body.description.trim().to_owned();
    if !(1..=80).contains(&body.display_name.chars().count())
        || body.display_name.chars().any(char::is_control)
        || body.description.chars().count() > 1000
    {
        return Err(ApiError::new(
            StatusCode::BAD_REQUEST,
            "Expected a single-line name (1–80 characters) and description (up to 1000 characters)",
        ));
    }
    Ok(Json(app.hub.set_details(&name, body).await?).into_response())
}

pub(super) async fn set_env_enabled(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
    Json(body): Json<unum_proto::hub::EnvEnabled>,
) -> Result<Response, ApiError> {
    Ok(Json(app.hub.set_enabled(&name, &body).await?).into_response())
}

pub(super) async fn create_env(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(req): Json<CreateEnvRequest>,
) -> Result<Response, ApiError> {
    let created = app.hub.create(&req).await?;
    Ok(Json(created).into_response())
}

pub(super) async fn delete_env(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
) -> Result<StatusCode, ApiError> {
    app.hub.delete(&name).await?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(serde::Deserialize)]
pub(super) struct DirQuery {
    path: String,
    limit: Option<usize>,
    #[serde(default)]
    offset: usize,
    #[serde(default)]
    hidden: bool,
}

#[derive(serde::Deserialize)]
pub(super) struct FolderSearch {
    query: String,
    hidden: bool,
    cursor: Option<Uuid>,
}

async fn resolve_home(app: &AppState, env: &unum_proto::hub::EnvInfo) -> Result<String, ApiError> {
    use unum_proto::envd::{Op, OpResult, OpValue};
    if env.wsl.is_some() {
        match app.hub.op(&env.name, &Op::Home).await? {
            OpResult::Ok { value: OpValue::Home { path } } if path.starts_with('/') => return Ok(path),
            OpResult::Err { message } => return Err(ApiError::new(StatusCode::BAD_GATEWAY, message)),
            _ => return Err(ApiError::new(StatusCode::BAD_GATEWAY, "Invalid WSL home")),
        }
    }
    env.home
        .clone()
        .filter(|h| !h.is_empty())
        .ok_or_else(|| ApiError::new(StatusCode::BAD_REQUEST, "Home folder unavailable; check envd"))
}

/// Local MCP launch settings. Pairing an environment already grants shell access.
pub(super) async fn env_mcp(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
) -> ApiResult<unum_proto::envd::LocalMcpConfig> {
    app.hub.mcp_settings(&name).await.map(Json).map_err(hub_error)
}

/// Keep the hub's status (disabled, offline, outdated envd, rejected settings).
fn hub_error(e: anyhow::Error) -> ApiError {
    match env_hub::error_status(&e) {
        Some(status) => ApiError::new(status, format!("{e:#}")),
        None => e.into(),
    }
}

pub(super) async fn update_env_mcp(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
    Json(change): Json<unum_proto::envd::LocalMcpUpdate>,
) -> ApiResult<unum_proto::envd::LocalMcpConfig> {
    app.hub.update_mcp(&name, change).await.map(Json).map_err(hub_error)
}

pub(super) async fn env_home(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
) -> ApiResult<String> {
    let env = app.hub.get(&name).await?;
    Ok(Json(resolve_home(&app, &env).await?))
}

pub(super) async fn search_env_dirs(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
    axum::extract::Query(q): axum::extract::Query<FolderSearch>,
) -> ApiResult<unum_proto::envd::DirectoryPage> {
    use unum_proto::envd::{Op, OpResult, OpValue};
    let env = app.hub.get(&name).await?;
    let root = resolve_home(&app, &env).await?;
    let op = Op::SearchDirs { root, query: q.query, hidden: q.hidden, cursor: q.cursor };
    match app.hub.op(&name, &op).await? {
        OpResult::Ok { value: OpValue::Search(page) } => Ok(Json(page)),
        OpResult::Ok { .. } => Err(ApiError::new(StatusCode::BAD_GATEWAY, "unexpected answer")),
        OpResult::Err { message } => Err(ApiError::new(StatusCode::BAD_REQUEST, message)),
    }
}

/// Folders of a directory in an environment, for choosing a project folder.
pub(super) async fn list_env_dir(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(name): Path<String>,
    axum::extract::Query(q): axum::extract::Query<DirQuery>,
) -> Result<Response, ApiError> {
    use unum_proto::envd::{FolderWindow, Op, OpResult, OpValue};
    let page = q.limit.map(|limit| FolderWindow {
        offset: q.offset,
        limit: limit.clamp(1, FolderWindow::MAX_LIMIT),
        hidden: q.hidden,
    });
    match app.hub.op(&name, &Op::ListDir { path: q.path, page }).await? {
        OpResult::Ok { value: OpValue::Folders(result) } if page.is_some() => {
            Ok(Json(result).into_response())
        }
        OpResult::Ok { value: OpValue::Dir { mut entries } } => {
            entries.retain(|e| e.is_dir);
            if let Some(window) = page {
                // Pre-paging envd ignores the optional window on ListDir.
                let names =
                    entries.into_iter().filter(|e| window.hidden || !e.hidden).map(|e| e.name).collect();
                return Ok(Json(window.select(names)).into_response());
            }
            entries.sort_by_key(|e| e.name.to_lowercase());
            Ok(Json(entries).into_response())
        }
        OpResult::Ok { .. } => Err(ApiError::new(StatusCode::BAD_GATEWAY, "unexpected answer")),
        OpResult::Err { message } => Err(ApiError::new(StatusCode::BAD_REQUEST, message)),
    }
}
