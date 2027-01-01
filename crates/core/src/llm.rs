//! Shared LLM interface and message types.
pub mod catalog;
pub(crate) mod effort;
mod image_errors;
mod native;
mod openai_chat;
mod retry;
mod stream_error;
mod usage;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Protocol {
    Chat,
    Responses,
    Messages,
    Gemini,
}
impl Protocol {
    fn from_protocol(id: &str) -> Self {
        match id {
            "responses" => Self::Responses,
            "messages" => Self::Messages,
            "gemini" => Self::Gemini,
            _ => Self::Chat,
        }
    }
}
mod templates;
pub(crate) use templates::{header_fields, legacy_slot, slot};
mod transport;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use transport::Transport;

#[derive(Debug, Default)]
pub struct Usage {
    pub input: Option<usize>,
    pub output: Option<usize>,
}

// ChatGPT gates catalog entries by minimal_client_version. Keep the query and
// account headers in sync with the reviewed Codex CLI release.
pub(crate) const CODEX_VERSION: &str = "0.180.0";

#[derive(Clone)]
pub struct LlmClient {
    codex_version: Option<String>,
    /// Sent as is; None leaves the choice to the provider.
    pub(crate) effort: Option<String>,
    transport: Transport,
    pub(super) account: Option<String>,
    protocol: Protocol,
    pub(crate) provider_id: uuid::Uuid,
    binding: String,
    pub model: String,
    // Messages requires a positive generation limit even when the caller
    // requested no cap. Never use the input context window as that limit.
    messages_output: std::sync::Arc<tokio::sync::OnceCell<usize>>,
    pub(crate) input_limit: Option<usize>,
    output_override: Option<usize>,
    pub window: usize,
    pub window_source: unum_proto::client::WindowSource,
}

fn default_window(model: &str) -> usize {
    catalog::known_window(model).unwrap_or(catalog::FALLBACK_WINDOW)
}
fn default_source(model: &str) -> unum_proto::client::WindowSource {
    use unum_proto::client::WindowSource;
    if catalog::known_window(model).is_some() { WindowSource::Known } else { WindowSource::Fallback }
}
#[derive(Debug)]
pub struct Overflow;
impl std::fmt::Display for Overflow {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Model context exceeded; check the configured context window")
    }
}
impl std::error::Error for Overflow {}

#[derive(Debug)]
struct ModelRefusal;
impl std::fmt::Display for ModelRefusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("The model declined to respond for safety reasons. Review your request and the conversation context.")
    }
}
impl std::error::Error for ModelRefusal {}

// Inspect only the provider's error fields, never arbitrary text echoed from a prompt.
fn check_refusal(error: &Value) -> anyhow::Result<()> {
    let message = error["message"].as_str().or_else(|| error.as_str()).unwrap_or_default().trim();
    if message.eq_ignore_ascii_case("claude refusal")
        || message.to_ascii_lowercase().starts_with("claude refusal (")
        || [&error["type"], &error["code"]]
            .iter()
            .any(|v| matches!(v.as_str(), Some("content_filter" | "content_policy_violation" | "refusal")))
    {
        return Err(ModelRefusal.into());
    }
    Ok(())
}

// Never forward gateway response bodies to clients or logs.
async fn check_response(resp: reqwest::Response) -> anyhow::Result<reqwest::Response> {
    let status = resp.status();
    if status.is_success() {
        return Ok(resp);
    }
    if matches!(status.as_u16(), 408 | 429 | 500 | 502 | 503 | 504) {
        let after = resp
            .headers()
            .get(reqwest::header::RETRY_AFTER)
            .and_then(|v| v.to_str().ok())
            .and_then(retry::retry_after);
        return Err(retry::Transient { status, after }.into());
    }
    let body = resp.text().await.unwrap_or_default().to_ascii_lowercase();
    let parsed = if status.is_client_error() { serde_json::from_str::<Value>(&body).ok() } else { None };
    let error = parsed.as_ref().map(|v| v.get("error").unwrap_or(v));
    if let Some(error) = error {
        check_refusal(error)?;
    }
    if status.as_u16() == 413
        || [
            "context_length_exceeded",
            "maximum context length",
            "context window",
            "too many tokens",
            "prompt is too long",
            "input is too long",
            "exceeds the maximum number of tokens",
        ]
        .iter()
        .any(|s| body.contains(s))
    {
        return Err(Overflow.into());
    }
    if status.is_client_error()
        && body.contains("audio")
        && ["unsupported", "not support", "does not accept", "only text", "invalid content type"]
            .iter()
            .any(|s| body.contains(s))
    {
        return Err(AudioUnsupported.into());
    }
    if status.is_client_error() {
        let message = match error {
            Some(e) => e["message"].as_str().or_else(|| e.as_str()).unwrap_or_default(),
            None => &body,
        };
        image_errors::check(message)?;
    }
    if status.is_client_error()
        && ["effort", "thinkinglevel", "thinking_level", "thinking level"].iter().any(|s| body.contains(s))
    {
        anyhow::bail!(
            "The model rejected this thinking level. Choose another level for this chat, agent or model."
        )
    }
    anyhow::bail!("LLM returned {status}. Check the provider configuration.")
}
/// One entry of a provider's model list, with whatever limits it reported.
pub struct Discovered {
    pub id: String,
    pub window: Option<usize>,
    pub input: Option<usize>,
    pub output: Option<usize>,
    pub efforts: Option<Vec<String>>,
}
impl Discovered {
    fn from_item(id: &str, item: &Value, output: Option<usize>, efforts: Option<Vec<String>>) -> Self {
        let limit =
            |key: &str| item[key].as_u64().filter(|n| (1024..=100_000_000).contains(n)).map(|n| n as usize);
        let input = limit("max_input_tokens").or_else(|| limit("inputTokenLimit"));
        // An input ceiling doubles as the window only when no total was advertised.
        let window =
            ["context_window", "context_length", "max_model_len"].into_iter().find_map(limit).or(input);
        Self { id: id.to_owned(), window, input, output, efforts }
    }
}

fn reported_output(value: &Value) -> Option<usize> {
    value.as_u64().filter(|n| (1..=100_000_000).contains(n)).map(|n| n as usize)
}

fn window_key(provider: uuid::Uuid, binding: &str, model: &str, version: Option<&str>) -> String {
    // Isolate version-dependent catalog hints without changing continuation identity
    // or losing existing default-version rows.
    match version.filter(|v| *v != CODEX_VERSION) {
        Some(v) => format!("{provider}:codex-{v}:{binding}:{model}"),
        None => format!("{provider}:{binding}:{model}"),
    }
}

/// Why a model list could not be read. Carries no response text.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ListError {
    KeyRejected,
    /// An account's tokens can no longer be refreshed.
    SignIn,
    /// Worth retrying: network errors, timeouts, rate limits and outages.
    Unreachable,
    /// The endpoint has no model list.
    Unsupported,
    Refused(u16),
}
impl std::fmt::Display for ListError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Model discovery failed: {self:?}")
    }
}
impl std::error::Error for ListError {}

impl ListError {
    fn transport(error: &anyhow::Error) -> Self {
        match error.downcast_ref::<vault::ApiError>().map(|e| e.0.as_u16()) {
            Some(401) => Self::SignIn,
            // The saved credential was deleted from the Vault.
            Some(404) => Self::KeyRejected,
            Some(status @ (400 | 403)) => Self::Refused(status),
            _ => Self::Unreachable,
        }
    }
    fn status(status: u16, body: &[u8]) -> Self {
        // Gemini and xAI answer 400 for a bad key.
        let bad_key = || {
            let body = String::from_utf8_lossy(body).to_ascii_lowercase();
            ["api_key_invalid", "api key not valid", "incorrect api key"].iter().any(|s| body.contains(s))
        };
        match status {
            401 | 403 => Self::KeyRejected,
            400 if bad_key() => Self::KeyRejected,
            404 | 405 | 501 => Self::Unsupported,
            408 | 425 | 429 | 500.. => Self::Unreachable,
            _ => Self::Refused(status),
        }
    }
}

impl crate::store::Provider {
    // Never replay protocol-specific continuation parts after switching formats.
    fn llm_binding(&self) -> String {
        binding(&self.endpoint().base_url, &self.binding_key(), self.credential)
    }
    pub fn window_key(&self, model: &str) -> String {
        window_key(self.id, &self.llm_binding(), model, self.codex_version.as_deref())
    }
}

impl LlmClient {
    pub(crate) fn for_run(&self) -> Self {
        let mut client = self.clone();
        client.transport.context.run = uuid::Uuid::new_v4();
        client.next_message();
        client
    }
    pub(crate) fn next_message(&mut self) {
        self.transport.context.message = uuid::Uuid::new_v4();
    }
    pub(crate) fn accepts_audio(&self) -> bool {
        self.protocol == Protocol::Gemini
            || (self.protocol == Protocol::Chat && self.model.to_ascii_lowercase().contains("audio"))
    }
    /// Test helper: a fixed window.
    #[cfg(test)]
    pub fn with_window(mut self, n: Option<usize>) -> Self {
        self.window = n.unwrap_or_else(|| default_window(&self.model));
        self
    }
    /// Sets the model and resolves its window (see [`catalog::Catalog::resolve`]).
    pub fn for_model(
        provider: &crate::store::Provider,
        vault: &vault::Vault,
        session: uuid::Uuid,
        catalog: &catalog::Catalog,
        model: String,
        override_window: Option<usize>,
    ) -> Self {
        let mut client = Self::provider(provider, vault, session);
        let info = catalog.get(&client.window_key(&model));
        client.input_limit = provider.model_input_overrides.get(&model).copied().or(info.input);
        client.output_override = provider.model_output_overrides.get(&model).copied();
        client.messages_output =
            std::sync::Arc::new(tokio::sync::OnceCell::new_with(client.output_override.or(info.output)));
        (client.window, client.window_source) = catalog.for_provider(provider, &model, override_window);
        client.effort = provider.model_efforts.get(&model).cloned();
        client.transport.context.model.clone_from(&model);
        client.model = model;
        client
    }
    /// A level chosen for the conversation or agent wins over the model's own.
    pub fn with_effort(mut self, level: Option<String>) -> Self {
        self.effort = level.or(self.effort);
        self
    }
    pub fn window_key(&self, id: &str) -> String {
        window_key(self.provider_id, &self.binding, id, self.codex_version.as_deref())
    }
    /// Discovery only; inference uses `for_model` to resolve the active model's limits.
    pub fn provider(p: &crate::store::Provider, vault: &vault::Vault, session: uuid::Uuid) -> Self {
        let endpoint = p.endpoint();
        let model = "discovery".to_owned();
        Self {
            codex_version: p.codex_version.clone(),
            account: p.config.account().map(str::to_owned),
            effort: None,
            messages_output: Default::default(),
            input_limit: None,
            output_override: None,
            window: default_window(&model),
            window_source: default_source(&model),
            protocol: Protocol::from_protocol(&endpoint.protocol),
            provider_id: p.id,
            binding: p.llm_binding(),
            transport: Transport::provider(p, endpoint, vault, session, model.clone()),
            model,
        }
    }
    /// For runs that never generate: there is no endpoint to reach.
    pub(crate) fn unconfigured() -> Self {
        Self::new(String::new(), None, "none".into())
    }
    pub fn new(base_url: String, api_key: Option<String>, model: String) -> Self {
        Self {
            binding: binding(&base_url, "bifrost", None),
            transport: Transport::bifrost(base_url, api_key),
            codex_version: None,
            account: None,
            effort: None,
            messages_output: Default::default(),
            input_limit: None,
            output_override: None,
            window: default_window(&model),
            window_source: default_source(&model),
            model,
            protocol: Protocol::Chat,
            provider_id: uuid::Uuid::nil(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Message {
    pub role: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub content: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tool_calls: Vec<ToolCall>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_call_id: Option<String>,
    /// Some providers (DeepSeek) require the reasoning of earlier assistant
    /// turns to be sent back.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reasoning_content: Option<String>,
    /// Private continuation parts are persisted only in core history, not the transcript.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    continuation: Option<Continuation>,
    /// Preserve the original storage key and default old records to ordinary images.
    #[serde(rename = "images", default, skip_serializing_if = "Vec::is_empty")]
    pub media: Vec<MediaPart>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct MediaPart {
    #[serde(default, skip_serializing_if = "crate::media::Source::is_default")]
    pub source: crate::media::Source,
    pub attachment: uuid::Uuid,
    pub mime: String,
    pub width: u32,
    pub height: u32,
    /// Base64 bytes, present only while a request is being built.
    #[serde(skip)]
    pub data: Option<String>,
}

impl MediaPart {
    /// Tokens an image costs, by the common tiling rule (OpenAI high detail:
    /// 512 px tiles of 170 tokens plus 85; Anthropic and Gemini are close).
    pub fn tokens(&self) -> usize {
        if let crate::media::Source::Audio { duration_ms, .. } = self.source {
            return (duration_ms as usize).div_ceil(1000) * 32;
        }
        // History retains original dimensions; inference sees a bounded copy.
        let edge = if self.source.is_default() {
            crate::attachments::MAX_IMAGE_EDGE
        } else {
            self.width.max(self.height).max(1)
        };
        let longest = self.width.max(self.height).max(edge);
        let tiles_for = |n: u32| {
            ((f64::from(n) * f64::from(edge) / f64::from(longest)).round() as u32).max(1).div_ceil(512)
                as usize
        };
        let tiles = tiles_for(self.width) * tiles_for(self.height);
        85 + 170 * tiles.max(1)
    }
    pub(crate) fn data_url(&self) -> Option<String> {
        Some(format!("data:{};base64,{}", self.mime, self.data.as_deref()?))
    }
}

#[derive(Debug)]
pub struct AudioUnsupported;
impl std::fmt::Display for AudioUnsupported {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("This model does not accept audio")
    }
}
impl std::error::Error for AudioUnsupported {}

#[derive(Debug)]
pub struct ImageEdgeLimit(pub u32);

impl std::fmt::Display for ImageEdgeLimit {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Image dimensions exceed the limit of {} pixels", self.0)
    }
}
impl std::error::Error for ImageEdgeLimit {}

/// The model explicitly rejects image input.
#[derive(Debug)]
pub struct ImagesUnsupported;
impl std::fmt::Display for ImagesUnsupported {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("This model does not accept images")
    }
}
impl std::error::Error for ImagesUnsupported {}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Continuation {
    binding: String,
    provider: uuid::Uuid,
    model: String,
    parts: Vec<Value>,
}

fn binding(base: &str, preset: &str, credential: Option<uuid::Uuid>) -> String {
    use sha2::{Digest, Sha256};
    hex::encode(Sha256::digest(format!("{base}\n{preset}\n{credential:?}")))
}

impl LlmClient {
    pub(crate) fn known_output_limit(&self) -> Option<usize> {
        self.messages_output.get().copied().filter(|&n| n > 0)
    }

    fn continuation(&self, parts: Vec<Value>) -> Continuation {
        Continuation {
            binding: self.binding.clone(),
            provider: self.provider_id,
            model: self.model.clone(),
            parts,
        }
    }
    fn saved<'a>(&self, m: &'a Message) -> Option<&'a Continuation> {
        m.continuation
            .as_ref()
            .filter(|c| c.provider == self.provider_id && c.model == self.model && c.binding == self.binding)
    }
}

impl Message {
    // Estimate visible text, not transport bytes. Never mutate the replay payload.
    pub(crate) fn for_token_count(&self) -> std::borrow::Cow<'_, Self> {
        if self.media.is_empty() && self.continuation.is_none() {
            return std::borrow::Cow::Borrowed(self);
        }
        let mut text = self.clone();
        text.media.clear();
        if let Some(c) = &mut text.continuation {
            for part in &mut c.parts {
                if part["type"] == "reasoning"
                    && let Some(obj) = part.as_object_mut()
                {
                    obj.remove("encrypted_content");
                }
            }
        }
        std::borrow::Cow::Owned(text)
    }

    pub fn strip_private(&mut self) {
        self.reasoning_content = None;
        self.continuation = None;
        for image in &mut self.media {
            image.data = None;
        }
    }
    /// Notes that this request omits the attached images.
    pub fn omit_visuals(&mut self) {
        use crate::prompts::reference::{attachments, fill};
        let m = self;
        let count = m.media.iter().filter(|p| !p.source.audio()).count();
        if count == 0 {
            return;
        }
        let note = fill(attachments::IMAGES_OMITTED, &[("count", &count.to_string())]);
        m.content = Some(match m.content.take().filter(|c| !c.is_empty()) {
            Some(c) => format!("{c}\n\n{note}"),
            None => note,
        });
        m.media.retain(|p| p.source.audio());
    }
    #[cfg(test)]
    pub fn without_images(&self) -> Self {
        let mut m = self.clone();
        m.omit_visuals();
        m
    }
    fn new(role: &str, content: String) -> Self {
        Self {
            role: role.into(),
            content: Some(content),
            tool_calls: vec![],
            tool_call_id: None,
            reasoning_content: None,
            continuation: None,
            media: vec![],
        }
    }
    pub fn system(text: impl Into<String>) -> Self {
        Self::new("system", text.into())
    }
    pub fn user(text: impl Into<String>) -> Self {
        Self::new("user", text.into())
    }
    pub fn assistant(text: impl Into<String>) -> Self {
        Self::new("assistant", text.into())
    }
    pub fn tool(id: impl Into<String>, text: impl Into<String>) -> Self {
        Self { tool_call_id: Some(id.into()), ..Self::new("tool", text.into()) }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ToolCall {
    pub id: String,
    #[serde(rename = "type", default = "function_type")]
    pub kind: String,
    pub function: FunctionCall,
}

fn function_type() -> String {
    "function".into()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FunctionCall {
    pub name: String,
    /// JSON-encoded arguments.
    pub arguments: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct ToolSpec {
    #[serde(rename = "type")]
    pub kind: &'static str,
    pub function: FunctionSpec,
}

#[derive(Debug, Clone, Serialize)]
pub struct FunctionSpec {
    pub name: String,
    pub description: String,
    pub parameters: Value,
}
