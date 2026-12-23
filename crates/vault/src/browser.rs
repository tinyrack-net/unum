use std::collections::BTreeMap;

use axum::http::StatusCode;
use unum_proto::{
    browser::{BrowserState, FillRequest, FillValues, SiteState},
    vault::SecretKind,
};

use crate::{ApiError, origin_of};
#[derive(Clone)]
pub struct BrowserVault(pub(crate) std::sync::Arc<crate::App>);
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

impl BrowserVault {
    pub fn scoped(&self, owner: uuid::Uuid) -> Self {
        Self(self.0.scoped(owner))
    }

    pub async fn reset(&self) -> Result<(), ApiError> {
        Ok(self.0.store.reset_browser().await?)
    }

    pub async fn fill(&self, req: FillRequest) -> Result<FillValues, ApiError> {
        let app = &self.0;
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
        let get =
            |k: &[&str]| k.iter().find_map(|k| secret.fields.get(*k)).filter(|v| !v.is_empty()).cloned();
        app.store.record_use(req.secret, "browser_fill", &page).await?;
        Ok(FillValues { username: get(&["username", "email", "user"]), password: get(&["password"]) })
    }

    pub async fn get_state(&self, site: &str) -> Result<BrowserState, ApiError> {
        let app = &self.0;
        let origin = site_origin(site)?;
        let Some(id) = app.store.find(SecretKind::BrowserState, &origin).await? else {
            return Ok(BrowserState::default());
        };
        let Some(opened) = app.store.open(id).await? else { return Ok(BrowserState::default()) };
        let state = opened.fields.get("state").and_then(|s| serde_json::from_str(s).ok()).unwrap_or_default();
        Ok(state)
    }

    pub async fn put_state(&self, req: SiteState) -> Result<(), ApiError> {
        let app = &self.0;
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
                            .create(
                                SecretKind::BrowserState,
                                &req.site.to_ascii_lowercase(),
                                &origin,
                                &fields,
                            )
                            .await?;
                    }
                }
            }
        }
        Ok(())
    }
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
