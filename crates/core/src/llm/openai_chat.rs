//! OpenAI-compatible Chat Completions, including non-streaming fallbacks.
use super::{
    FunctionCall, LlmClient, Message, Protocol, ToolCall, ToolSpec, Usage, function_type,
    usage::ProviderUsage,
};
use anyhow::{Context, Result, bail, ensure};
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
    #[serde(skip_serializing_if = "Option::is_none")]
    reasoning_effort: Option<&'a str>,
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
    if !message.media.is_empty() {
        let mut parts = vec![];
        if let Some(text) = message.content.as_deref().filter(|t| !t.is_empty()) {
            parts.push(serde_json::json!({"type": "text", "text": text}));
        }
        for image in &message.media {
            if image.source.audio() {
                if let Some(data) = &image.data {
                    parts.push(
                        serde_json::json!({"type":"input_audio","input_audio":{"format":"wav","data":data}}),
                    );
                }
            } else if let Some(url) = image.data_url() {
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
    m.media.push(crate::llm::MediaPart {
        source: Default::default(),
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
    let old = serde_json::to_value(&m).unwrap();
    assert!(old["images"][0].get("source").is_none());
    assert_eq!(
        serde_json::from_value::<Message>(old).unwrap().media[0].source,
        crate::media::Source::Attachment
    );
    m.media[0].source = crate::media::Source::Audio { start_ms: 0, end_ms: None, duration_ms: 1000 };
    m.media[0].mime = "audio/wav".into();
    let v = wire(&m);
    assert_eq!(
        v["content"][1],
        serde_json::json!({"type":"input_audio","input_audio":{"format":"wav","data":"YWJj"}})
    );
    assert!(!v.to_string().contains(&m.media[0].attachment.to_string()));
}

#[derive(Serialize)]
struct StreamOptions {
    include_usage: bool,
}

/// One server-sent chunk of a streamed completion.
#[derive(Deserialize)]
struct StreamChunk {
    error: Option<serde_json::Value>,
    usage: Option<serde_json::Value>,
    #[serde(default)]
    choices: Vec<StreamChoice>,
}

#[derive(Deserialize)]
struct StreamChoice {
    finish_reason: Option<String>,
    delta: Option<StreamDelta>,
}

#[derive(Deserialize, Default)]
struct StreamDelta {
    // Display only. Unlike reasoning_content, these are never sent back.
    #[serde(default)]
    reasoning_summary: Option<serde_json::Value>,
    #[serde(default)]
    reasoning: Option<serde_json::Value>,
    #[serde(default)]
    content: Option<String>,
    #[serde(default)]
    reasoning_content: Option<String>,
    #[serde(default)]
    tool_calls: Option<Vec<ToolCallDelta>>,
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
    error: Option<serde_json::Value>,
    usage: Option<serde_json::Value>,
    #[serde(default)]
    choices: Vec<Choice>,
}

#[derive(Deserialize)]
struct Choice {
    finish_reason: Option<String>,
    message: ChoiceMessage,
}

#[derive(Deserialize)]
struct ChoiceMessage {
    #[serde(default)]
    reasoning: Option<serde_json::Value>,
    #[serde(flatten)]
    message: Message,
}

/// Gateways may repeat the same reasoning under several names. Show one.
fn visible_reasoning<'a>(
    summary: Option<&'a serde_json::Value>,
    content: Option<&'a str>,
    reasoning: Option<&'a serde_json::Value>,
) -> Option<&'a str> {
    [summary.and_then(|v| v.as_str()), content, reasoning.and_then(|v| v.as_str())]
        .into_iter()
        .flatten()
        .find(|s| !s.is_empty())
}

fn unexpected_eof() -> anyhow::Error {
    anyhow::Error::new(std::io::Error::new(
        std::io::ErrorKind::UnexpectedEof,
        "LLM stream ended before completion",
    ))
}

// A complete JSON body or [DONE] can stand in for an omitted reason, but
// never overrides an explicit failure, even outside compaction requests.
fn check_reason(reason: &str, has_calls: bool) -> Result<()> {
    match reason {
        "stop" | "end_turn" | "stop_sequence" => Ok(()),
        "tool_calls" | "function_call" | "tool_use" if has_calls => Ok(()),
        "length" | "max_tokens" => bail!("LLM response was truncated"),
        "content_filter" | "refusal" => Err(super::ModelRefusal.into()),
        _ => bail!("LLM generation did not finish normally"),
    }
}

fn validate_reply(content: Option<&str>, calls: &mut [ToolCall]) -> Result<()> {
    ensure!(content.is_some_and(|s| !s.is_empty()) || !calls.is_empty(), "LLM returned no text or tools");
    let mut ids = std::collections::HashSet::new();
    for (i, call) in calls.iter_mut().enumerate() {
        // Some providers omit ids on streamed tool calls.
        if call.id.is_empty() {
            call.id = format!("call_{i}");
        }
        ensure!(
            ids.insert(call.id.as_str()) && call.kind == "function" && !call.function.name.trim().is_empty(),
            "invalid tool call"
        );
        ensure!(
            serde_json::from_str::<serde_json::Value>(&call.function.arguments)?.is_object(),
            "invalid tool arguments"
        );
    }
    Ok(())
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
        on_text: impl FnMut(&str),
        on_progress: impl FnMut(Option<&str>),
        on_summary: impl FnMut(&str),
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
        let req = self.transport.inference_request(
            "chat/completions",
            &ChatRequest {
                model: &self.model,
                messages: messages.iter().map(wire).collect(),
                tools,
                stream: true,
                max_tokens: if modern { None } else { max_tokens },
                max_completion_tokens: if modern { max_tokens } else { None },
                reasoning_effort: self.effort.as_deref(),
                stream_options: Some(StreamOptions { include_usage: true }),
            },
        )?;
        let resp = self.transport.send_stream(req).await.context("LLM request failed")?;
        let resp = super::check_response(resp).await?;
        self.decode_chat(resp, on_text, on_progress, on_summary).await
    }

    async fn decode_chat(
        &self,
        resp: reqwest::Response,
        mut on_text: impl FnMut(&str),
        mut on_progress: impl FnMut(Option<&str>),
        mut on_summary: impl FnMut(&str),
    ) -> Result<(Message, Usage)> {
        let is_sse = resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .is_some_and(|v| v.starts_with("text/event-stream"));
        let mut tokens = ProviderUsage::default();
        if !is_sse {
            let body: ChatResponse = resp.json().await.context("invalid LLM response")?;
            if let Some(error) = body.error {
                super::check_refusal(&error)?;
                bail!("LLM returned an error");
            }
            let choice = body.choices.into_iter().next().context("LLM returned no choices")?;
            let ChoiceMessage { reasoning, message: mut msg } = choice.message;
            if let Some(reason) = choice.finish_reason {
                check_reason(&reason, !msg.tool_calls.is_empty())?;
            }
            validate_reply(msg.content.as_deref(), &mut msg.tool_calls)?;
            msg.continuation = msg.reasoning_content.as_ref().map(|_| self.continuation(vec![]));
            if let Some(s) = visible_reasoning(None, msg.reasoning_content.as_deref(), reasoning.as_ref())
                && !s.trim().is_empty()
            {
                on_summary(s);
            }
            if let Some(text) = msg.content.as_deref() {
                on_text(text);
            }
            if let Some(u) = body.usage {
                tokens.update(Protocol::Chat, &u);
            }
            return Ok((msg, tokens.finish(self)));
        }

        let mut error_event = false;
        let mut finished = false;
        let mut content = String::new();
        let mut reasoning = String::new();
        let mut thought = false;
        let mut calls: Vec<ToolCall> = Vec::new();
        let mut buf: Vec<u8> = Vec::new();
        let mut stream = resp.bytes_stream();
        'outer: loop {
            let eof = match stream.next().await {
                Some(chunk) => {
                    buf.extend_from_slice(&chunk.context("LLM stream failed")?);
                    false
                }
                None if buf.is_empty() => break,
                None => {
                    // Some compatible servers omit the final newline.
                    buf.push(b'\n');
                    true
                }
            };
            // SSE events are separated by a blank line; `data:` lines carry JSON.
            while let Some(pos) = buf.iter().position(|&b| b == b'\n') {
                let line: Vec<u8> = buf.drain(..=pos).collect();
                let line = std::str::from_utf8(&line)?;
                // An explicit error stays terminal even without usable data or a final newline.
                if error_event {
                    if line.starts_with(':') {
                        continue;
                    }
                    if let Some(data) = line.trim().strip_prefix("data:")
                        && let Ok(value) = serde_json::from_str::<serde_json::Value>(data)
                    {
                        super::check_refusal(value.get("error").unwrap_or(&value))?;
                    }
                    bail!("LLM stream returned an error");
                }
                if line.trim().strip_prefix("event:").is_some_and(|s| s.trim() == "error") {
                    error_event = true;
                    continue;
                }
                let Some(data) = line.trim().strip_prefix("data:") else { continue };
                let data = data.trim();
                if data == "[DONE]" {
                    finished = true;
                    break 'outer;
                }
                if data.is_empty() {
                    continue;
                }
                let chunk: StreamChunk = match serde_json::from_str(data) {
                    Err(err) if eof && err.is_eof() => return Err(unexpected_eof()),
                    result => result.context("invalid LLM stream event")?,
                };
                if let Some(error) = chunk.error {
                    super::check_refusal(&error)?;
                    bail!("LLM stream returned an error");
                }
                if let Some(u) = chunk.usage {
                    tokens.update(Protocol::Chat, &u);
                }
                // We request one choice. Never combine unrelated tool deltas.
                ensure!(chunk.choices.len() <= 1, "unexpected multiple LLM choices");
                for choice in chunk.choices {
                    let d = choice.delta.unwrap_or_default();
                    let tool_calls = d.tool_calls.unwrap_or_default();
                    ensure!(
                        !finished
                            || (d.content.as_deref().unwrap_or_default().is_empty() && tool_calls.is_empty()),
                        "LLM data after finish"
                    );
                    if let Some(reason) = choice.finish_reason {
                        check_reason(&reason, !calls.is_empty() || !tool_calls.is_empty())?;
                        finished = true;
                    }
                    if let Some(s) = visible_reasoning(
                        d.reasoning_summary.as_ref(),
                        d.reasoning_content.as_deref(),
                        d.reasoning.as_ref(),
                    ) {
                        // Keep blank tokens between words, but never open a blank row.
                        thought |= !s.trim().is_empty();
                        if thought {
                            on_summary(s);
                        } else {
                            on_progress(None);
                        }
                    }
                    if let Some(t) = d.content.filter(|t| !t.is_empty()) {
                        on_text(&t);
                        content.push_str(&t);
                    }
                    if let Some(r) = d.reasoning_content {
                        reasoning.push_str(&r);
                    }
                    for tc in tool_calls {
                        ensure!(tc.index <= calls.len(), "invalid tool call index");
                        if calls.len() == tc.index {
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
            if eof {
                break;
            }
        }
        ensure!(!error_event, "LLM stream returned an error");
        // Some servers close after finish_reason (and optional usage), others
        // send only [DONE]. A bare transport EOF is not a completion signal.
        if !finished {
            return Err(unexpected_eof());
        }
        validate_reply(Some(&content), &mut calls)?;
        Ok((
            Message {
                role: "assistant".into(),
                content: (!content.is_empty()).then_some(content),
                tool_calls: calls,
                tool_call_id: None,
                continuation: (!reasoning.is_empty()).then(|| self.continuation(vec![])),
                reasoning_content: (!reasoning.is_empty()).then_some(reasoning),
                media: vec![],
            },
            tokens.finish(self),
        ))
    }

    pub(super) async fn chat_models(&self) -> Result<Vec<super::Discovered>, super::ListError> {
        let body = self.list_page(self.transport.get("models")).await?;
        let entries = body["data"].as_array().ok_or(super::ListError::Unsupported)?;
        let mut ids: Vec<_> = entries
            .iter()
            .filter(|item| !self.transport.opencode() || generates_text(item))
            .filter_map(|item| {
                Some(super::Discovered::from_item(
                    item["id"].as_str()?,
                    item,
                    super::reported_output(&item["max_output_tokens"]),
                    super::effort::reported(item),
                ))
            })
            .collect();
        if ids.is_empty() && !entries.is_empty() && !entries.iter().any(|item| item["id"].is_string()) {
            return Err(super::ListError::Unsupported);
        }
        ids.sort_by(|a, b| a.id.cmp(&b.id));
        Ok(ids)
    }
}

/// OpenCode lists embedding, decision and media models beside the text models
/// its Chat Completions endpoint serves. Entries can lack a type.
fn generates_text(item: &serde_json::Value) -> bool {
    item["type"].as_str().is_none_or(|kind| kind == "chat")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn chat_catalog_reads_only_explicit_output_limits() {
        use axum::{Json, Router, routing::get};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let app = Router::new().route(
            "/models",
            get(|| async {
                Json(serde_json::json!({"data":[
                    {"id":"a","max_input_tokens":1000000,"max_output_tokens":8192},
                    {"id":"b","context_length":1000000,"max_input_tokens":900000},
                    {"id":"c","max_output_tokens":0},
                    {"id":"d","max_output_tokens":-1},
                    {"id":"e","max_output_tokens":"8192"},
                    {"id":"f","max_output_tokens":100000001}
                ]}))
            }),
        );
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let models = LlmClient::new(url, None, "test".into()).chat_models().await.unwrap();
        server.abort();
        assert_eq!(models.len(), 6);
        assert_eq!(models[0].window, Some(1_000_000));
        assert_eq!(models[0].input, Some(1_000_000));
        assert_eq!(models[0].output, Some(8192));
        assert_eq!(models[1].window, Some(1_000_000));
        assert_eq!(models[1].input, Some(900_000));
        assert!(models[1..].iter().all(|m| m.output.is_none()));
    }

    #[test]
    fn opencode_lists_only_models_its_chat_endpoint_serves() {
        for (item, expected) in [
            (serde_json::json!({"id":"a","type":"chat"}), true),
            (serde_json::json!({"id":"a"}), true),
            (serde_json::json!({"id":"a","type":"embedding"}), false),
            (serde_json::json!({"id":"a","type":"decision"}), false),
        ] {
            assert_eq!(generates_text(&item), expected, "{item}");
        }
        let go = crate::store::preset("opencode-go").unwrap();
        for (url, expected) in [(go.base_url.as_str(), true), ("https://gateway.test/v1", false)] {
            let client = LlmClient::new(url.into(), None, "test".into());
            assert_eq!(client.transport.opencode(), expected);
        }
    }

    const TEXT: &str = "data: {\"choices\":[{\"delta\":{\"content\":\"hello\"}}]}\n\n";
    const CALL: &str = r#"data: {"choices":[{"delta":{"tool_calls":[{"function":{"name":"env_list","arguments":"{}"}}]}}]}

"#;

    async fn decode(body: String) -> Result<(Message, Usage)> {
        let mime = if body.starts_with('{') { "application/json" } else { "text/event-stream" };
        let response = axum::http::Response::builder().header("content-type", mime).body(body).unwrap();
        LlmClient::new("http://example.test".into(), None, "test".into())
            .decode_chat(response.into(), |_| {}, |_| {}, |_| {})
            .await
    }

    #[tokio::test]
    async fn eof_without_completion_never_commits_text_or_calls() {
        for body in [TEXT, CALL, "data: {\"choices\":["] {
            let error = decode(body.into()).await.unwrap_err();
            assert_eq!(
                error.downcast_ref::<std::io::Error>().unwrap().kind(),
                std::io::ErrorKind::UnexpectedEof
            );
        }
    }

    #[tokio::test]
    async fn reasoning_is_shown_once_under_any_name() {
        let delta =
            |d: serde_json::Value| format!("data: {}\n\n", serde_json::json!({"choices":[{"delta":d}]}));
        for (body, replayed) in [
            (
                delta(serde_json::json!({"reasoning_content":"\n"}))
                    + &delta(serde_json::json!({"reasoning_content":"a"}))
                    + &delta(serde_json::json!({"reasoning_content":" "}))
                    + &delta(serde_json::json!({"reasoning_content":"b"}))
                    + TEXT
                    + "data: [DONE]\n\n",
                Some("\na b"),
            ),
            (
                delta(serde_json::json!({"reasoning":"a b","reasoning_details":[{}]}))
                    + TEXT
                    + "data: [DONE]\n\n",
                None,
            ),
            (
                delta(serde_json::json!({"reasoning":"a b","reasoning_content":"a b"}))
                    + TEXT
                    + "data: [DONE]\n\n",
                Some("a b"),
            ),
            (
                r#"{"choices":[{"message":{"role":"assistant","content":"hello","reasoning":"a b"}}]}"#
                    .into(),
                None,
            ),
        ] {
            let mime = if body.starts_with('{') { "application/json" } else { "text/event-stream" };
            let response = axum::http::Response::builder().header("content-type", mime).body(body).unwrap();
            let mut shown = String::new();
            let (msg, _) = LlmClient::new("http://example.test".into(), None, "test".into())
                .decode_chat(response.into(), |_| {}, |_| {}, |s| shown.push_str(s))
                .await
                .unwrap();
            assert_eq!(shown, "a b");
            assert_eq!(msg.content.as_deref(), Some("hello"));
            assert_eq!(msg.reasoning_content.as_deref(), replayed);
        }
    }

    #[tokio::test]
    async fn either_terminal_signal_works_and_usage_survives() {
        let (msg, _) = decode(format!("{CALL}data: [DONE]")).await.unwrap();
        assert_eq!(msg.tool_calls[0].id, "call_0");
        let stop = r#"data: {"choices":[{"finish_reason":"stop","delta":null}]}

data: {"choices":[],"usage":{"completion_tokens":7}}

"#;
        let (msg, usage) = decode(format!("{TEXT}{stop}")).await.unwrap();
        assert_eq!(msg.content.as_deref(), Some("hello"));
        assert_eq!(usage.output, Some(7));
    }

    #[tokio::test]
    async fn repeated_stream_usage_is_not_additive() {
        let snapshot = r#"data: {"choices":[],"usage":{"prompt_tokens":100,"prompt_tokens_details":{"cached_read_tokens":64,"cached_tokens":64,"cache_write_tokens":0},"completion_tokens":7}}

"#;
        let (_, usage) = decode(format!("{TEXT}{snapshot}{snapshot}data: [DONE]\n\n")).await.unwrap();
        assert_eq!((usage.input, usage.output), (Some(100), Some(7)));
    }

    #[tokio::test]
    async fn refusal_is_consistent_and_does_not_echo_provider_details() {
        let body = r#"{"error":{"type":"invalid_request_error","message":"claude refusal (general_harms)","details":"private"}}"#;
        let response = axum::http::Response::builder().status(400).body(body).unwrap();
        let http = crate::llm::check_response(response.into()).await.unwrap_err();
        assert!(http.is::<crate::llm::ModelRefusal>());
        assert!(!format!("{http:#}").contains("private"));
        for data in [
            body.to_string(),
            format!("{CALL}data: {body}\n\ndata: [DONE]\n\n"),
            format!("event: error\r\ndata: {body}\r\n\r\n"),
            "event: error\ndata: {\"code\":\"content_policy_violation\"}".into(),
            "data: {\"choices\":[{\"finish_reason\":\"content_filter\"}]}\n\n".into(),
        ] {
            let error = decode(data).await.unwrap_err();
            assert!(error.is::<crate::llm::ModelRefusal>(), "{error}");
            assert_eq!(format!("{error:#}"), http.to_string());
        }
    }

    #[tokio::test]
    async fn unknown_errors_remain_terminal_and_redacted() {
        for data in [
            "event: error",
            "event: error\ndata: [DONE]\n\n",
            "event: error\ndata: private\n\n",
            r#"data: {"error":{"type":"invalid_request_error","message":"private","input":"claude refusal (general_harms)"}}"#,
        ] {
            let error = decode(format!("{TEXT}{data}")).await.unwrap_err();
            assert_eq!(format!("{error:#}"), "LLM stream returned an error");
        }
    }

    #[tokio::test]
    async fn errors_and_invalid_calls_win_over_done() {
        for event in [
            r#"{"error":{"message":"failed"}}"#,
            "{bad",
            r#"{"choices":[{"finish_reason":"length"}]}"#,
            r#"{"choices":[{"finish_reason":"content_filter"}]}"#,
        ] {
            for prefix in [TEXT, CALL] {
                assert!(decode(format!("{prefix}data: {event}\n\ndata: [DONE]\n\n")).await.is_err());
            }
        }
        let partial = CALL.replace("{}", "{");
        assert!(decode(format!("{partial}data: [DONE]\n\n")).await.is_err());
        let fallback =
            r#"{"choices":[{"message":{"role":"assistant","content":"partial"},"finish_reason":"length"}]}"#;
        assert!(decode(fallback.into()).await.is_err());
    }
}
