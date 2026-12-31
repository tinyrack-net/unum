use std::collections::BTreeMap;

use axum::http::StatusCode;
use serde::{Deserialize, Serialize};
use unum_proto::{
    browser::{BrowserState, FillRequest, FillValues, NewProfile, SiteState, UpdateProfile},
    vault::SecretKind,
};
use uuid::Uuid;

use crate::{ApiError, origin_of};

/// A browser profile, identified by its key in [`Profiles`]. The name and
/// description are the user's own labels, never identifiers.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Profile {
    pub name: String,
    pub description: String,
    pub logins: Vec<Uuid>,
}
pub type Profiles = BTreeMap<Uuid, Profile>;
/// Before profiles had IDs, the index mapped names to logins.
type NamedProfiles = BTreeMap<String, Vec<Uuid>>;
#[derive(Deserialize)]
#[serde(untagged)]
enum Index {
    Current(Profiles),
    Named(NamedProfiles),
}

#[derive(Clone)]
pub struct BrowserVault(pub(crate) std::sync::Arc<crate::App>, pub(crate) Option<Uuid>);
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

    // An internal namespace, not a host. Without a selected profile there is no site data.
    fn state_key(&self, site: &str) -> Result<String, ApiError> {
        let origin = site_origin(site)?;
        match self.1 {
            Some(id) => Ok(format!("profile:{id}:{origin}")),
            None => Err(ApiError(StatusCode::BAD_REQUEST, "no browser profile selected".into())),
        }
    }
    pub fn profile(&self, id: Uuid) -> Self {
        Self(self.0.clone(), Some(id))
    }
    const INDEX: &'static str = "browser:profiles";
    /// Name of the profile a new account starts with. It has no special role.
    pub const FIRST: &'static str = "Browser";
    pub const MAX_DESCRIPTION: usize = 1000;
    pub const MAX_PROFILES: usize = 32;

    /// An account without an index gets one ordinary profile, once. A saved
    /// empty index means the user deleted every profile and is left alone.
    pub async fn profiles(&self) -> Result<Profiles, ApiError> {
        if let Some((_, Index::Current(map))) = self.index().await? {
            return Ok(map);
        }
        let _guard = self.0.profiles.lock().await;
        let store = &self.0.store;
        let (index, named) = match self.index().await? {
            Some((_, Index::Current(map))) => return Ok(map),
            Some((index, Index::Named(named))) => (index, named),
            None if store.has_site_data("default").await? => {
                // Site data can predate the index.
                let named = NamedProfiles::from([("default".into(), vec![])]);
                let fields = Self::index_fields(&named)?;
                let index = store
                    .create(SecretKind::BrowserState, "Profiles", Some(Self::INDEX), &[], &fields)
                    .await?;
                (index.id, named)
            }
            None => {
                let first = Profile { name: Self::FIRST.into(), ..Default::default() };
                let map = Profiles::from([(Uuid::new_v4(), first)]);
                self.save_profiles(&map).await?;
                return Ok(map);
            }
        };
        let mut map = Profiles::new();
        let mut ids = Vec::new();
        for (name, logins) in named {
            let id = Uuid::new_v4();
            ids.push((name.clone(), id));
            map.insert(id, Profile { name, description: String::new(), logins });
        }
        store.identify_profiles(index, &Self::index_fields(&map)?, &ids).await?;
        Ok(map)
    }
    async fn index(&self) -> Result<Option<(Uuid, Index)>, ApiError> {
        let store = &self.0.store;
        let Some(id) = store.find(SecretKind::BrowserState, Self::INDEX).await? else { return Ok(None) };
        let entry = store.open(id).await?.ok_or_else(crate::not_found)?;
        let saved = entry.fields.get("profiles").ok_or_else(crate::not_found)?;
        Ok(Some((id, serde_json::from_str(saved).map_err(anyhow::Error::from)?)))
    }
    fn index_fields(map: &impl Serialize) -> Result<BTreeMap<String, String>, ApiError> {
        Ok(BTreeMap::from([(
            "profiles".to_string(),
            serde_json::to_string(map).map_err(anyhow::Error::from)?,
        )]))
    }
    pub async fn save_profiles(&self, map: &Profiles) -> Result<(), ApiError> {
        let fields = Self::index_fields(map)?;
        let store = &self.0.store;
        if let Some(id) = store.find(SecretKind::BrowserState, Self::INDEX).await? {
            store.update_fields(id, SecretKind::BrowserState, &fields).await?;
        } else {
            store.create(SecretKind::BrowserState, "Profiles", Some(Self::INDEX), &[], &fields).await?;
        }
        Ok(())
    }
    /// Labels as they are saved, or why they cannot be.
    fn labels(
        map: &Profiles,
        id: Option<Uuid>,
        name: &str,
        description: &str,
    ) -> Result<(String, String), ApiError> {
        let (name, description) = (name.trim(), description.trim());
        if name.is_empty() || name.chars().count() > 32 || name.chars().any(char::is_control) {
            return Err(ApiError(StatusCode::BAD_REQUEST, "invalid profile name".into()));
        }
        if description.chars().count() > Self::MAX_DESCRIPTION {
            return Err(ApiError(StatusCode::BAD_REQUEST, "profile description too long".into()));
        }
        if map.iter().any(|(other, p)| Some(*other) != id && p.name == name) {
            return Err(ApiError(StatusCode::CONFLICT, "profile already exists".into()));
        }
        Ok((name.to_owned(), description.to_owned()))
    }

    pub async fn add_profile(&self, req: &NewProfile) -> Result<(Uuid, Profile), ApiError> {
        let mut map = self.profiles().await?;
        if map.len() >= Self::MAX_PROFILES {
            return Err(ApiError(StatusCode::BAD_REQUEST, "profile limit reached".into()));
        }
        let (name, description) = Self::labels(&map, None, &req.name, &req.description)?;
        let id = Uuid::new_v4();
        let profile = Profile { name, description, logins: vec![] };
        map.insert(id, profile.clone());
        self.save_profiles(&map).await?;
        Ok((id, profile))
    }

    /// Saves the name and description together, or neither.
    pub async fn update_profile(&self, id: Uuid, req: &UpdateProfile) -> Result<(), ApiError> {
        let mut map = self.profiles().await?;
        let saved = map.get(&id).ok_or_else(crate::not_found)?;
        if saved.name != req.previous_name || saved.description != req.previous_description {
            return Err(ApiError(StatusCode::CONFLICT, "browser profile changed".into()));
        }
        let (name, description) = Self::labels(&map, Some(id), &req.name, &req.description)?;
        let profile = map.get_mut(&id).ok_or_else(crate::not_found)?;
        (profile.name, profile.description) = (name, description);
        self.save_profiles(&map).await
    }

    pub async fn unlink_login(&self, profile: Uuid, id: Uuid) -> Result<(), ApiError> {
        let mut map = self.profiles().await?;
        let links = &mut map.get_mut(&profile).ok_or_else(crate::not_found)?.logins;
        if !links.contains(&id) {
            return Err(crate::not_found());
        }
        links.retain(|link| *link != id);
        self.save_profiles(&map).await
    }

    pub async fn remove_profile(&self, id: Uuid) -> Result<(), ApiError> {
        let mut map = self.profiles().await?;
        map.remove(&id).ok_or_else(crate::not_found)?;
        self.purge_profile(id, Some(&map)).await
    }
    pub async fn reset_profile(&self, id: Uuid, unlink: bool) -> Result<(), ApiError> {
        let mut map = self.profiles().await?;
        let links = &mut map.get_mut(&id).ok_or_else(crate::not_found)?.logins;
        let update = unlink && !links.is_empty();
        links.clear();
        self.purge_profile(id, update.then_some(&map)).await
    }
    async fn purge_profile(&self, profile: Uuid, updated: Option<&Profiles>) -> Result<(), ApiError> {
        let store = &self.0.store;
        let index = if let Some(map) = updated {
            let id = store.find(SecretKind::BrowserState, Self::INDEX).await?.ok_or_else(crate::not_found)?;
            Some((id, Self::index_fields(map)?))
        } else {
            None
        };
        Ok(store.purge_profile(profile, index).await?)
    }
    pub async fn reset(&self) -> Result<(), ApiError> {
        Ok(self.0.store.reset_browser().await?)
    }

    pub async fn fill(&self, req: FillRequest) -> Result<FillValues, ApiError> {
        if let Some(profile) = &self.1
            && !self.profiles().await?.get(profile).is_some_and(|p| p.logins.contains(&req.secret))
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
        if page != secret.registration {
            return Err(ApiError(
                StatusCode::FORBIDDEN,
                format!("this sign-in is for {} and cannot be used on {page}", secret.registration),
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
                                Some(&origin),
                                &[],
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

pub struct Logins<'a>(pub(crate) &'a crate::App);
impl Logins<'_> {
    /// A browser sign-in registration is granted separately from address suggestions.
    pub async fn create_login(
        &self,
        req: &crate::PutSecret,
        page: &str,
    ) -> Result<crate::SecretInfo, ApiError> {
        crate::validate(req)?;
        if req.kind != SecretKind::Login || origin_of(page).as_deref() != Some(page) {
            return Err(ApiError(StatusCode::BAD_REQUEST, "invalid browser registration".into()));
        }
        Ok(self
            .0
            .store
            .create(req.kind, req.name.trim(), Some(page), &crate::hints(req)?, &req.fields)
            .await?)
    }
    pub async fn browser_login_origin(&self, id: Uuid) -> Result<Option<String>, ApiError> {
        Ok(self.0.store.registration(id).await?)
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
