//! Minimal OpenAI-compatible Chat Completions client with tool calling.
//! Works with OpenAI, OpenRouter, Bifrost, vLLM, Ollama, LiteLLM and similar.

use std::time::Duration;

use anyhow::{Context, Result, bail};
use futures::StreamExt;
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

#[derive(Serialize)]
struct ChatRequest<'a> {
    model: &'a str,
    messages: &'a [Message],
    tools: &'a [ToolSpec],
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    stream: bool,
}

/// One server-sent chunk of a streamed completion.
#[derive(Deserialize)]
struct StreamChunk {
    #[serde(default)]
    choices: Vec<StreamChoice>,
}

#[derive(Deserialize)]
struct StreamChoice {
    #[serde(default)]
    delta: StreamDelta,
}

#[derive(Deserialize, Default)]
struct StreamDelta {
    // Optional public summary deltas only. Never alias reasoning_content.
    #[serde(default)]
    reasoning_summary: Option<serde_json::Value>,
    #[serde(default)]
    content: Option<String>,
    #[serde(default)]
    reasoning_content: Option<String>,
    #[serde(default)]
    tool_calls: Vec<ToolCallDelta>,
}

#[derive(Deserialize)]
struct ToolCallDelta {
    #[serde(default)]
    index: usize,
    #[serde(default)]
    id: Option<String>,
    #[serde(default)]
    function: Option<FunctionDelta>,
}

#[derive(Deserialize)]
struct FunctionDelta {
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    arguments: Option<String>,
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

    /// Streams a completion. `on_text` receives assistant text as it
    /// arrives; the assembled message (text, reasoning and tool calls) is
    /// returned at the end. Providers that ignore `stream` and answer with a
    /// plain JSON body are handled too.
    pub async fn chat_stream(
        &self,
        messages: &[Message],
        tools: &[ToolSpec],
        mut on_text: impl FnMut(&str),
        mut on_progress: impl FnMut(Option<&str>),
        mut on_summary: impl FnMut(&str),
    ) -> Result<Message> {
        let req = self.http.post(format!("{}/chat/completions", self.base_url)).json(&ChatRequest {
            model: &self.model,
            messages,
            tools,
            stream: true,
        });
        let resp = self.request(req).send().await.context("LLM request failed")?;
        let status = resp.status();
        if !status.is_success() {
            let body = resp.text().await.unwrap_or_default();
            bail!("LLM returned {status}: {}", body.chars().take(500).collect::<String>());
        }
        let is_sse = resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .is_some_and(|v| v.starts_with("text/event-stream"));
        if !is_sse {
            let body: ChatResponse = resp.json().await.context("invalid LLM response")?;
            let msg =
                body.choices.into_iter().next().map(|c| c.message).context("LLM returned no choices")?;
            if let Some(text) = msg.content.as_deref() {
                on_text(text);
            }
            return Ok(msg);
        }

        let mut content = String::new();
        let mut reasoning = String::new();
        let mut calls: Vec<ToolCall> = Vec::new();
        let mut buf: Vec<u8> = Vec::new();
        let mut stream = resp.bytes_stream();
        'outer: while let Some(chunk) = stream.next().await {
            buf.extend_from_slice(&chunk.context("LLM stream failed")?);
            // SSE events are separated by a blank line; `data:` lines carry JSON.
            while let Some(pos) = buf.iter().position(|&b| b == b'\n') {
                let line: Vec<u8> = buf.drain(..=pos).collect();
                let line = String::from_utf8_lossy(&line);
                let Some(data) = line.trim().strip_prefix("data:") else { continue };
                let data = data.trim();
                if data == "[DONE]" {
                    break 'outer;
                }
                let Ok(chunk) = serde_json::from_str::<StreamChunk>(data) else { continue };
                for choice in chunk.choices {
                    let d = choice.delta;
                    if let Some(t) = d.content.filter(|t| !t.is_empty()) {
                        on_text(&t);
                        content.push_str(&t);
                    }
                    if let Some(serde_json::Value::String(s)) = d.reasoning_summary
                        && !s.trim().is_empty()
                    {
                        on_summary(&s);
                    }
                    if let Some(r) = d.reasoning_content.filter(|s| !s.is_empty()) {
                        on_progress(None);
                        reasoning.push_str(&r);
                    }
                    for tc in d.tool_calls {
                        while calls.len() <= tc.index {
                            calls.push(ToolCall {
                                id: String::new(),
                                kind: function_type(),
                                function: FunctionCall { name: String::new(), arguments: String::new() },
                            });
                        }
                        let call = &mut calls[tc.index];
                        if let Some(id) = tc.id {
                            call.id.push_str(&id);
                        }
                        if let Some(f) = tc.function {
                            if let Some(n) = f.name {
                                call.function.name.push_str(&n);
                            }
                            if let Some(a) = f.arguments {
                                call.function.arguments.push_str(&a);
                            }
                            on_progress(Some(&call.function.name));
                        }
                    }
                }
            }
        }
        // Some providers omit ids on streamed tool calls.
        for (i, call) in calls.iter_mut().enumerate() {
            if call.id.is_empty() {
                call.id = format!("call_{i}");
            }
        }
        Ok(Message {
            role: "assistant".into(),
            content: (!content.is_empty()).then_some(content),
            tool_calls: calls,
            tool_call_id: None,
            reasoning_content: (!reasoning.is_empty()).then_some(reasoning),
        })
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
