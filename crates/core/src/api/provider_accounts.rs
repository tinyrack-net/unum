//! Dedicated account connections never accept an endpoint, headers or a credential ID.
use super::*;
use crate::store::Provider;
use unum_proto::client::{LlmProviders, ProviderAccountLogin, ProviderAccountSave};

fn bad() -> ApiError {
    ApiError::new(
        StatusCode::BAD_REQUEST,
        "Account connection failed. Restart sign-in and check the model ID.",
    )
}

fn account(vendor: &str) -> Result<Provider, ApiError> {
    let (base, protocol) = match vendor {
        "codex" => ("https://chatgpt.com/backend-api/codex", "responses"),
        "claude" => ("https://api.anthropic.com/v1", "messages"),
        _ => return Err(bad()),
    };
    Ok(Provider {
        id: Uuid::new_v4(),
        name: String::new(),
        preset: vendor.into(),
        base_url: base.into(),
        protocol: protocol.into(),
        auth: "account".into(),
        auth_header: String::new(),
        header_templates: Default::default(),
        extra_body: Default::default(),
        model: String::new(),
        model_overrides: Default::default(),
        model_efforts: Default::default(),
        credential: None,
        bearer: false,
        header_names: vec![],
    })
}

pub(super) async fn start(
    Extension(app): Extension<AppState>,
    session: Authed,
    Path(vendor): Path<String>,
) -> ApiResult<ProviderAccountLogin> {
    account(&vendor)?;
    let url = app.vault.provider_start(&vendor, session.0.id).map_err(|_| bad())?;
    Ok(Json(ProviderAccountLogin { url }))
}

pub(super) async fn save(
    Extension(app): Extension<AppState>,
    session: Authed,
    Path(vendor): Path<String>,
    Json(input): Json<ProviderAccountSave>,
) -> ApiResult<LlmProviders> {
    let mut provider = account(&vendor)?;
    let name = input.name.trim();
    let model = input.model.trim();
    if [name, model].iter().any(|v| v.is_empty() || v.len() > 512 || v.chars().any(char::is_control)) {
        return Err(bad());
    }
    let previous = if let Some(id) = input.id {
        let connections = app.store.llm().await?;
        provider = connections
            .providers
            .into_iter()
            .find(|p| p.id == id && p.auth == "account" && p.preset == vendor)
            .ok_or_else(bad)?;
        provider.credential
    } else {
        None
    };
    provider.name = name.into();
    provider.model = model.into();
    let fresh = match input.callback {
        Some(value) if value.len() <= 8192 && !value.trim().is_empty() => {
            Some(app.vault.provider_finish(&vendor, session.0.id, value.trim()).await.map_err(|_| bad())?)
        }
        None if previous.is_some() => None,
        _ => return Err(bad()),
    };
    provider.credential = fresh.or(previous);
    let result = async {
        let _guard = app.store.llm_lock.lock().await;
        let mut c = app.store.llm().await?;
        if let Some(id) = input.id {
            let current = c
                .providers
                .iter_mut()
                .find(|p| p.id == id && p.credential == previous && p.auth == "account" && p.preset == vendor)
                .ok_or_else(bad)?;
            *current = provider;
        } else {
            c.default_id.get_or_insert(provider.id);
            c.providers.push(provider);
        }
        app.store.set_llm(&c).await?;
        Ok::<_, ApiError>(())
    }
    .await;
    if fresh.is_some() {
        providers::discard(&app, if result.is_ok() { previous } else { fresh }).await;
    }
    result?;
    providers::list(Extension(app), session).await
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn accounts_are_fixed_and_separate_from_api_keys() {
        assert!(account("openai").is_err());
        for vendor in ["codex", "claude"] {
            let p = account(vendor).ok().unwrap();
            assert!(!p.bearer && p.auth == "account");
            assert!(!providers::presets().iter().any(|d| d.id == vendor));
            let saved: Provider = serde_json::from_value(serde_json::to_value(&p).unwrap()).unwrap();
            assert_eq!(saved.protocol, p.protocol);
            assert_eq!(saved.auth, "account");
        }
    }
}
