//! OpenAI-compatible Chat Completions, including non-streaming fallbacks.
use super::{FunctionCall, LlmClient, Message, ToolCall, ToolSpec, Usage, function_type};
use anyhow::{Context, Result, bail};
use futures::StreamExt;
use serde::{Deserialize, Serialize};

#[derive(Serialize)]
struct ChatRequest<'a> {
    model: &'a str,
    messages: Vec<serde_json::Value>,
    tools: &'a [ToolSpec],
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    stream: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    max_tokens: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    max_completion_tokens: Option<usize>,
    /// Asks for the token counts in the last streamed chunk. Servers that do
    /// not know the option ignore it; the context meter then estimates.
    #[serde(skip_serializing_if = "Option::is_none")]
    stream_options: Option<StreamOptions>,
}

/// A message as Chat Completions takes it: plain text content, or content
/// parts when the message carries images. Image references never go out.
fn wire(message: &Message) -> serde_json::Value {
    let mut v = serde_json::to_value(message).expect("serializable message");
    let map = v.as_object_mut().expect("message object");
    map.remove("images");
    if !message.images.is_empty() {
        let mut parts = vec![];
        if let Some(text) = message.content.as_deref().filter(|t| !t.is_empty()) {
            parts.push(serde_json::json!({"type": "text", "text": text}));
        }
        for image in &message.images {
            if let Some(url) = image.data_url() {
                parts.push(serde_json::json!({"type": "image_url", "image_url": {"url": url}}));
            }
        }
        map.insert("content".into(), parts.into());
    }
    v
}

#[cfg(test)]
#[test]
fn chat_image_wire_does_not_leak_internal_fields() {
    let mut m = Message::user("photo");
    m.images.push(crate::llm::ImagePart {
        attachment: uuid::Uuid::new_v4(),
        mime: "image/png".into(),
        width: 1,
        height: 1,
        data: Some("YWJj".into()),
    });
    let v = wire(&m);
    assert!(v.get("images").is_none());
    assert_eq!(v["content"][0]["text"], "photo");
    assert_eq!(v["content"][1]["image_url"]["url"], "data:image/png;base64,YWJj");
}

#[derive(Serialize)]
struct StreamOptions {
    include_usage: bool,
}

/// One server-sent chunk of a streamed completion.
#[derive(Deserialize)]
struct StreamChunk {
    usage: Option<Usage>,
    #[serde(default)]
    choices: Vec<StreamChoice>,
}

#[derive(Deserialize)]
struct StreamChoice {
    finish_reason: Option<String>,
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
    usage: Option<Usage>,
    choices: Vec<Choice>,
}

#[derive(Deserialize)]
struct Choice {
    finish_reason: Option<String>,
    message: Message,
}

#[derive(Deserialize)]
struct ModelsResponse {
    data: Vec<ModelEntry>,
}

#[derive(Deserialize)]
struct ModelEntry {
    #[serde(flatten)]
    metadata: serde_json::Value,
    id: String,
}

impl LlmClient {
    /// Streams a completion. `on_text` receives assistant text as it
    /// arrives; the assembled message (text, reasoning and tool calls) is
    /// returned at the end. Providers that ignore `stream` and answer with a
    /// plain JSON body are handled too.
    pub(super) async fn chat_completions(
        &self,
        messages: &[Message],
        tools: &[ToolSpec],
        max_tokens: Option<usize>,
        mut on_text: impl FnMut(&str),
        mut on_progress: impl FnMut(Option<&str>),
        mut on_summary: impl FnMut(&str),
    ) -> Result<(Message, Usage)> {
        // Never serialize native continuation data into compatibility requests.
        let mut clean;
        let messages = if messages.iter().any(|m| m.continuation.is_some() || m.reasoning_content.is_some()) {
            clean = messages.to_vec();
            for m in &mut clean {
                if self.saved(m).is_none() {
                    m.reasoning_content = None;
                }
                m.continuation = None;
            }
            &clean[..]
        } else {
            messages
        };
        let modern = self
            .model
            .rsplit('/')
            .next()
            .is_some_and(|m| ["gpt-5", "gpt-6", "o1", "o3", "o4"].iter().any(|s| m.starts_with(s)));
        let req = self.transport.post("chat/completions").json(&ChatRequest {
            model: &self.model,
            messages: messages.iter().map(wire).collect(),
            tools,
            stream: true,
            max_tokens: if modern { None } else { max_tokens },
            max_completion_tokens: if modern { max_tokens } else { None },
            stream_options: Some(StreamOptions { include_usage: true }),
        });
        let resp = self.transport.send_stream(req).await.context("LLM request failed")?;
        let resp = super::check_response(resp).await?;
        let is_sse = resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .is_some_and(|v| v.starts_with("text/event-stream"));
        if !is_sse {
            let body: ChatResponse = resp.json().await.context("invalid LLM response")?;
            if max_tokens.is_some()
                && body.choices.iter().any(|c| c.finish_reason.as_deref() == Some("length"))
            {
                bail!("Compaction response was truncated");
            }
            let mut msg =
                body.choices.into_iter().next().map(|c| c.message).context("LLM returned no choices")?;
            msg.continuation = msg.reasoning_content.as_ref().map(|_| self.continuation(vec![]));
            if let Some(text) = msg.content.as_deref() {
                on_text(text);
            }
            return Ok((msg, body.usage.unwrap_or_default()));
        }

        let mut tokens = Usage::default();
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
                if let Some(u) = chunk.usage {
                    tokens = u;
                }
                for choice in chunk.choices {
                    if max_tokens.is_some() && choice.finish_reason.as_deref() == Some("length") {
                        bail!("Compaction response was truncated");
                    }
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
        Ok((
            Message {
                role: "assistant".into(),
                content: (!content.is_empty()).then_some(content),
                tool_calls: calls,
                tool_call_id: None,
                continuation: (!reasoning.is_empty()).then(|| self.continuation(vec![])),
                reasoning_content: (!reasoning.is_empty()).then_some(reasoning),
                images: vec![],
            },
            tokens,
        ))
    }

    pub(super) async fn chat_models(&self) -> Result<Vec<(String, Option<usize>)>> {
        let req = self.transport.get("models");
        let resp = self.transport.send(req).await.context("request failed")?;
        let status = resp.status();
        if !status.is_success() {
            bail!("Model discovery returned {status}");
        }
        let body: ModelsResponse = resp.json().await.context("invalid response")?;
        let mut ids: Vec<_> = body.data.into_iter().map(|m| (m.id, super::detected(&m.metadata))).collect();
        ids.sort();
        Ok(ids)
    }
}
