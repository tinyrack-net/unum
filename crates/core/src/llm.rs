//! Shared LLM interface and message types.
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

#[derive(Clone)]
pub struct LlmClient {
    transport: Transport,
    protocol: Protocol,
    provider_id: uuid::Uuid,
    binding: String,
    pub model: String,
}

impl LlmClient {
    pub fn provider(
        p: &crate::store::Provider,
        vault: &crate::vault::VaultClient,
        session: uuid::Uuid,
    ) -> Self {
        Self {
            transport: Transport::provider(p, vault, session),
            model: p.model.clone(),
            protocol: Protocol::from_preset(&p.preset),
            provider_id: p.id,
            binding: binding(&p.base_url, &p.preset, p.credential),
        }
    }
    pub fn preview(mut self, secret: Option<agent_proto::vault::PutSecret>) -> anyhow::Result<Self> {
        self.transport = self.transport.preview(secret)?;
        Ok(self)
    }
    pub fn new(base_url: String, api_key: Option<String>, model: String) -> Self {
        Self {
            binding: binding(&base_url, "legacy", None),
            transport: Transport::legacy(base_url, api_key),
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
