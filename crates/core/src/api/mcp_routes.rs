use super::*;

#[derive(serde::Serialize, serde::Deserialize)]
pub(super) struct McpAccessBody {
    access: McpAccess,
}

pub(super) async fn get_mcp_access(
    Extension(app): Extension<AppState>,
    _: Authed,
) -> ApiResult<McpAccessBody> {
    Ok(Json(McpAccessBody { access: app.store.mcp_access().await }))
}

pub(super) async fn put_mcp_access(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(b): Json<McpAccessBody>,
) -> ApiResult<McpAccessBody> {
    app.store.set_mcp_access(b.access).await?;
    Ok(Json(b))
}

fn not_found_mcp() -> ApiError {
    ApiError::new(StatusCode::NOT_FOUND, "no such server")
}

pub(super) async fn list_mcp(Extension(app): Extension<AppState>, _: Authed) -> ApiResult<Vec<McpServer>> {
    Ok(Json(app.mcp.list().await?))
}

pub(super) async fn get_mcp(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<McpServer> {
    app.mcp.get(id).await?.map(Json).ok_or_else(not_found_mcp)
}

pub(super) async fn create_mcp(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(req): Json<PutMcpServer>,
) -> ApiResult<McpServer> {
    Ok(Json(app.mcp.create(req, "user").await.map_err(bad_request)?))
}

pub(super) async fn delete_mcp(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if app.mcp.delete(id).await? { Ok(StatusCode::NO_CONTENT) } else { Err(not_found_mcp()) }
}

pub(super) async fn set_mcp_enabled(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(b): Json<EnabledBody>,
) -> ApiResult<McpServer> {
    if !app.mcp.set_enabled(id, b.enabled).await? {
        return Err(not_found_mcp());
    }
    app.mcp.get(id).await?.map(Json).ok_or_else(not_found_mcp)
}

#[derive(serde::Deserialize)]
pub(super) struct TokenBody {
    token: String,
}

/// The token goes to the vault; nothing comes back but the server.
pub(super) async fn set_mcp_token(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(b): Json<TokenBody>,
) -> ApiResult<McpServer> {
    app.mcp.set_token(id, b.token.trim()).await.map_err(bad_request)?;
    app.mcp.get(id).await?.map(Json).ok_or_else(not_found_mcp)
}

pub(super) async fn refresh_mcp(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<McpServer> {
    app.mcp.refresh_tools(id).await;
    app.mcp.get(id).await?.map(Json).ok_or_else(not_found_mcp)
}

/// Starts an OAuth sign-in. The redirect URI is derived from the address the
/// client used to reach this server.
pub(super) async fn connect_mcp(
    Extension(app): Extension<AppState>,
    _: Authed,
    headers: axum::http::HeaderMap,
    Path(id): Path<Uuid>,
) -> ApiResult<McpConnect> {
    if let Some(base) = public_base(&headers) {
        app.mcp.set_public_url(&base);
    }
    let url = app.mcp.start_oauth(id).await.map_err(bad_request)?;
    Ok(Json(McpConnect { authorize_url: url }))
}

/// `scheme://host[:port]` the client used, from forwarding or Host headers.
fn public_base(headers: &axum::http::HeaderMap) -> Option<String> {
    let get = |k: &str| headers.get(k).and_then(|v| v.to_str().ok()).map(str::to_string);
    if let Some(origin) = get("origin").filter(|o| o.starts_with("http")) {
        return Some(origin);
    }
    let host = get("x-forwarded-host").or_else(|| get("host"))?;
    let proto = get("x-forwarded-proto").unwrap_or_else(|| "http".into());
    Some(format!("{proto}://{host}"))
}

/// Where the authorization server sends the browser back. Finishes the
/// sign-in in the vault and shows a page that tells the app it is done.
pub(super) async fn oauth_callback(
    Extension(app): Extension<AppState>,
    axum::extract::Query(q): axum::extract::Query<unum_proto::vault::OAuthFinish>,
) -> Response {
    let Some(owner) = app.mcp.pending_owner(&q.state).await else {
        return StatusCode::BAD_REQUEST.into_response();
    };
    let app = app.for_owner(owner);
    if !app.is_active() {
        return StatusCode::FORBIDDEN.into_response();
    }
    let (ok, message) = match app.mcp.finish_oauth(q).await {
        Ok(s) => (true, format!("{} is connected.", s.title)),
        Err(e) => (false, format!("{e:#}")),
    };
    let message = html_escape(&message);
    let status = if ok { "connected" } else { "failed" };
    // The page tells the opener (the app in another tab) and closes itself
    // when it can; otherwise the user closes it.
    axum::response::Html(format!(
        "<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'>\
         <title>Unum</title><body style='font-family:system-ui;padding:2rem;background:#0b0b0b;color:#eee'>\
         <p>{message}</p><p>You can close this window.</p>\
         <script>try{{window.opener&&window.opener.postMessage({{type:'unum-oauth',status:'{status}'}},'*')}}catch(e){{}}\
         setTimeout(function(){{window.close()}},800)</script>"
    ))
    .into_response()
}

fn html_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}
