//! Minimal OpenAI-compatible Chat Completions client with tool calling.
//! Works with OpenAI, OpenRouter, Bifrost, vLLM, Ollama, LiteLLM and similar.

use std::time::Duration;

use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Clone)]
pub struct LlmClient {
    http: reqwest::Client,
    base_url: String,
    api_key: Option<String>,
    pub model: String,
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
}

impl Message {
    fn new(role: &str, content: String) -> Self {
        Self {
            role: role.into(),
            content: Some(content),
            tool_calls: vec![],
            tool_call_id: None,
            reasoning_content: None,
        }
    }
    pub fn system(text: impl Into<String>) -> Self {
        Self::new("system", text.into())
    }
    pub fn user(text: impl Into<String>) -> Self {
        Self::new("user", text.into())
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

#[derive(Serialize)]
struct ChatRequest<'a> {
    model: &'a str,
    messages: &'a [Message],
    tools: &'a [ToolSpec],
}

#[derive(Deserialize)]
struct ChatResponse {
    choices: Vec<Choice>,
}

#[derive(Deserialize)]
struct Choice {
    message: Message,
}

#[derive(Deserialize)]
struct ModelsResponse {
    data: Vec<ModelEntry>,
}

#[derive(Deserialize)]
struct ModelEntry {
    id: String,
}

impl LlmClient {
    pub fn new(base_url: String, api_key: Option<String>, model: String) -> Self {
        Self {
            http: reqwest::Client::builder().timeout(Duration::from_secs(300)).build().expect("http client"),
            base_url: base_url.trim_end_matches('/').to_string(),
            api_key: api_key.filter(|k| !k.is_empty()),
            model,
        }
    }

    fn request(&self, req: reqwest::RequestBuilder) -> reqwest::RequestBuilder {
        // Gateways such as Bifrost can inject their own MCP tools into every
        // request. AGENT owns its tool set, so ask for an empty MCP selection.
        let req = req.header("x-bf-mcp-include-clients", "").header("x-bf-mcp-include-tools", "");
        match &self.api_key {
            Some(key) => req.bearer_auth(key),
            None => req,
        }
    }

    pub async fn chat(&self, messages: &[Message], tools: &[ToolSpec]) -> Result<Message> {
        let req = self.http.post(format!("{}/chat/completions", self.base_url)).json(&ChatRequest {
            model: &self.model,
            messages,
            tools,
        });
        let resp = self.request(req).send().await.context("LLM request failed")?;
        let status = resp.status();
        if !status.is_success() {
            let body = resp.text().await.unwrap_or_default();
            bail!("LLM returned {status}: {}", body.chars().take(500).collect::<String>());
        }
        let body: ChatResponse = resp.json().await.context("invalid LLM response")?;
        body.choices.into_iter().next().map(|c| c.message).context("LLM returned no choices")
    }

    pub async fn models(&self) -> Result<Vec<String>> {
        let req = self.http.get(format!("{}/models", self.base_url));
        let resp = self.request(req).send().await.context("request failed")?;
        let status = resp.status();
        if !status.is_success() {
            let body = resp.text().await.unwrap_or_default();
            bail!("{status}: {}", body.chars().take(300).collect::<String>());
        }
        let body: ModelsResponse = resp.json().await.context("invalid response")?;
        let mut ids: Vec<String> = body.data.into_iter().map(|m| m.id).collect();
        ids.sort();
        Ok(ids)
    }
}
