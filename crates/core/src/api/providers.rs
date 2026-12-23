//! Saving replaces credentials together, never borrowing another connection’s defaults.
use super::*;
use crate::{
    llm::catalog::Catalog,
    store::{Connections, Provider},
};
use reqwest::header::{HeaderName, HeaderValue};
use std::collections::BTreeMap;
use unum_proto::{
    client::{AutomaticWindow, DefaultModel, LlmPreset, LlmProviderView, LlmProviders, PutLlmProvider},
    vault::SecretKind,
};

pub(super) fn presets() -> Vec<LlmPreset> {
    [
        ("openai-responses", "OpenAI · Responses", "https://api.openai.com/v1"),
        ("openai", "OpenAI · Chat Completions", "https://api.openai.com/v1"),
        ("anthropic", "Anthropic Claude", "https://api.anthropic.com/v1"),
        ("gemini", "Google Gemini", "https://generativelanguage.googleapis.com/v1beta"),
        // models.dev/providers/opencode-go/provider.toml: only OpenAI-compatible models.
        ("opencode-go", "OpenCode Go (Chat Completions)", "https://opencode.ai/inference/go/openai/v1"),
        ("openrouter", "OpenRouter", "https://openrouter.ai/api/v1"),
        ("deepseek", "DeepSeek", "https://api.deepseek.com/v1"),
        ("groq", "Groq", "https://api.groq.com/openai/v1"),
        ("mistral", "Mistral", "https://api.mistral.ai/v1"),
        ("xai", "xAI", "https://api.x.ai/v1"),
        ("ollama", "Ollama", "http://localhost:11434/v1"),
        ("lmstudio", "LM Studio", "http://localhost:1234/v1"),
        ("bifrost", "Bifrost", ""),
        ("custom", "OpenAI compatible", ""),
    ]
    .into_iter()
    .map(|(id, name, base_url)| LlmPreset { id: id.into(), name: name.into(), base_url: base_url.into() })
    .collect()
}

fn bad(msg: &str) -> ApiError {
    ApiError::new(StatusCode::BAD_REQUEST, msg)
}
fn missing() -> ApiError {
    ApiError::new(StatusCode::NOT_FOUND, "unknown provider")
}

pub(super) fn prepare(
    id: Uuid,
    input: PutLlmProvider,
    previous: Option<&Provider>,
) -> Result<(Provider, Option<PutSecret>), ApiError> {
    let preset = presets().into_iter().find(|p| p.id == input.preset).ok_or_else(|| bad("unknown preset"))?;
    let base = input.base_url.as_deref().unwrap_or(&preset.base_url).trim();
    let url = reqwest::Url::parse(base).map_err(|_| bad("invalid base URL"))?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host().is_none()
        || url.password().is_some()
        || !url.username().is_empty()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(bad("use an HTTP(S) URL without credentials, query or fragment"));
    }
    let name = input.name.trim().to_owned();
    let model = input.model.trim().to_owned();
    if name.is_empty() || model.is_empty() {
        return Err(bad("name and model are required"));
    }
    let model_overrides = input
        .model_overrides
        .unwrap_or_else(|| previous.map(|p| p.model_overrides.clone()).unwrap_or_default());
    for (id, settings) in &model_overrides {
        if id.trim().is_empty() || id != id.trim() || id.len() > 512 || id.chars().any(char::is_control) {
            return Err(bad("Choose a valid model ID."));
        }
        if !(1024..=100_000_000).contains(&settings.context_window) {
            return Err(bad("Invalid context window"));
        }
    }
    let model_efforts =
        input.model_efforts.unwrap_or_else(|| previous.map(|p| p.model_efforts.clone()).unwrap_or_default());
    for (id, level) in &model_efforts {
        if id.trim().is_empty() || id != id.trim() || id.len() > 512 || id.chars().any(char::is_control) {
            return Err(bad("Choose a valid model ID."));
        }
        if !crate::llm::effort::valid(level) {
            return Err(bad("Invalid thinking level"));
        }
    }
    let mut fields = BTreeMap::new();
    for (key, value) in input.headers {
        let key = HeaderName::try_from(key).map_err(|_| bad("invalid header name"))?.to_string();
        if matches!(
            key.as_str(),
            "token"
                | "host"
                | "authorization"
                | "content-type"
                | "content-length"
                | "connection"
                | "transfer-encoding"
                | "upgrade"
                | "te"
                | "trailer"
                | "expect"
                | "accept-encoding"
                | "x-bf-mcp-include-tools"
                | "x-bf-mcp-include-clients"
        ) || (preset.id == "opencode-go" && key == "x-opencode-session")
            || (preset.id == "anthropic" && matches!(key.as_str(), "x-api-key" | "anthropic-version"))
            || (preset.id == "gemini" && key == "x-goog-api-key")
            || key.starts_with("proxy-")
            || value.trim().is_empty()
            || HeaderValue::from_str(&value).is_err()
            || fields.insert(key, value).is_some()
        {
            return Err(bad("reserved, duplicate or invalid header"));
        }
    }
    let header_names = fields.keys().cloned().collect();
    let token = input.api_key.as_deref().map(str::trim).filter(|s| !s.is_empty());
    if let Some(token) = token {
        HeaderValue::from_str(token).map_err(|_| bad("invalid API key"))?;
        fields.insert("token".into(), token.into());
    }
    let secret = (!fields.is_empty()).then(|| PutSecret {
        kind: SecretKind::ApiToken,
        name: format!("LLM: {name}"),
        origin: url.origin().ascii_serialization(),
        fields,
    });
    Ok((
        Provider {
            id,
            name,
            model,
            model_overrides,
            model_efforts,
            preset: preset.id,
            base_url: url.as_str().trim_end_matches('/').to_owned(),
            credential: None,
            bearer: token.is_some(),
            header_names,
        },
        secret,
    ))
}

fn view(c: &Connections, catalog: &Catalog) -> LlmProviders {
    let providers = c
        .providers
        .iter()
        .map(|p| LlmProviderView {
            id: p.id,
            name: p.name.clone(),
            preset: p.preset.clone(),
            model: p.model.clone(),
            model_overrides: p.model_overrides.clone(),
            model_efforts: p.model_efforts.clone(),
            automatic_windows: std::iter::once(&p.model)
                .chain(p.model_overrides.keys().filter(|id| *id != &p.model))
                .map(|id| {
                    let (window, window_source) = catalog.resolve(&p.window_key(id), id, None);
                    (id.clone(), AutomaticWindow { window, window_source })
                })
                .collect(),
            base_url: p.base_url.clone(),
            key_source: if p.bearer { "vault" } else { "none" }.into(),
            header_names: p.header_names.clone(),
        })
        .collect();
    LlmProviders { presets: presets(), providers, default_id: c.default_id }
}

pub(super) async fn list(Extension(app): Extension<AppState>, _: Authed) -> ApiResult<LlmProviders> {
    Ok(Json(view(&app.store.llm().await?, &app.models)))
}

pub(super) async fn create(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(input): Json<PutLlmProvider>,
) -> ApiResult<LlmProviders> {
    save(&app, None, input).await
}

pub(super) async fn replace(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(input): Json<PutLlmProvider>,
) -> ApiResult<LlmProviders> {
    save(&app, Some(id), input).await
}

pub(super) async fn discard(app: &UserScope, id: Option<Uuid>) {
    if let Some(id) = id
        && app.vault.delete(id).await.is_err()
    {
        warn!(%id,"could not remove old LLM credential");
    }
}

async fn save(app: &UserScope, id: Option<Uuid>, input: PutLlmProvider) -> ApiResult<LlmProviders> {
    let keep = input.keep_credentials;
    let _guard = app.store.llm_lock.lock().await;
    let mut c = app.store.llm().await?;
    let slot = match id {
        Some(id) => Some(c.providers.iter_mut().find(|p| p.id == id).ok_or_else(missing)?),
        None => None,
    };
    let (mut p, secret) = prepare(id.unwrap_or_else(Uuid::new_v4), input, slot.as_deref())?;
    if keep {
        let previous = slot.ok_or_else(|| bad("only existing providers have credentials"))?;
        if secret.is_some() || previous.base_url != p.base_url || previous.preset != p.preset {
            return Err(bad("replace credentials when changing provider or endpoint"));
        }
        previous.name = p.name;
        previous.model = p.model;
        previous.model_overrides = p.model_overrides;
        previous.model_efforts = p.model_efforts;
        app.store.set_llm(&c).await?;
        return Ok(Json(view(&c, &app.models)));
    }
    if let Some(secret) = secret {
        p.credential = Some(app.vault.create(&secret).await?.id);
    }
    let fresh = p.credential;
    let old = match slot {
        Some(slot) => std::mem::replace(slot, p).credential,
        None => {
            c.default_id.get_or_insert(p.id);
            c.providers.push(p);
            None
        }
    };
    if let Err(e) = app.store.set_llm(&c).await {
        discard(app, fresh).await;
        return Err(e.into());
    }
    discard(app, old).await;
    Ok(Json(view(&c, &app.models)))
}

pub(super) async fn remove(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<LlmProviders> {
    let _guard = app.store.llm_lock.lock().await;
    let mut c = app.store.llm().await?;
    if Some(id) == c.default_id {
        return Err(ApiError::new(
            StatusCode::CONFLICT,
            "choose a default model from another provider first",
        ));
    }
    let index = c.providers.iter().position(|p| p.id == id).ok_or_else(missing)?;
    let old = c.providers.remove(index);
    app.store.set_llm(&c).await?;
    discard(&app, old.credential).await;
    Ok(Json(view(&c, &app.models)))
}

pub(super) async fn select(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(input): Json<DefaultModel>,
) -> ApiResult<LlmProviders> {
    let model = input.model.trim();
    if model.is_empty() || model.len() > 512 || model.chars().any(char::is_control) {
        return Err(bad("Choose a valid model ID."));
    }
    let _guard = app.store.llm_lock.lock().await;
    let mut c = app.store.llm().await?;
    let p = c.providers.iter_mut().find(|p| p.id == id).ok_or_else(missing)?;
    p.model = model.to_owned();
    c.default_id = Some(id);
    app.store.set_llm(&c).await?;
    Ok(Json(view(&c, &app.models)))
}

pub(super) async fn models(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<Vec<String>> {
    let c = app.store.llm().await?;
    let p = c.providers.iter().find(|p| p.id == id).ok_or_else(missing)?;
    let client = LlmClient::provider(p, &app.vault, Uuid::new_v4());
    list_models(&app, client).await
}

#[derive(serde::Deserialize)]
pub(super) struct OptionsQuery {
    model: String,
}

pub(super) async fn options(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    axum::extract::Query(query): axum::extract::Query<OptionsQuery>,
) -> ApiResult<unum_proto::client::ModelOptions> {
    let c = app.store.llm().await?;
    let p = c.providers.iter().find(|p| p.id == id).ok_or_else(missing)?;
    Ok(Json(unum_proto::client::ModelOptions {
        efforts: app.models.efforts(&p.window_key(&query.model), &query.model),
        default_effort: p.model_efforts.get(&query.model).cloned(),
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use unum_proto::client::WindowSource::{Configured, Known, Provider as Reported};

    fn input() -> PutLlmProvider {
        serde_json::from_value(json!({"name":"test", "preset":"anthropic", "model":"claude-default"}))
            .unwrap()
    }

    #[test]
    fn validates_model_overrides() {
        for (model, window) in [("", 1024), (" bad", 1024), ("a\nb", 1024), ("ok", 1023), ("ok", 100_000_001)]
        {
            let mut request = input();
            request.model_overrides =
                Some(serde_json::from_value(json!({(model):{"context_window":window}})).unwrap());
            assert!(prepare(Uuid::nil(), request, None).is_err());
        }
    }

    #[tokio::test]
    async fn model_overrides_survive_edits_without_shadowing_discovery() -> anyhow::Result<()> {
        let dir = tempfile::tempdir()?;
        let db = crate::db::Db::connect(&unum_proto::sqlite::url(&dir.path().join("core.db"))).await?;
        let store = crate::store::Store::new(db.clone());
        let (vault, _) = vault::Vault::open(dir.path().into(), None, None).await?;
        let id = Uuid::new_v4();
        let overrides =
            json!({"gateway/claude-x":{"context_window":1_000_000}, "local":{"context_window":4096}});
        let mut request = input();
        request.model_overrides = Some(serde_json::from_value(overrides.clone())?);
        let (p, _) = prepare(id, request, None).map_err(|e| anyhow::anyhow!(e.1))?;
        let mut legacy = serde_json::to_value(&p)?;
        legacy.as_object_mut().unwrap().remove("model_overrides");
        assert!(serde_json::from_value::<Provider>(legacy)?.model_overrides.is_empty());
        store.set_llm(&Connections { providers: vec![p], default_id: Some(id) }).await?;
        let settings = store.llm().await?;
        let p = settings.selected().unwrap();
        let model = "gateway/claude-x";
        let draft = crate::chat::Conversations::load(db.clone()).await?.draft(None);
        let catalog = Catalog::load(db).await?;
        let client = LlmClient::provider(p, &vault, id);
        catalog.record_limits([(client.window_key(model), Some(300_000), Some(16384))]).await?;
        let result = serde_json::to_value(view(&settings, &catalog))?;
        let provider = &result["providers"][0];
        assert_eq!(provider["model_overrides"], overrides);
        assert_eq!(
            provider["automatic_windows"],
            json!({
                "claude-default":{"window":200_000,"window_source":"known"},
                (model):{"window":300_000,"window_source":"provider"},
                "local":{"window":32768,"window_source":"fallback"}
            })
        );
        let (edited, _) = prepare(id, input(), Some(p)).map_err(|e| anyhow::anyhow!(e.1))?;
        for (conversation, expected) in [(None, 1_000_000), (Some(8192), 8192)] {
            let llm = LlmClient::for_model(&edited, &vault, id, &catalog, model.into(), conversation);
            let manager = crate::context::Manager::for_chat(Some(&draft), &llm, "system", &[])?;
            let usage = manager.estimate(&draft).await?;
            assert_eq!((usage.window, usage.window_source), (expected, Configured));
            assert!(usage.budget < expected && usage.budget > expected / 2);
        }
        assert_eq!(catalog.for_provider(&edited, "claude-x", None), (200_000, Known));
        let mut clear = input();
        clear.model_overrides = Some(BTreeMap::new());
        let (cleared, _) = prepare(id, clear, Some(p)).map_err(|e| anyhow::anyhow!(e.1))?;
        assert_eq!(catalog.for_provider(&cleared, model, None), (300_000, Reported));
        assert_eq!(catalog.get(&cleared.window_key(model)).output, Some(16384));
        Ok(())
    }
}
