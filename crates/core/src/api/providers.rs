//! Saving replaces credentials together, never borrowing another connection’s defaults.
use super::*;
use crate::store::{Connections, Provider};
use reqwest::header::{HeaderName, HeaderValue};
use std::collections::BTreeMap;
use unum_proto::{
    client::{DefaultModel, LlmPreset, LlmProviderView, LlmProviders, PutLlmProvider},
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

pub(super) fn prepare(id: Uuid, input: PutLlmProvider) -> Result<(Provider, Option<PutSecret>), ApiError> {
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
            preset: preset.id,
            base_url: url.as_str().trim_end_matches('/').to_owned(),
            credential: None,
            bearer: token.is_some(),
            header_names,
        },
        secret,
    ))
}

fn view(c: &Connections) -> LlmProviders {
    let providers = c
        .providers
        .iter()
        .map(|p| LlmProviderView {
            id: p.id,
            name: p.name.clone(),
            preset: p.preset.clone(),
            model: p.model.clone(),
            base_url: p.base_url.clone(),
            key_source: if p.bearer { "vault" } else { "none" }.into(),
            header_names: p.header_names.clone(),
        })
        .collect();
    LlmProviders { presets: presets(), providers, default_id: c.default_id }
}

pub(super) async fn list(State(app): State<AppState>, _: Authed) -> ApiResult<LlmProviders> {
    Ok(Json(view(&app.store.llm().await?)))
}

pub(super) async fn create(
    State(app): State<AppState>,
    _: Authed,
    Json(input): Json<PutLlmProvider>,
) -> ApiResult<LlmProviders> {
    save(&app, None, input).await
}

pub(super) async fn replace(
    State(app): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(input): Json<PutLlmProvider>,
) -> ApiResult<LlmProviders> {
    save(&app, Some(id), input).await
}

pub(super) async fn discard(app: &App, id: Option<Uuid>) {
    if let Some(id) = id
        && app.vault.delete(id).await.is_err()
    {
        warn!(%id,"could not remove old LLM credential");
    }
}

async fn save(app: &App, id: Option<Uuid>, input: PutLlmProvider) -> ApiResult<LlmProviders> {
    let keep = input.keep_credentials;
    let (mut p, secret) = prepare(id.unwrap_or_else(Uuid::new_v4), input)?;
    let _guard = app.store.llm_lock.lock().await;
    let mut c = app.store.llm().await?;
    let slot = match id {
        Some(id) => Some(c.providers.iter_mut().find(|p| p.id == id).ok_or_else(missing)?),
        None => None,
    };
    if keep {
        let previous = slot.ok_or_else(|| bad("only existing providers have credentials"))?;
        if secret.is_some() || previous.base_url != p.base_url || previous.preset != p.preset {
            return Err(bad("replace credentials when changing provider or endpoint"));
        }
        previous.name = p.name;
        previous.model = p.model;
        app.store.set_llm(&c).await?;
        return Ok(Json(view(&c)));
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
    Ok(Json(view(&c)))
}

pub(super) async fn remove(
    State(app): State<AppState>,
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
    Ok(Json(view(&c)))
}

pub(super) async fn select(
    State(app): State<AppState>,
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
    Ok(Json(view(&c)))
}

pub(super) async fn models(
    State(app): State<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<Vec<String>> {
    let c = app.store.llm().await?;
    let p = c.providers.iter().find(|p| p.id == id).ok_or_else(missing)?;
    let client = LlmClient::provider(p, &app.vault, Uuid::new_v4());
    list_models(&app, client).await
}
