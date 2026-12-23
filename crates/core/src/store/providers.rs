//! A preset is a starting configuration, not a transport selector. Resolve it
//! only for new connections and fields missing from legacy settings.
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::BTreeMap;
use unum_proto::client::{LlmModelOverride, LlmPreset};
use uuid::Uuid;

pub(crate) fn presets() -> Vec<LlmPreset> {
    fn preset(
        id: &str,
        name: &str,
        base_url: &str,
        protocol: &str,
        key: &str,
        header: Option<(&str, &str)>,
    ) -> LlmPreset {
        LlmPreset {
            id: id.into(),
            name: name.into(),
            base_url: base_url.into(),
            protocol: protocol.into(),
            auth: if key.is_empty() { "bearer" } else { "header" }.into(),
            auth_header: key.into(),
            header_templates: header.into_iter().map(|(k, v)| (k.into(), v.into())).collect(),
        }
    }
    let chat = |id, name, url| preset(id, name, url, "chat", "", None);
    vec![
        preset("openai-responses", "OpenAI · Responses", "https://api.openai.com/v1", "responses", "", None),
        chat("openai", "OpenAI · Chat Completions", "https://api.openai.com/v1"),
        preset(
            "anthropic",
            "Anthropic Claude",
            "https://api.anthropic.com/v1",
            "messages",
            "x-api-key",
            Some(("anthropic-version", "2023-06-01")),
        ),
        preset(
            "gemini",
            "Google Gemini",
            "https://generativelanguage.googleapis.com/v1beta",
            "gemini",
            "x-goog-api-key",
            None,
        ),
        preset(
            "opencode-go",
            "OpenCode Go (Chat Completions)",
            "https://opencode.ai/inference/go/openai/v1",
            "chat",
            "",
            Some(("x-opencode-session", "$SESSION_ID")),
        ),
        chat("openrouter", "OpenRouter", "https://openrouter.ai/api/v1"),
        chat("deepseek", "DeepSeek", "https://api.deepseek.com/v1"),
        chat("groq", "Groq", "https://api.groq.com/openai/v1"),
        chat("mistral", "Mistral", "https://api.mistral.ai/v1"),
        chat("xai", "xAI", "https://api.x.ai/v1"),
        chat("ollama", "Ollama", "http://localhost:11434/v1"),
        chat("lmstudio", "LM Studio", "http://localhost:1234/v1"),
        chat("bifrost", "Bifrost", ""),
        chat("custom", "OpenAI compatible", ""),
    ]
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(from = "SavedProvider")]
pub struct Provider {
    pub id: Uuid,
    pub name: String,
    pub preset: String,
    pub base_url: String,
    pub protocol: String,
    pub auth: String,
    pub auth_header: String,
    pub header_templates: BTreeMap<String, String>,
    pub extra_body: Map<String, Value>,
    pub model: String,
    pub model_overrides: BTreeMap<String, LlmModelOverride>,
    pub model_efforts: BTreeMap<String, String>,
    pub credential: Option<Uuid>,
    /// Historical field name: Vault has an API key (also for header auth).
    pub bearer: bool,
    pub header_names: Vec<String>,
}

#[derive(Deserialize)]
struct SavedProvider {
    id: Uuid,
    name: String,
    preset: String,
    base_url: String,
    protocol: Option<String>,
    auth: Option<String>,
    auth_header: Option<String>,
    header_templates: Option<BTreeMap<String, String>>,
    #[serde(default)]
    extra_body: Map<String, Value>,
    model: String,
    #[serde(default)]
    model_overrides: BTreeMap<String, LlmModelOverride>,
    #[serde(default)]
    model_efforts: BTreeMap<String, String>,
    credential: Option<Uuid>,
    bearer: bool,
    header_names: Vec<String>,
}

impl From<SavedProvider> for Provider {
    fn from(p: SavedProvider) -> Self {
        let defaults = std::cell::LazyCell::new(|| presets().into_iter().find(|d| d.id == p.preset));
        let protocol = p
            .protocol
            .unwrap_or_else(|| defaults.as_ref().map_or_else(|| "chat".into(), |d| d.protocol.clone()));
        let auth =
            p.auth.unwrap_or_else(|| defaults.as_ref().map_or_else(|| "bearer".into(), |d| d.auth.clone()));
        let auth_header = p.auth_header.unwrap_or_else(|| {
            defaults.as_ref().filter(|_| auth == "header").map(|d| d.auth_header.clone()).unwrap_or_default()
        });
        let header_templates = p
            .header_templates
            .unwrap_or_else(|| defaults.as_ref().map(|d| d.header_templates.clone()).unwrap_or_default());
        Self {
            id: p.id,
            name: p.name,
            preset: p.preset,
            base_url: p.base_url,
            protocol,
            auth,
            auth_header,
            header_templates,
            extra_body: p.extra_body,
            model: p.model,
            model_overrides: p.model_overrides,
            model_efforts: p.model_efforts,
            credential: p.credential,
            bearer: p.bearer,
            header_names: p.header_names,
        }
    }
}
