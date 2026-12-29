use super::*;
use crate::llm::{FunctionCall, ToolCall, function_type, usage::ProviderUsage};
use anyhow::bail;
use futures::StreamExt;
use serde_json::json;
use std::collections::BTreeMap;

#[derive(Default)]
struct Reply {
    text: String,
    /// Reasoning text the provider returned for display. Never replayed.
    thought: String,
    thought_block: (u64, u64),
    calls: BTreeMap<u64, ToolCall>,
    parts: Vec<Value>,
    finished: bool,
    abnormal_stop: bool,
    refused: bool,
}

fn field<'a>(v: &'a Value, key: &str) -> Result<&'a str> {
    v[key].as_str().context("missing LLM event field")
}
fn call(id: &str, name: &str, args: String) -> ToolCall {
    ToolCall {
        id: id.into(),
        kind: function_type(),
        function: FunctionCall { name: name.into(), arguments: args },
    }
}

impl Reply {
    /// Appends reasoning text, separating the provider's blocks into paragraphs.
    fn think(&mut self, block: (u64, u64), text: &str) {
        let text = if self.thought.is_empty() { text.trim_start() } else { text };
        if text.is_empty() {
            return;
        }
        if !self.thought.is_empty() && self.thought_block != block {
            self.thought.push_str("\n\n");
        }
        self.thought_block = block;
        self.thought.push_str(text);
    }
    fn responses(&mut self, v: &Value) -> Result<()> {
        match field(v, "type")? {
            "response.output_text.delta" | "response.refusal.delta" => self.text.push_str(field(v, "delta")?),
            kind @ ("response.reasoning_summary_text.delta" | "response.reasoning_text.delta") => {
                let part =
                    if kind == "response.reasoning_text.delta" { "content_index" } else { "summary_index" };
                let index = |key: &str| v[key].as_u64().unwrap_or_default();
                self.think((index("output_index"), index(part)), field(v, "delta")?);
            }
            "response.completed" => self.output(&v["response"])?,
            "response.failed" | "response.incomplete" | "error" => {
                bail!("Responses request did not complete")
            }
            "response" => self.output(v)?,
            _ => {}
        }
        Ok(())
    }
    // The terminal response contains complete arguments, including parallel calls.
    // Do not execute anything assembled from a partial delta stream.
    fn output(&mut self, v: &Value) -> Result<()> {
        ensure!(v["error"].is_null() && v["incomplete_details"].is_null(), "incomplete response");
        ensure!(v["status"].as_str().is_none_or(|s| s == "completed"), "incomplete response");
        let mut full = String::new();
        // Non-streaming replies carry reasoning only here. Never add it after the answer.
        let unseen = self.thought.is_empty() && self.text.is_empty();
        for (i, item) in v["output"].as_array().context("missing response output")?.iter().enumerate() {
            ensure!(item["status"].as_str().is_none_or(|s| s == "completed"), "incomplete response item");
            if unseen && item["type"] == "reasoning" {
                let parts = ["summary", "content"]
                    .iter()
                    .filter_map(|key| item[*key].as_array())
                    .find(|parts| !parts.is_empty());
                for (n, part) in parts.into_iter().flatten().enumerate() {
                    self.think((i as u64, n as u64), part["text"].as_str().unwrap_or_default());
                }
            }
            match field(item,"type")? {
                "function_call"=>{
                    ensure!(!field(item,"arguments")?.is_empty(), "missing tool arguments");
                    self.calls.insert(i as u64,call(field(item,"call_id")?,field(item,"name")?,field(item,"arguments")?.into()));
                },
                "message"=>for part in item["content"].as_array().context("missing message content")? {
                    if let Some(s)=part["text"].as_str().or_else(||part["refusal"].as_str()){full.push_str(s);}
                },
                "reasoning" if item["encrypted_content"].is_string()=>self.parts.push(json!({"type":"reasoning","id":item["id"],"summary":[],"encrypted_content":item["encrypted_content"]})),
                _=>{},
            }
        }
        // The terminal snapshot can include text missing from earlier deltas.
        if !full.is_empty() {
            ensure!(full.starts_with(&self.text), "inconsistent response text");
            self.text = full;
        }
        self.finished = true;
        Ok(())
    }
    fn block(&mut self, index: u64, b: &Value) -> Result<()> {
        match field(b, "type")? {
            "text" => self.text.push_str(field(b, "text")?),
            "thinking" => self.think((index, 0), b["thinking"].as_str().unwrap_or_default()),
            "tool_use" => {
                let args = if b["input"] == json!({}) { String::new() } else { b["input"].to_string() };
                self.calls.insert(index, call(field(b, "id")?, field(b, "name")?, args));
            }
            _ => {}
        }
        Ok(())
    }
    fn check_stop(&mut self, reason: &Value) {
        if !reason.is_null() {
            self.refused |= reason == "refusal";
            self.abnormal_stop |= match reason.as_str() {
                Some("end_turn" | "stop_sequence") => false,
                Some("tool_use") => self.calls.is_empty(),
                _ => true,
            };
        }
    }
    fn messages(&mut self, v: &Value) -> Result<()> {
        let index = v["index"].as_u64().unwrap_or_default();
        match field(v, "type")? {
            "message" => {
                for (i, b) in v["content"].as_array().context("missing message content")?.iter().enumerate() {
                    self.block(i as u64, b)?;
                }
                self.check_stop(&v["stop_reason"]);
                self.finished = true;
            }
            "content_block_start" => self.block(index, &v["content_block"])?,
            "content_block_delta" => {
                let d = &v["delta"];
                match field(d, "type")? {
                    "text_delta" => self.text.push_str(field(d, "text")?),
                    "thinking_delta" => self.think((index, 0), field(d, "thinking")?),
                    "input_json_delta" => self
                        .calls
                        .get_mut(&index)
                        .context("unexpected tool delta")?
                        .function
                        .arguments
                        .push_str(field(d, "partial_json")?),
                    _ => {}
                }
            }
            "message_delta" => self.check_stop(&v["delta"]["stop_reason"]),
            "message_stop" => self.finished = true,
            "error" => bail!("Messages stream failed"),
            _ => {}
        }
        Ok(())
    }
    fn gemini(&mut self, v: &Value) -> Result<()> {
        let candidate = &v["candidates"][0];
        ensure!(v["promptFeedback"]["blockReason"].is_null(), "Gemini blocked this prompt");
        if let Some(parts) = candidate["content"]["parts"].as_array() {
            for part in parts {
                if part["thought"] == true {
                    self.think((0, 0), part["text"].as_str().unwrap_or_default());
                    continue;
                }
                if let Some(text) = part["text"].as_str() {
                    self.text.push_str(text);
                } else if let Some(f) = part.get("functionCall") {
                    let id = f["id"]
                        .as_str()
                        .map(str::to_owned)
                        .unwrap_or_else(|| format!("local_{}", uuid::Uuid::new_v4().simple()));
                    let args = f.get("args").cloned().unwrap_or(json!({}));
                    self.calls
                        .insert(self.calls.len() as u64, call(&id, field(f, "name")?, args.to_string()));
                } else {
                    continue;
                }
                // Signed functionCall parts must be replayed unmodified to Gemini.
                self.parts.push(part.clone());
            }
        }
        if let Some(reason) = candidate["finishReason"].as_str() {
            ensure!(reason == "STOP", "Gemini generation did not finish normally");
            self.finished = true;
        }
        Ok(())
    }
    fn event(
        &mut self,
        protocol: Protocol,
        v: &Value,
        text: &mut impl FnMut(&str),
        progress: &mut impl FnMut(Option<&str>),
        summary: &mut impl FnMut(&str),
    ) -> Result<()> {
        if !v["error"].is_null() {
            return crate::llm::stream_error::fail(&v["error"]);
        }
        if v["type"] == "response.failed" && !v["response"]["error"].is_null() {
            return crate::llm::stream_error::fail(&v["response"]["error"]);
        }
        if v["type"] == "error" && !v["code"].is_null() {
            return crate::llm::stream_error::fail(v);
        }
        let before = self.text.len();
        let thought = self.thought.len();
        let count = self.calls.len();
        match protocol {
            Protocol::Responses => {
                if v["type"] == "response.output_item.added" && v["item"]["type"] == "function_call" {
                    progress(v["item"]["name"].as_str());
                }
                if v["object"] == "response" {
                    self.output(v)?;
                } else {
                    self.responses(v)?;
                }
            }
            Protocol::Messages => {
                // Omitted or delayed reasoning still streams empty deltas. Show progress.
                if v["content_block"]["type"] == "thinking" || v["delta"]["type"] == "thinking_delta" {
                    progress(None);
                }
                self.messages(v)?
            }
            Protocol::Gemini => self.gemini(v)?,
            Protocol::Chat => unreachable!(),
        }
        if self.thought.len() > thought {
            summary(&self.thought[thought..]);
        }
        if self.text.len() > before {
            text(&self.text[before..]);
        }
        for c in self.calls.values().skip(count) {
            progress(Some(&c.function.name));
        }
        Ok(())
    }
    fn finish(self, client: &LlmClient) -> Result<Message> {
        if self.refused {
            return Err(crate::llm::ModelRefusal.into());
        }
        ensure!(!self.abnormal_stop, "Messages generation did not finish normally");
        if !self.finished {
            return Err(anyhow::Error::new(std::io::Error::new(
                std::io::ErrorKind::UnexpectedEof,
                "LLM response ended before completion",
            )));
        }
        ensure!(!self.text.is_empty() || !self.calls.is_empty(), "LLM returned no text or tools");
        let mut reply = Message::assistant(self.text);
        let mut seen = std::collections::HashSet::new();
        for mut call in self.calls.into_values() {
            ensure!(
                !call.id.is_empty() && seen.insert(call.id.clone()) && !call.function.name.is_empty(),
                "invalid tool call"
            );
            if call.function.arguments.is_empty() {
                call.function.arguments = "{}".into();
            }
            ensure!(
                serde_json::from_str::<Value>(&call.function.arguments)?.is_object(),
                "invalid tool arguments"
            );
            reply.tool_calls.push(call);
        }
        if !self.parts.is_empty() && (client.protocol != Protocol::Gemini || !reply.tool_calls.is_empty()) {
            reply.continuation = Some(client.continuation(self.parts));
        }
        Ok(reply)
    }
}

// Codex sometimes omits the output array in its terminal snapshot. Only replay
// whole, indexed items after success; never synthesize a call from deltas.
#[derive(Default)]
struct CodexItems(BTreeMap<u64, Value>);

impl CodexItems {
    fn normalize(&mut self, event: &Value) -> Result<Option<Value>> {
        match event["type"].as_str() {
            Some("response.output_item.done") => {
                let index = event["output_index"].as_u64().context("missing Codex output index")?;
                ensure!(
                    self.0.insert(index, event["item"].clone()).is_none(),
                    "duplicate Codex output index"
                );
            }
            Some("response.completed" | "response.done") => {
                let response = &event["response"];
                ensure!(response.is_object(), "missing Codex response");
                let restore = !self.0.is_empty()
                    && (response["output"].is_null()
                        || response["output"].as_array().is_some_and(Vec::is_empty));
                if restore || event["type"] == "response.done" {
                    ensure!(response["status"] == "completed", "incomplete Codex response");
                    let mut terminal = event.clone();
                    terminal["type"] = json!("response.completed");
                    if restore {
                        ensure!(
                            self.0.keys().copied().eq(0..self.0.len() as u64),
                            "missing Codex output item"
                        );
                        terminal["response"]["output"] =
                            Value::Array(std::mem::take(&mut self.0).into_values().collect());
                    }
                    return Ok(Some(terminal));
                }
            }
            _ => {}
        }
        Ok(None)
    }
}

pub(super) async fn decode(
    client: &LlmClient,
    response: reqwest::Response,
    mut text: impl FnMut(&str),
    mut progress: impl FnMut(Option<&str>),
    mut summary: impl FnMut(&str),
) -> Result<(Message, Usage)> {
    let mut usage = ProviderUsage::default();
    let mut reply = Reply::default();
    let mut codex = (client.account.as_deref() == Some("codex")).then(CodexItems::default);
    let mut event = |v: &Value| -> Result<bool> {
        let normalized = match &mut codex {
            Some(items) => items.normalize(v)?,
            None => None,
        };
        let v = normalized.as_ref().unwrap_or(v);
        usage.update(client.protocol, v);
        reply.event(client.protocol, v, &mut text, &mut progress, &mut summary)?;
        Ok(reply.finished)
    };
    if response
        .headers()
        .get("content-type")
        .and_then(|h| h.to_str().ok())
        .is_some_and(|s| s.starts_with("application/json"))
    {
        let data: Value = response.json().await?;
        if let Some(items) = data.as_array() {
            for item in items {
                event(item)?;
            }
        } else {
            event(&data)?;
        }
    } else {
        let mut chunks = response.bytes_stream();
        let mut line = Vec::new();
        let mut data = String::new();
        'stream: while let Some(chunk) = chunks.next().await {
            let chunk = chunk?;
            for bytes in chunk.split_inclusive(|b| *b == b'\n') {
                line.extend_from_slice(bytes);
                ensure!(line.len() + data.len() <= 16 * 1024 * 1024, "oversized stream event");
                if !line.ends_with(b"\n") {
                    continue;
                }
                let s = std::str::from_utf8(&line)?.trim_end_matches(['\r', '\n']);
                if s.is_empty() && !data.is_empty() {
                    if data.trim() != "[DONE]" && event(&serde_json::from_str(&data)?)? {
                        break 'stream;
                    }
                    data.clear();
                } else if let Some(value) = s.strip_prefix("data:") {
                    data.push_str(value.trim_start());
                    data.push('\n');
                }
                line.clear();
            }
        }
    }
    Ok((reply.finish(client)?, usage.finish(client)))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn client(protocol: Protocol) -> LlmClient {
        let mut c = LlmClient::new("http://example.test".into(), None, "test".into());
        c.protocol = protocol;
        c
    }

    #[test]
    fn codex_items_require_completed_terminal() {
        let mut items = CodexItems::default();
        let mut reply = Reply::default();
        let item = json!({"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","name":"list","arguments":"{}","call_id":"a"}});
        assert!(items.normalize(&item).unwrap().is_none());
        reply.responses(&item).unwrap();
        assert!(!reply.finished && reply.calls.is_empty());
        assert!(
            items.normalize(&json!({"type":"response.done","response":{"status":"incomplete"}})).is_err()
        );
        let terminal = json!({"type":"response.completed","response":{"status":"completed","output":[]}});
        reply.responses(&items.normalize(&terminal).unwrap().unwrap()).unwrap();
        let msg = reply.finish(&client(Protocol::Responses)).unwrap();
        assert_eq!(msg.tool_calls[0].id, "a");
    }

    #[test]
    fn native_stream_errors_keep_retry_hints_and_refusals() {
        let classify = |protocol, event: Value| {
            Reply::default().event(protocol, &event, &mut |_| {}, &mut |_| {}, &mut |_| {}).unwrap_err()
        };
        let err = classify(
            Protocol::Responses,
            json!({"type":"response.failed","response":{"error":{"code":"rate_limit_exceeded", "retry_after":12}}}),
        );
        let transient = err.downcast_ref::<crate::llm::retry::Transient>().unwrap();
        assert_eq!(transient.after, Some(std::time::Duration::from_secs(12)));
        for (protocol, event) in [
            (Protocol::Responses, json!({"type":"error","code":"server_error"})),
            (Protocol::Messages, json!({"type":"error","error":{"type":"overloaded_error"}})),
        ] {
            assert!(classify(protocol, event).is::<crate::llm::retry::Transient>());
        }
        assert!(
            classify(Protocol::Responses, json!({"type":"error","code":"content_filter"}))
                .is::<crate::llm::ModelRefusal>()
        );
    }

    #[test]
    fn partial_and_truncated_calls_never_execute() {
        let c = client(Protocol::Messages);
        for stop in [false, true] {
            let mut r = Reply::default();
            r.block(0, &json!({"type":"tool_use","id":"x","name":"env_list","input":{}})).unwrap();
            if stop {
                r.messages(&json!({"type":"message_delta","delta":{"stop_reason":"max_tokens"}})).unwrap();
                r.messages(&json!({"type":"message_stop"})).unwrap();
            }
            assert!(r.finish(&c).is_err());
        }
    }

    #[test]
    fn missing_terminal_event_is_retryable_but_abnormal_stops_are_not() {
        let c = client(Protocol::Messages);
        let mut r = Reply::default();
        r.block(0, &json!({"type":"text","text":"partial"})).unwrap();
        let error = r.finish(&c).unwrap_err();
        assert_eq!(error.downcast_ref::<std::io::Error>().unwrap().kind(), std::io::ErrorKind::UnexpectedEof);
        for reason in ["max_tokens", "refusal", "model_context_window_exceeded", "pause_turn"] {
            let mut r = Reply::default();
            r.messages(&json!({"type":"message_delta","delta":{"stop_reason":reason}})).unwrap();
            r.messages(&json!({"type":"message_delta","delta":{}})).unwrap();
            r.messages(&json!({"type":"message_stop"})).unwrap();
            r.text = "partial".into();
            let error = r.finish(&c).unwrap_err();
            assert!(!error.is::<std::io::Error>());
            assert_eq!(error.is::<crate::llm::ModelRefusal>(), reason == "refusal");
        }
    }

    #[test]
    fn reasoning_text_is_displayed_but_never_answered_or_replayed() {
        let run = |protocol, events: &[Value]| {
            let c = client(protocol);
            let (mut r, mut shown, mut order, mut waits) = (Reply::default(), String::new(), vec![], 0);
            for v in events {
                let log = std::cell::RefCell::new(&mut order);
                r.event(
                    protocol,
                    v,
                    &mut |_| log.borrow_mut().push("text"),
                    &mut |name| waits += usize::from(name.is_none()),
                    &mut |s| {
                        shown.push_str(s);
                        log.borrow_mut().push("thought");
                    },
                )
                .unwrap();
            }
            let reply = r.finish(&c).unwrap();
            assert_eq!(reply.content.as_deref(), Some("answer"));
            assert!(!serde_json::to_string(&reply).unwrap().contains("one"));
            assert_eq!(order.last(), Some(&"text"));
            (shown, waits)
        };
        let delta = |i: u64, d: Value| json!({"type":"content_block_delta","index":i,"delta":d});
        let (shown, waits) = run(
            Protocol::Messages,
            &[
                json!({"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}),
                delta(0, json!({"type":"thinking_delta","thinking":""})),
                delta(0, json!({"type":"thinking_delta","thinking":"one"})),
                delta(0, json!({"type":"signature_delta","signature":"opaque"})),
                delta(1, json!({"type":"thinking_delta","thinking":"two"})),
                delta(2, json!({"type":"text_delta","text":"answer"})),
                json!({"type":"message_stop"}),
            ],
        );
        assert_eq!((shown.as_str(), waits), ("one\n\ntwo", 4));
        let (shown, _) = run(
            Protocol::Gemini,
            &[json!({"candidates":[{"finishReason":"STOP","content":{"parts":[
                {"thought":true,"text":"one "},{"thought":true,"text":"two"},{"text":"answer"}]}}]})],
        );
        assert_eq!(shown, "one two");
        let done = json!({"type":"response.completed","response":{"output":[
            {"type":"reasoning","summary":[{"type":"summary_text","text":"one"},{"type":"summary_text","text":"two"}]},
            {"type":"message","content":[{"text":"answer"}]}]}});
        let part = |i: u64, s: &str| json!({"type":"response.reasoning_summary_text.delta","output_index":0,"summary_index":i,"delta":s});
        // The terminal snapshot repeats streamed reasoning; show it once.
        assert_eq!(run(Protocol::Responses, &[part(0, "one"), part(1, "two"), done.clone()]).0, "one\n\ntwo");
        assert_eq!(run(Protocol::Responses, &[done]).0, "one\n\ntwo");
    }

    #[test]
    fn completed_envelope_does_not_override_incomplete_call() {
        let mut r = Reply::default();
        assert!(r.output(&json!({"status":"completed","error":null,"output":[{"type":"function_call","status":"incomplete","call_id":"a","name":"env_list","arguments":"{}"}]})).is_err());
    }

    #[test]
    fn parallel_responses_preserve_call_ids_and_reject_non_objects() {
        let c = client(Protocol::Responses);
        for args in ["{}", "[]", "{"] {
            let mut r = Reply::default();
            r.output(
                &json!({"output":[{"type":"function_call","call_id":"a","name":"env_list","arguments":"{}"},
            {"type":"function_call","call_id":"b","name":"env_list","arguments":args}]}),
            )
            .unwrap();
            let result = r.finish(&c);
            if args == "{}" {
                assert_eq!(result.unwrap().tool_calls[1].id, "b");
            } else {
                assert!(result.is_err());
            }
        }
    }

    #[test]
    fn signed_parts_are_scoped_to_one_model_and_connection() {
        let mut c = client(Protocol::Gemini);
        let mut r = Reply::default();
        r.gemini(&json!({"candidates":[{"finishReason":"STOP","content":{"parts":[{"functionCall":{"name":"env_list","args":{}},"thoughtSignature":"opaque"}]}}]})).unwrap();
        let history = [r.finish(&c).unwrap()];
        let body = |c: &LlmClient| c.native_request(&history, &[]).unwrap().1.to_string();
        assert!(body(&c).contains("opaque"));
        c.model = "another".into();
        assert!(!body(&c).contains("opaque"));
        c.model = "test".into();
        c.provider_id = uuid::Uuid::new_v4();
        assert!(!body(&c).contains("opaque"));
        c.model = "../other".into();
        assert!(c.native_request(&history, &[]).is_err());
    }
}
