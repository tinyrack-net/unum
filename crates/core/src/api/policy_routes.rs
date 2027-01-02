use super::*;

pub(super) async fn get_policy(
    Extension(app): Extension<AppState>,
    _: Authed,
) -> ApiResult<crate::policy::Policy> {
    Ok(Json(app.store.policy().await?))
}

/// Every permission the owner can set, including tools that are unavailable now.
pub(super) async fn policy_tools(
    Extension(app): Extension<AppState>,
    _: Authed,
) -> ApiResult<Vec<unum_proto::policy::PolicyTool>> {
    Ok(Json(crate::policy::catalog::list(&app).await?))
}

pub(super) async fn put_policy(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(policy): Json<crate::policy::Policy>,
) -> ApiResult<crate::policy::Policy> {
    let saved = app.store.set_policy(policy).await.map_err(bad_request)?;
    app.runtime.changed();
    Ok(Json(saved))
}
