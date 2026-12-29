//! Saved LLM connections. A preset or account stores only its identity; its
//! transport is resolved when it is used, so a changed preset applies to every
//! connection. Only a custom connection owns its transport settings.
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, HashSet};
use unum_proto::client::{DefaultModel, LlmKind, LlmModelOverride, LlmPreset, TurnModel};
use uuid::Uuid;

mod legacy;

const VERSION: u32 = 2;

pub(crate) fn presets() -> Vec<LlmPreset> {
    fn preset(id: &str, name: &str, kind: LlmKind, base_url: &str, protocol: &str) -> LlmPreset {
        LlmPreset {
            id: id.into(),
            name: name.into(),
            kind,
            base_url: base_url.into(),
            protocol: protocol.into(),
            auth: if kind == LlmKind::Account { "account" } else { "bearer" }.into(),
            auth_header: String::new(),
            header_templates: BTreeMap::new(),
        }
    }
    fn header(mut preset: LlmPreset, name: &str) -> LlmPreset {
        preset.auth = "header".into();
        preset.auth_header = name.into();
        preset
    }
    fn template(mut preset: LlmPreset, name: &str, value: &str) -> LlmPreset {
        preset.header_templates.insert(name.into(), value.into());
        preset
    }
    use LlmKind::{Account, ApiKey, Custom, Local};
    let chat = |id, name, url| preset(id, name, ApiKey, url, "chat");
    let local = |id, name, url| preset(id, name, Local, url, "chat");
    vec![
        preset("codex", "OpenAI Codex", Account, "https://chatgpt.com/backend-api/codex", "responses"),
        preset("claude", "Claude", Account, "https://api.anthropic.com/v1", "messages"),
        preset("openai", "OpenAI", ApiKey, "https://api.openai.com/v1", "responses"),
        template(
            header(
                preset("anthropic", "Anthropic", ApiKey, "https://api.anthropic.com/v1", "messages"),
                "x-api-key",
            ),
            "anthropic-version",
            "2023-06-01",
        ),
        header(
            preset(
                "gemini",
                "Google Gemini",
                ApiKey,
                "https://generativelanguage.googleapis.com/v1beta",
                "gemini",
            ),
            "x-goog-api-key",
        ),
        // Go serves every text model through Chat Completions, translating
        // where the model speaks another API.
        template(
            chat("opencode-go", "OpenCode Go", "https://opencode.ai/inference/go/openai/v1"),
            "x-opencode-session",
            "$SESSION_ID",
        ),
        chat("openrouter", "OpenRouter", "https://openrouter.ai/api/v1"),
        chat("deepseek", "DeepSeek", "https://api.deepseek.com/v1"),
        chat("groq", "Groq", "https://api.groq.com/openai/v1"),
        chat("mistral", "Mistral", "https://api.mistral.ai/v1"),
        chat("xai", "xAI", "https://api.x.ai/v1"),
        local("ollama", "Ollama", "http://localhost:11434/v1"),
        local("lmstudio", "LM Studio", "http://localhost:1234/v1"),
        local("bifrost", "Bifrost", ""),
        preset("custom", "Custom", Custom, "", "chat"),
    ]
}

pub(crate) fn preset(id: &str) -> Option<LlmPreset> {
    presets().into_iter().find(|p| p.id == id)
}

/// A model ID as sent to a provider.
pub(crate) fn valid_model(id: &str) -> bool {
    !id.is_empty() && id == id.trim() && id.len() <= 512 && !id.chars().any(char::is_control)
}

/// Everything a request needs apart from the credential.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Endpoint {
    pub base_url: String,
    pub protocol: String,
    pub auth: String,
    pub auth_header: String,
    pub header_templates: BTreeMap<String, String>,
    pub extra_body: Map<String, Value>,
    /// A Bifrost gateway: requests opt out of its MCP tools.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub bifrost: bool,
}

impl Endpoint {
    fn preset(preset: LlmPreset, base_url: Option<String>) -> Self {
        Self {
            bifrost: preset.id == "bifrost",
            base_url: base_url.unwrap_or(preset.base_url),
            protocol: preset.protocol,
            auth: preset.auth,
            auth_header: preset.auth_header,
            header_templates: preset.header_templates,
            extra_body: Map::new(),
        }
    }

    /// Whether a stored credential may be used here as well as at `other`.
    pub fn accepts_credentials_of(&self, other: &Self) -> bool {
        (&self.base_url, &self.auth, &self.auth_header) == (&other.base_url, &other.auth, &other.auth_header)
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum Config {
    Preset {
        preset: String,
        /// Only for local presets, which have no fixed address.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        base_url: Option<String>,
    },
    Account {
        vendor: String,
    },
    Custom(Endpoint),
}

impl Config {
    fn validate(&self) -> Result<()> {
        match self {
            Self::Preset { preset: id, base_url } => {
                match (preset(id).context("unknown preset")?.kind, base_url.as_deref()) {
                    (LlmKind::ApiKey, None) => {}
                    (LlmKind::Local, Some(url)) if !url.is_empty() => {}
                    _ => anyhow::bail!("invalid preset address"),
                }
            }
            Self::Account { vendor } => {
                ensure!(preset(vendor).is_some_and(|p| p.kind == LlmKind::Account), "unknown account vendor")
            }
            Self::Custom(e) => {
                ensure!(!e.base_url.is_empty(), "missing address");
                ensure!(
                    matches!(e.protocol.as_str(), "chat" | "responses" | "messages" | "gemini"),
                    "unknown protocol"
                );
                ensure!(
                    matches!(
                        (e.auth.as_str(), e.auth_header.is_empty()),
                        ("header", false) | ("bearer" | "none", true)
                    ),
                    "invalid authentication"
                );
            }
        }
        Ok(())
    }

    pub fn endpoint(&self) -> Endpoint {
        // Both the parser and every write validate the preset id.
        let known = |id: &str| preset(id).expect("validated preset");
        match self {
            Self::Preset { preset, base_url } => Endpoint::preset(known(preset), base_url.clone()),
            Self::Account { vendor } => Endpoint::preset(known(vendor), None),
            Self::Custom(endpoint) => endpoint.clone(),
        }
    }

    /// The preset or account vendor.
    pub fn preset_id(&self) -> Option<&str> {
        match self {
            Self::Preset { preset, .. } => Some(preset),
            Self::Account { vendor } => Some(vendor),
            Self::Custom(_) => None,
        }
    }

    pub fn kind(&self) -> LlmKind {
        self.preset_id().and_then(preset).map_or(LlmKind::Custom, |p| p.kind)
    }

    pub fn account(&self) -> Option<&str> {
        match self {
            Self::Account { vendor } => Some(vendor),
            _ => None,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Provider {
    pub id: Uuid,
    pub name: String,
    pub config: Config,
    pub credential: Option<Uuid>,
    /// Historical field name: Vault has an API key (also for header auth).
    pub bearer: bool,
    pub header_names: Vec<String>,
    pub model_overrides: BTreeMap<String, LlmModelOverride>,
    #[serde(default)]
    pub model_input_overrides: BTreeMap<String, usize>,
    #[serde(default)]
    pub model_output_overrides: BTreeMap<String, usize>,
    pub model_efforts: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub codex_version: Option<String>,
    /// Keeps the catalog rows and continuation parts written under an earlier
    /// identity of the same endpoint, protocol and credential.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub binding_key: Option<String>,
}

impl Provider {
    pub fn codex_default_version(&self) -> Option<&'static str> {
        (self.config.account() == Some("codex")).then_some(crate::llm::CODEX_VERSION)
    }

    pub fn accepts_codex_version(&self, version: &str) -> bool {
        self.codex_default_version().is_some()
            && version.len() <= 17
            && version.split('.').count() == 3
            && version.split('.').all(|part| {
                (1..=5).contains(&part.len())
                    && (part == "0" || !part.starts_with('0'))
                    && part.bytes().all(|c| c.is_ascii_digit())
            })
    }

    pub fn endpoint(&self) -> Endpoint {
        self.config.endpoint()
    }

    /// Always names the protocol. Keys written before version 2 may omit it,
    /// so a new key can never match continuation parts of another protocol.
    fn natural_key(&self) -> String {
        format!("{}:{}", self.config.preset_id().unwrap_or("custom"), self.endpoint().protocol)
    }

    pub fn binding_key(&self) -> String {
        self.binding_key.clone().unwrap_or_else(|| self.natural_key())
    }

    /// Continue under `key` instead of the natural one.
    pub fn bind(&mut self, key: String) {
        self.binding_key = (key != self.natural_key()).then_some(key);
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Connections {
    version: u32,
    pub providers: Vec<Provider>,
    pub default_model: Option<DefaultModel>,
}

impl Default for Connections {
    fn default() -> Self {
        Self { version: VERSION, providers: vec![], default_model: None }
    }
}

impl Connections {
    pub(super) fn parse(raw: &str) -> Result<Self> {
        // A parser message can quote the stored text, so only report where it failed.
        let parsed: Self = serde_json::from_str(raw)
            .map_err(|e| anyhow::anyhow!("invalid LLM settings at column {}", e.column()))?;
        parsed.validate()?;
        Ok(parsed)
    }

    pub(super) fn validate(&self) -> Result<()> {
        ensure!(self.version == VERSION, "unsupported LLM settings version");
        let mut ids = HashSet::new();
        for p in &self.providers {
            ensure!(ids.insert(p.id), "duplicate LLM provider");
            ensure!(
                p.codex_version.as_deref().is_none_or(|v| p.accepts_codex_version(v)),
                "invalid Codex version"
            );
            p.config.validate().with_context(|| format!("LLM provider {}", p.id))?;
            ensure!(
                p.config.account().is_none() || p.credential.is_some(),
                "LLM provider {}: missing account credential",
                p.id
            );
        }
        if let Some(default) = &self.default_model {
            ensure!(ids.contains(&default.provider), "missing default provider");
            ensure!(valid_model(&default.model), "invalid default model");
        }
        Ok(())
    }

    /// `raw` converted to the current version; None when it already is.
    pub(super) fn migrate(raw: &str) -> Result<Option<Self>> {
        let value: Value = serde_json::from_str(raw).ok().context("LLM settings are not valid JSON")?;
        if value.get("version").is_some() {
            Self::parse(raw)?;
            return Ok(None);
        }
        let migrated = legacy::convert(raw)?;
        migrated.validate()?;
        Ok(Some(migrated))
    }

    pub fn find(&self, id: Uuid) -> Option<&Provider> {
        self.providers.iter().find(|p| p.id == id)
    }

    pub fn uses(&self, credential: Uuid) -> bool {
        self.providers.iter().any(|p| p.credential == Some(credential))
    }

    pub fn selected(&self) -> Option<(&Provider, &str)> {
        let default = self.default_model.as_ref()?;
        Some((self.find(default.provider)?, &default.model))
    }

    /// Where a conversation's next turn goes: its saved model while that
    /// provider exists, otherwise the default model.
    pub fn route(&self, saved: Option<&TurnModel>) -> Option<(&Provider, String, Option<usize>)> {
        if let Some(saved) = saved
            && let Some(p) = self.find(saved.provider)
        {
            return Some((p, saved.model.clone(), saved.context_window));
        }
        self.selected().map(|(p, model)| (p, model.to_owned(), None))
    }
}

#[cfg(test)]
mod tests;
