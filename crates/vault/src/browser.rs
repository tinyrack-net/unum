use std::collections::BTreeMap;

use axum::http::StatusCode;
use unum_proto::{
    browser::{BrowserState, FillRequest, FillValues, SiteState},
    vault::SecretKind,
};
use uuid::Uuid;

use crate::{ApiError, origin_of};
#[derive(Clone)]
pub struct BrowserVault(pub(crate) std::sync::Arc<crate::App>, pub(crate) Option<String>);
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
    pub fn scoped(&self, owner: Uuid) -> Self {
        Self(self.0.scoped(owner), None)
    }

    // An internal namespace, not a host: impossible to collide with legacy https:// keys.
    fn state_key(&self, site: &str) -> Result<String, ApiError> {
        let origin = site_origin(site)?;
        Ok(match self.1.as_deref() {
            None | Some("default") => origin,
            Some(name) => format!("profile:{name}:{origin}"),
        })
    }
    pub fn profile(&self, name: &str) -> Self {
        Self(self.0.clone(), Some(name.to_owned()))
    }
    const INDEX: &'static str = "browser:profiles";
    pub async fn profiles(&self) -> Result<BTreeMap<String, Vec<Uuid>>, ApiError> {
        let store = &self.0.store;
        let mut map: BTreeMap<String, Vec<Uuid>> =
            if let Some(id) = store.find(SecretKind::BrowserState, Self::INDEX).await? {
                let entry = store.open(id).await?.ok_or_else(crate::not_found)?;
                serde_json::from_str(entry.fields.get("profiles").ok_or_else(crate::not_found)?)
                    .map_err(anyhow::Error::from)?
            } else {
                Default::default()
            };
        map.entry("default".into()).or_default();
        Ok(map)
    }
    fn index_fields(map: &BTreeMap<String, Vec<Uuid>>) -> Result<BTreeMap<String, String>, ApiError> {
        Ok(BTreeMap::from([(
            "profiles".to_string(),
            serde_json::to_string(map).map_err(anyhow::Error::from)?,
        )]))
    }
    pub async fn save_profiles(&self, map: &BTreeMap<String, Vec<Uuid>>) -> Result<(), ApiError> {
        let fields = Self::index_fields(map)?;
        let store = &self.0.store;
        if let Some(id) = store.find(SecretKind::BrowserState, Self::INDEX).await? {
            store.update_fields(id, SecretKind::BrowserState, &fields).await?;
        } else {
            store.create(SecretKind::BrowserState, "Profiles", Self::INDEX, &fields).await?;
        }
        Ok(())
    }
    pub async fn rename_profile(&self, old: &str, new: &str) -> Result<(), ApiError> {
        if old == "default"
            || new == "default"
            || new.is_empty()
            || new.chars().count() > 32
            || !new.chars().all(|c| c.is_alphanumeric() || matches!(c, '-' | '_'))
        {
            return Err(ApiError(StatusCode::BAD_REQUEST, "invalid or protected profile".into()));
        }
        let mut map = self.profiles().await?;
        if map.contains_key(new) {
            return Err(ApiError(StatusCode::CONFLICT, "profile already exists".into()));
        }
        let links = map.remove(old).ok_or_else(crate::not_found)?;
        map.insert(new.to_owned(), links);
        let store = &self.0.store;
        let id = store.find(SecretKind::BrowserState, Self::INDEX).await?.ok_or_else(crate::not_found)?;
        Ok(store.rename_profile(id, &Self::index_fields(&map)?, old, new).await?)
    }

    pub async fn unlink_login(&self, profile: &str, id: Uuid) -> Result<(), ApiError> {
        let mut map = self.profiles().await?;
        let links = map.get_mut(profile).ok_or_else(crate::not_found)?;
        if !links.contains(&id) {
            return Err(crate::not_found());
        }
        links.retain(|link| *link != id);
        self.save_profiles(&map).await
    }

    pub async fn remove_profile(&self, name: &str) -> Result<(), ApiError> {
        let mut map = self.profiles().await?;
        if name == "default" || map.remove(name).is_none() {
            return Err(crate::not_found());
        }
        self.purge_profile(name, Some(&map)).await
    }
    pub async fn reset_profile(&self, name: &str, unlink: bool) -> Result<(), ApiError> {
        let mut map = self.profiles().await?;
        let links = map.get_mut(name).ok_or_else(crate::not_found)?;
        let update = unlink && !links.is_empty();
        links.clear();
        self.purge_profile(name, update.then_some(&map)).await
    }
    async fn purge_profile(
        &self,
        name: &str,
        updated: Option<&BTreeMap<String, Vec<Uuid>>>,
    ) -> Result<(), ApiError> {
        let store = &self.0.store;
        let index = if let Some(map) = updated {
            let id = store.find(SecretKind::BrowserState, Self::INDEX).await?.ok_or_else(crate::not_found)?;
            Some((id, Self::index_fields(map)?))
        } else {
            None
        };
        Ok(store.purge_profile(name, index).await?)
    }
    pub async fn reset(&self) -> Result<(), ApiError> {
        Ok(self.0.store.reset_browser().await?)
    }

    pub async fn fill(&self, req: FillRequest) -> Result<FillValues, ApiError> {
        if let Some(profile) = &self.1
            && !self.profiles().await?.get(profile).is_some_and(|links| links.contains(&req.secret))
        {
            return Err(ApiError(StatusCode::FORBIDDEN, "login not linked to profile".into()));
        }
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
        let origin = self.state_key(site)?;
        let Some(id) = app.store.find(SecretKind::BrowserState, &origin).await? else {
            return Ok(BrowserState::default());
        };
        let Some(opened) = app.store.open(id).await? else { return Ok(BrowserState::default()) };
        let state = opened.fields.get("state").and_then(|s| serde_json::from_str(s).ok()).unwrap_or_default();
        Ok(state)
    }

    pub async fn put_state(&self, req: SiteState) -> Result<(), ApiError> {
        let app = &self.0;
        let origin = self.state_key(&req.site)?;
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
