//! Shared LLM interface and message types.
pub mod catalog;
mod native;
mod openai_chat;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Protocol {
    Chat,
    Responses,
    Messages,
    Gemini,
}
impl Protocol {
    fn from_preset(id: &str) -> Self {
        match id {
            "openai-responses" => Self::Responses,
            "anthropic" => Self::Messages,
            "gemini" => Self::Gemini,
            _ => Self::Chat,
        }
    }
}
mod transport;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use transport::Transport;

#[derive(Debug, Default, Deserialize)]
pub struct Usage {
    #[serde(rename = "prompt_tokens")]
    pub input: Option<usize>,
    #[serde(rename = "completion_tokens")]
    pub output: Option<usize>,
}

#[derive(Clone)]
pub struct LlmClient {
    transport: Transport,
    protocol: Protocol,
    provider_id: uuid::Uuid,
    binding: String,
    pub model: String,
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

// Never forward gateway response bodies to clients or logs.
async fn check_response(resp: reqwest::Response) -> anyhow::Result<reqwest::Response> {
    let status = resp.status();
    if status.is_success() {
        return Ok(resp);
    }
    let body = resp.text().await.unwrap_or_default().to_ascii_lowercase();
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
    anyhow::bail!("LLM returned {status}. Check the provider configuration.")
}
fn detected(item: &Value) -> Option<usize> {
    ["context_window", "max_input_tokens", "context_length", "max_model_len", "inputTokenLimit"]
        .iter()
        .find_map(|key| item[*key].as_u64())
        .filter(|n| (1024..=100_000_000).contains(n))
        .map(|n| n as usize)
}
impl LlmClient {
    /// Test helper: a fixed window.
    #[cfg(test)]
    pub fn with_window(mut self, n: Option<usize>) -> Self {
        self.window = n.unwrap_or_else(|| default_window(&self.model));
        self
    }
    /// Sets the model and resolves its window (see [`catalog::Catalog::resolve`]).
    pub fn for_model(
        mut self,
        catalog: &catalog::Catalog,
        model: String,
        override_window: Option<usize>,
    ) -> Self {
        self.model = model;
        (self.window, self.window_source) =
            catalog.resolve(&self.window_key(&self.model), &self.model, override_window);
        self
    }
    pub fn window_key(&self, id: &str) -> String {
        format!("{}:{}:{}", self.provider_id, self.binding, id)
    }
    pub fn provider(p: &crate::store::Provider, vault: &vault::Vault, session: uuid::Uuid) -> Self {
        Self {
            transport: Transport::provider(p, vault, session),
            model: p.model.clone(),
            window: default_window(&p.model),
            window_source: default_source(&p.model),
            protocol: Protocol::from_preset(&p.preset),
            provider_id: p.id,
            binding: binding(&p.base_url, &p.preset, p.credential),
        }
    }
    pub fn preview(mut self, secret: Option<unum_proto::vault::PutSecret>) -> anyhow::Result<Self> {
        self.transport = self.transport.preview(secret)?;
        Ok(self)
    }
    pub fn new(base_url: String, api_key: Option<String>, model: String) -> Self {
        Self {
            binding: binding(&base_url, "bifrost", None),
            transport: Transport::bifrost(base_url, api_key),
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
}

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
    pub fn strip_private(&mut self) {
        self.reasoning_content = None;
        self.continuation = None;
    }
    fn new(role: &str, content: String) -> Self {
        Self {
            role: role.into(),
            content: Some(content),
            tool_calls: vec![],
            tool_call_id: None,
            reasoning_content: None,
            continuation: None,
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
    pub name: &'static str,
    pub description: &'static str,
    pub parameters: Value,
}
