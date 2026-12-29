//! One-way conversion of LLM settings written before version 2. Those rows
//! copied a preset's transport into every connection and used the preset id
//! and protocol as the binding key.
use super::*;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct OldConnections {
    providers: Vec<OldProvider>,
    default_id: Option<Uuid>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct OldProvider {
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

struct OldPreset {
    protocol: &'static str,
    auth_header: &'static str,
    template: Option<(&'static str, &'static str)>,
}

/// The presets as last released before version 2. They supply fields missing
/// from the oldest rows and decide the binding key. Never update this table.
fn old_preset(id: &str) -> Option<OldPreset> {
    let (protocol, auth_header, template) = match id {
        "openai-responses" => ("responses", "", None),
        "anthropic" => ("messages", "x-api-key", Some(("anthropic-version", "2023-06-01"))),
        "gemini" => ("gemini", "x-goog-api-key", None),
        "opencode-go" => ("chat", "", Some(("x-opencode-session", "$SESSION_ID"))),
        "openai" | "openrouter" | "deepseek" | "groq" | "mistral" | "xai" | "ollama" | "lmstudio"
        | "bifrost" | "custom" => ("chat", "", None),
        _ => return None,
    };
    Some(OldPreset { protocol, auth_header, template })
}

pub(super) fn convert(raw: &str) -> Result<Connections> {
    // A parser message can quote the stored text, so only report where it failed.
    let old: OldConnections = serde_json::from_str(raw)
        .map_err(|e| anyhow::anyhow!("unrecognized LLM settings at column {}", e.column()))?;
    let default_model = match old.default_id {
        Some(id) => {
            let provider = old.providers.iter().find(|p| p.id == id).context("missing default provider")?;
            Some(DefaultModel { provider: id, model: provider.model.clone() })
        }
        None => {
            ensure!(old.providers.is_empty(), "missing default provider");
            None
        }
    };
    let providers = old
        .providers
        .into_iter()
        .map(|p| {
            let id = p.id;
            provider(p).with_context(|| format!("LLM provider {id}"))
        })
        .collect::<Result<_>>()?;
    Ok(Connections { version: VERSION, providers, default_model })
}

fn provider(p: OldProvider) -> Result<Provider> {
    let defaults = old_preset(&p.preset);
    let known = defaults.as_ref();
    let protocol = p.protocol.unwrap_or_else(|| known.map_or("chat", |d| d.protocol).into());
    let auth = p.auth.unwrap_or_else(|| {
        if known.is_some_and(|d| !d.auth_header.is_empty()) { "header" } else { "bearer" }.into()
    });
    let auth_header = p.auth_header.unwrap_or_else(|| {
        known.filter(|_| auth == "header").map_or_else(String::new, |d| d.auth_header.into())
    });
    let header_templates = p.header_templates.unwrap_or_else(|| {
        known.and_then(|d| d.template).map(|(k, v)| (k.into(), v.into())).into_iter().collect()
    });
    let key = if known.is_some_and(|d| d.protocol == protocol) {
        p.preset.clone()
    } else {
        format!("{}:{protocol}", p.preset)
    };
    let endpoint = Endpoint {
        bifrost: p.preset == "bifrost",
        base_url: p.base_url,
        protocol,
        auth,
        auth_header,
        header_templates,
        extra_body: p.extra_body,
    };
    let config = if endpoint.auth == "account" || matches!(p.preset.as_str(), "codex" | "claude") {
        // Account transports were never editable: any difference is corruption.
        let config = Config::Account { vendor: p.preset };
        config.validate()?;
        ensure!(
            config.endpoint() == endpoint && !p.bearer && p.header_names.is_empty(),
            "invalid account connection"
        );
        config
    } else {
        let id = match p.preset.as_str() {
            "openai-responses" => Some("openai"),
            // This id used to mean Chat Completions.
            "openai" => None,
            id => Some(id),
        };
        // The preset form has no secret headers, so those need a custom connection.
        id.filter(|_| p.header_names.is_empty())
            .and_then(preset)
            .and_then(|preset| match preset.kind {
                LlmKind::ApiKey => Some(Config::Preset { preset: preset.id, base_url: None }),
                LlmKind::Local => {
                    Some(Config::Preset { preset: preset.id, base_url: Some(endpoint.base_url.clone()) })
                }
                LlmKind::Account | LlmKind::Custom => None,
            })
            .filter(|config| config.endpoint() == endpoint)
            .unwrap_or(Config::Custom(endpoint))
    };
    let mut provider = Provider {
        id: p.id,
        name: p.name,
        config,
        credential: p.credential,
        bearer: p.bearer,
        header_names: p.header_names,
        model_overrides: p.model_overrides,
        model_input_overrides: Default::default(),
        model_output_overrides: Default::default(),
        model_efforts: p.model_efforts,
        codex_version: None,
        binding_key: None,
    };
    provider.config.validate()?;
    provider.bind(key);
    Ok(provider)
}
