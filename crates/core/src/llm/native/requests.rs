use super::*;
use serde_json::json;

#[cfg(test)]
#[test]
fn image_content_is_native_and_history_has_no_bytes() {
    let mut client = LlmClient::new("http://localhost".into(), None, "native".into());
    let mut m = Message::user("photo");
    m.media.push(crate::llm::MediaPart {
        source: Default::default(),
        attachment: uuid::Uuid::new_v4(),
        mime: "image/png".into(),
        width: 1,
        height: 1,
        data: Some("YWJj".into()),
    });
    assert!(!serde_json::to_string(&m).unwrap().contains("YWJj"));
    assert!(m.without_images().media.is_empty());
    for (protocol, path, value) in [
        (Protocol::Responses, "/input/0/content/1/image_url", "data:image/png;base64,YWJj"),
        (Protocol::Messages, "/messages/0/content/1/source/data", "YWJj"),
        (Protocol::Gemini, "/contents/0/parts/1/inlineData/data", "YWJj"),
    ] {
        client.protocol = protocol;
        let (_, body) = client.native_request(std::slice::from_ref(&m), &[]).unwrap();
        assert_eq!(body.pointer(path).unwrap(), value);
    }
    m.media[0].source = crate::media::Source::Audio { start_ms: 0, end_ms: None, duration_ms: 1000 };
    m.media[0].mime = "audio/wav".into();
    client.protocol = Protocol::Gemini;
    let (_, body) = client.native_request(std::slice::from_ref(&m), &[]).unwrap();
    assert_eq!(body["contents"][0]["parts"][1]["inlineData"], json!({"mimeType":"audio/wav","data":"YWJj"}));
    for p in [Protocol::Responses, Protocol::Messages] {
        client.protocol = p;
        assert!(!client.accepts_audio());
        assert!(client.native_request(std::slice::from_ref(&m), &[]).is_err());
    }
}

#[cfg(test)]
#[test]
fn thinking_level_uses_each_protocols_field_and_is_absent_by_default() {
    let mut client = LlmClient::new("http://localhost".into(), None, "native".into());
    for (protocol, path) in [
        (Protocol::Responses, "/reasoning/effort"),
        (Protocol::Messages, "/output_config/effort"),
        (Protocol::Gemini, "/generationConfig/thinkingConfig/thinkingLevel"),
    ] {
        client.protocol = protocol;
        client.effort = None;
        let (_, body) = client.native_request(&[Message::user("hi")], &[]).unwrap();
        assert_eq!(body.pointer(path), None);
        client.effort = Some("xhigh".into());
        let (_, body) = client.native_request(&[Message::user("hi")], &[]).unwrap();
        assert_eq!(body.pointer(path).unwrap(), "xhigh");
    }
    client.protocol = Protocol::Responses;
    client.model = "gpt-5.5".into();
    let (_, body) = client.native_request(&[Message::user("hi")], &[]).unwrap();
    assert_eq!(body["reasoning"], json!({"summary":"auto","effort":"xhigh"}));
}

#[cfg(test)]
#[test]
fn reasoning_text_is_requested_only_from_models_that_already_think() {
    let mut client = LlmClient::new("http://localhost".into(), None, "native".into());
    let body = |c: &LlmClient| c.native_request(&[Message::user("hi")], &[]).unwrap().1;
    client.protocol = Protocol::Messages;
    for (model, asks) in [
        ("claude-opus-5-6", true),
        ("anthropic/claude-haiku-5-5", true),
        // Thinking is off by default. Displaying it must not turn it on.
        ("claude-opus-4-8", false),
        ("claude-sonnet-4-20250514", false),
        ("claude-3-haiku-20240307", false),
        ("native", false),
    ] {
        client.model = model.into();
        let expected = if asks { json!({"type":"adaptive","display":"summarized"}) } else { Value::Null };
        assert_eq!(body(&client)["thinking"], expected, "{model}");
    }
    client.protocol = Protocol::Gemini;
    for (model, asks) in [
        ("models/gemini-2.5-pro", true),
        ("gemini-4-hydrogen", true),
        ("gemini-2.0-flash", false),
        ("gemini-2.5-flash-image", false),
        ("native", false),
    ] {
        client.model = model.into();
        let expected = if asks { json!({"thinkingConfig":{"includeThoughts":true}}) } else { Value::Null };
        assert_eq!(body(&client)["generationConfig"], expected, "{model}");
    }
}

/// Claude 5 and later think by default but omit the text unless asked.
fn claude_thinks_by_default(model: &str) -> bool {
    let mut parts = model.rsplit('/').next().unwrap_or(model).split('-');
    parts.next() == Some("claude")
        && parts.next().is_some()
        && parts.next().and_then(|n| n.parse::<u32>().ok()).is_some_and(|n| (5..100).contains(&n))
}

/// The API rejects a thinking config for Gemini models without thinking.
fn gemini_thinks(model: &str) -> bool {
    let Some(rest) = model.rsplit('/').next().unwrap_or(model).strip_prefix("gemini-") else { return false };
    let version = rest.split('-').next().unwrap_or_default().parse::<f32>().unwrap_or_default();
    version >= 2.5 && !["image", "tts", "audio", "live", "embedding"].iter().any(|s| rest.contains(s))
}

impl LlmClient {
    pub(super) fn native_request(&self, messages: &[Message], tools: &[ToolSpec]) -> Result<(String, Value)> {
        let system = messages
            .iter()
            .filter(|m| m.role == "system")
            .filter_map(|m| m.content.as_deref())
            .collect::<Vec<_>>()
            .join("\n\n");
        let mut history: Vec<Value> = vec![];
        let mut names = std::collections::HashMap::new();
        let gemini = self.protocol == Protocol::Gemini;
        for m in messages.iter().filter(|m| m.role != "system") {
            ensure!(
                gemini || !m.media.iter().any(|p| p.source.audio()),
                "This protocol cannot accept audio input"
            );
            let text = m.content.as_deref().unwrap_or_default();
            let role =
                if m.role == "assistant" { if gemini { "model" } else { "assistant" } } else { "user" };
            let saved = self.saved(m);
            for call in &m.tool_calls {
                names.insert(call.id.as_str(), call.function.name.as_str());
            }
            if self.protocol == Protocol::Responses {
                if let Some(id) = &m.tool_call_id {
                    history.push(json!({"type":"function_call_output","call_id":id,"output":text}));
                    continue;
                }
                if let Some(c) = saved {
                    history.extend(c.parts.iter().cloned());
                }
                if !m.media.is_empty() {
                    let mut content = vec![];
                    if !text.is_empty() {
                        content.push(json!({"type":"input_text","text":text}));
                    }
                    for image in &m.media {
                        if let Some(url) = image.data_url() {
                            content.push(json!({"type":"input_image","image_url":url}));
                        }
                    }
                    history.push(json!({"role":role,"content":content}));
                } else if !text.is_empty() {
                    history.push(json!({"role":role,"content":text}));
                }
                for call in &m.tool_calls {
                    history.push(json!({"type":"function_call","call_id":call.id,"name":call.function.name,"arguments":call.function.arguments}));
                }
                continue;
            }
            let mut parts = vec![];
            if let Some(id) = &m.tool_call_id {
                if gemini {
                    let name = names.get(id.as_str()).context("missing function name for tool result")?;
                    let mut result = json!({"name":name,"response":{"output":text}});
                    if !id.starts_with("local_") {
                        result["id"] = json!(id);
                    }
                    parts.push(json!({"functionResponse":result}));
                } else {
                    parts.push(json!({"type":"tool_result","tool_use_id":id,"content":text}));
                }
            } else if gemini && let Some(c) = saved {
                parts.clone_from(&c.parts);
            } else {
                if !text.is_empty() {
                    parts.push(if gemini {
                        json!({"text":text})
                    } else {
                        json!({"type":"text","text":text})
                    });
                }
                for image in &m.media {
                    let Some(data) = image.data.as_deref() else { continue };
                    parts.push(if gemini {
                        json!({"inlineData":{"mimeType":image.mime,"data":data}})
                    } else {
                        json!({"type":"image","source":{"type":"base64","media_type":image.mime,"data":data}})
                    });
                }
                for call in &m.tool_calls {
                    let args: Value = serde_json::from_str(&call.function.arguments)
                        .context("invalid previous tool input")?;
                    if gemini {
                        parts.push(
                            json!({"functionCall":{"name":call.function.name,"args":args,"id":call.id}}),
                        );
                    } else {
                        parts.push(
                            json!({"type":"tool_use","id":call.id,"name":call.function.name,"input":args}),
                        );
                    }
                }
            }
            if parts.is_empty() {
                continue;
            }
            let key = if gemini { "parts" } else { "content" };
            if let Some(last) = history.last_mut().filter(|v| v["role"] == role) {
                last[key].as_array_mut().context("invalid message parts")?.extend(parts);
            } else {
                history.push(json!({"role":role,(key):parts}));
            }
        }
        let declarations:Vec<_>=tools.iter().map(|t|{
            let f=&t.function;
            match self.protocol {
                Protocol::Responses=>json!({"type":"function","name":f.name,"description":f.description,"parameters":f.parameters,"strict":false}),
                Protocol::Messages=>json!({"name":f.name,"description":f.description,"input_schema":f.parameters}),
                Protocol::Gemini=>json!({"name":f.name,"description":f.description,"parametersJsonSchema":f.parameters}),
                Protocol::Chat=>unreachable!(),
            }
        }).collect();
        let (path, mut body) = match self.protocol {
            Protocol::Responses => (
                "responses".to_owned(),
                json!({"model":self.model,"instructions":system,"input":history,"stream":true,"store":false,"include":["reasoning.encrypted_content"]}),
            ),
            Protocol::Messages => (
                if self.account.as_deref() == Some("claude") { "messages?beta=true" } else { "messages" }
                    .to_owned(),
                json!({"model":self.model,"system":system,"messages":history,"stream":true}),
            ),
            Protocol::Gemini => {
                let model = self.model.strip_prefix("models/").unwrap_or(&self.model);
                ensure!(
                    !model.is_empty()
                        && model.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b)),
                    "Invalid Gemini model ID"
                );
                (
                    format!("models/{model}:streamGenerateContent?alt=sse"),
                    json!({"systemInstruction":{"parts":[{"text":system}]},"contents":history}),
                )
            }
            Protocol::Chat => unreachable!(),
        };
        if system.is_empty() && self.protocol != Protocol::Responses {
            let fields = body.as_object_mut().context("invalid request body")?;
            fields.remove("system");
            fields.remove("systemInstruction");
        }
        if self.protocol == Protocol::Responses
            && ["gpt-5", "gpt-6", "o3", "o4-mini"].iter().any(|prefix| self.model.starts_with(prefix))
            && !self.model.contains("chat")
        {
            body["reasoning"] = json!({"summary":"auto"});
        }
        // Ask for the text of reasoning that happens anyway. The connection's own
        // extra fields win, since body fields would otherwise replace them.
        match self.protocol {
            Protocol::Messages
                if claude_thinks_by_default(&self.model) && !self.transport.has_extra("thinking") =>
            {
                body["thinking"] = json!({"type":"adaptive","display":"summarized"});
            }
            Protocol::Gemini
                if gemini_thinks(&self.model) && !self.transport.has_extra("generationConfig") =>
            {
                body["generationConfig"]["thinkingConfig"]["includeThoughts"] = json!(true);
            }
            _ => {}
        }
        if let Some(level) = &self.effort {
            match self.protocol {
                Protocol::Responses => body["reasoning"]["effort"] = json!(level),
                Protocol::Messages => body["output_config"]["effort"] = json!(level),
                Protocol::Gemini => {
                    body["generationConfig"]["thinkingConfig"]["thinkingLevel"] = json!(level)
                }
                Protocol::Chat => unreachable!(),
            }
        }
        if !declarations.is_empty() {
            body["tools"] = if gemini {
                json!([{"functionDeclarations":declarations}])
            } else {
                Value::Array(declarations)
            };
        }
        Ok((path, body))
    }
}
