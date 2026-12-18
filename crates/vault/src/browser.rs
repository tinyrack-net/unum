//! Endpoints for browser-hub, behind their own token (`VAULT_BROWSER_TOKEN`).
//! core's token cannot reach them, and this token reaches nothing else.
//!
//! * `POST /browser/fill`: the values for a sign-in form on an origin. This
//!   is the only place a secret value leaves the vault, and only toward the
//!   browser that types it into a page of the secret's own origin.
//! * `GET/PUT /browser/state`: sealed sign-in state (cookies, local storage)
//!   per site, so browser containers can stay stateless.

use std::collections::BTreeMap;

use agent_proto::{
    browser::{BrowserState, FillRequest, FillValues, SiteState},
    vault::SecretKind,
};
use axum::{
    Json,
    extract::{Query, State},
    http::{HeaderMap, StatusCode},
};
use serde::Deserialize;
use subtle::ConstantTimeEq;

use crate::{ApiError, AppState, origin_of};

pub(super) fn authorize(app: &crate::App, headers: &HeaderMap) -> Result<(), ApiError> {
    let given = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .unwrap_or("");
    match &app.browser_token {
        Some(t) if !given.is_empty() && bool::from(given.as_bytes().ct_eq(t.as_bytes())) => Ok(()),
        _ => Err(ApiError(StatusCode::UNAUTHORIZED, "unauthorized".into())),
    }
}

pub async fn fill(
    State(app): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<FillRequest>,
) -> Result<Json<FillValues>, ApiError> {
    authorize(&app, &headers)?;
    let Some(secret) = app.store.open(req.secret).await? else { return Err(crate::not_found()) };
    if secret.kind != SecretKind::Login {
        return Err(ApiError(StatusCode::FORBIDDEN, "only sign-in secrets can fill a page".into()));
    }
    let page =
        origin_of(&req.origin).ok_or_else(|| ApiError(StatusCode::BAD_REQUEST, "bad origin".into()))?;
    if page != secret.origin {
        return Err(ApiError(
            StatusCode::FORBIDDEN,
            format!("this sign-in is for {} and cannot be used on {page}", secret.origin),
        ));
    }
    let get = |k: &[&str]| k.iter().find_map(|k| secret.fields.get(*k)).filter(|v| !v.is_empty()).cloned();
    app.store.record_use(req.secret, "browser_fill", &page).await?;
    Ok(Json(FillValues { username: get(&["username", "email", "user"]), password: get(&["password"]) }))
}

#[derive(Deserialize)]
pub struct SiteQuery {
    site: String,
}

fn site_origin(site: &str) -> Result<String, ApiError> {
    let ok = !site.is_empty()
        && site.len() <= 253
        && site.chars().all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '-')
        && !site.starts_with('.');
    if !ok {
        return Err(ApiError(StatusCode::BAD_REQUEST, "bad site".into()));
    }
    Ok(format!("https://{}", site.to_ascii_lowercase()))
}

pub async fn get_state(
    State(app): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<SiteQuery>,
) -> Result<Json<BrowserState>, ApiError> {
    authorize(&app, &headers)?;
    let origin = site_origin(&q.site)?;
    let Some(id) = app.store.find(SecretKind::BrowserState, &origin).await? else {
        return Ok(Json(BrowserState::default()));
    };
    let Some(opened) = app.store.open(id).await? else { return Ok(Json(BrowserState::default())) };
    let state = opened.fields.get("state").and_then(|s| serde_json::from_str(s).ok()).unwrap_or_default();
    Ok(Json(state))
}

pub async fn put_state(
    State(app): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<SiteState>,
) -> Result<StatusCode, ApiError> {
    authorize(&app, &headers)?;
    let origin = site_origin(&req.site)?;
    let empty = req.state.cookies.is_empty() && req.state.local_storage.is_empty();
    let existing = app.store.find(SecretKind::BrowserState, &origin).await?;
    match (existing, empty) {
        (Some(id), true) => {
            app.store.delete(id).await?;
        }
        (None, true) => {}
        (existing, false) => {
            let fields = BTreeMap::from([(
                "state".to_string(),
                serde_json::to_string(&req.state).map_err(anyhow::Error::from)?,
            )]);
            match existing {
                Some(id) => app.store.update_fields(id, SecretKind::BrowserState, &fields).await?,
                None => {
                    app.store
                        .create(SecretKind::BrowserState, &req.site.to_ascii_lowercase(), &origin, &fields)
                        .await?;
                }
            }
        }
    }
    Ok(StatusCode::NO_CONTENT)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sites_are_checked() {
        assert_eq!(site_origin("github.com").ok().as_deref(), Some("https://github.com"));
        assert!(site_origin("evil.com/x").is_err());
        assert!(site_origin("").is_err());
    }
}
