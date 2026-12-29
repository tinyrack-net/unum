//! Native protocol dispatch. Only completed tool calls enter the agent loop.
mod account;
mod requests;
mod stream;
use super::{ListError, LlmClient, Message, Protocol, ToolSpec, Usage};
use anyhow::{Context, Result, ensure};
use serde_json::Value;

fn output_limit(item: &Value) -> Option<usize> {
    super::reported_output(&item["max_tokens"])
}

// Only used when the endpoint cannot report a positive synchronous limit.
fn messages_fallback(model: &str) -> usize {
    let id = model.rsplit('/').next().unwrap_or(model);
    match id {
        "claude-opus-5-5" | "claude-sonnet-5-5" | "claude-haiku-5-5" | "claude-fable-5-2"
        | "claude-opus-5" | "claude-sonnet-5" | "claude-opus-4-8" | "claude-opus-4-7" | "claude-opus-4-6" => {
            128_000
        }
        "claude-sonnet-4-6" => 64_000,
        _ if ["claude-sonnet-4-", "claude-haiku-4-5", "claude-3-7-sonnet"]
            .iter()
            .any(|p| id.starts_with(p)) =>
        {
            64_000
        }
        _ if id.starts_with("claude-opus-4-") => 32_000,
        _ if id.starts_with("claude-3-5-") => 8192,
        // Compatibility with older models and gateways without a Models API.
        _ => 4096,
    }
}

impl LlmClient {
    async fn messages_limit(&self, requested: Option<usize>) -> usize {
        let limit = *self
            .messages_output
            .get_or_init(|| async {
                let model = &self.model;
                // A manually entered ID or alias may not have appeared in discovery.
                // Only allow a single URL segment on the configured transport.
                // Account credentials authorize the catalog, not arbitrary model paths.
                if self.account.is_none()
                    && !model.is_empty()
                    && !matches!(model.as_str(), "." | "..")
                    && model.bytes().all(|c| c.is_ascii_alphanumeric() || b"-_.".contains(&c))
                {
                    let lookup = async {
                        let req = self.transport.get(&format!("models/{model}"));
                        let response = self.transport.send(req).await.ok()?.error_for_status().ok()?;
                        output_limit(&response.json::<Value>().await.ok()?)
                    };
                    if let Ok(Some(limit)) =
                        tokio::time::timeout(std::time::Duration::from_secs(3), lookup).await
                    {
                        return limit;
                    }
                }
                messages_fallback(model)
            })
            .await;
        requested.map_or(limit, |n| n.min(limit))
    }

    pub(super) async fn chat_once(
        &self,
        messages: &[Message],
        tools: &[ToolSpec],
        max_tokens: Option<usize>,
        on_text: impl FnMut(&str),
        on_progress: impl FnMut(Option<&str>),
        on_summary: impl FnMut(&str),
    ) -> Result<(Message, Usage)> {
        // Leave the default generation length to the provider in automatic mode.
        // An explicit ceiling must never raise a smaller per-request budget.
        let max_tokens = match (max_tokens, self.output_override) {
            (Some(n), Some(cap)) => Some(n.min(cap)),
            (n, cap) => n.or(cap),
        };
        if self.protocol == Protocol::Chat {
            return self
                .chat_completions(messages, tools, max_tokens, on_text, on_progress, on_summary)
                .await;
        }
        let (path, mut body) = self.native_request(messages, tools)?;
        match (self.protocol, max_tokens) {
            (Protocol::Messages, requested) => {
                body["max_tokens"] = self.messages_limit(requested).await.into()
            }
            (Protocol::Responses, Some(n)) => {
                let minimum = if self.account.as_deref() == Some("codex") { 16 } else { 0 };
                body["max_output_tokens"] = n.max(minimum).into();
            }
            (Protocol::Gemini, Some(n)) => body["generationConfig"]["maxOutputTokens"] = n.into(),
            _ => {}
        }
        let resp = self
            .transport
            .send_stream(self.native_inference(&path, &body)?)
            .await
            .context("LLM request failed")?;
        let resp = super::check_response(resp).await?;
        stream::decode(self, resp, on_text, on_progress, on_summary).await
    }

    /// One page of a model list.
    pub(super) async fn list_page(&self, req: reqwest::RequestBuilder) -> Result<Value, ListError> {
        let response = self.transport.send(req).await.map_err(|e| ListError::transport(&e))?;
        let status = response.status();
        let body = response.bytes().await.map_err(|_| ListError::Unreachable)?;
        if !status.is_success() {
            return Err(ListError::status(status.as_u16(), &body));
        }
        serde_json::from_slice(&body).map_err(|_| ListError::Unsupported)
    }

    pub async fn models(&self) -> Result<Vec<super::Discovered>, ListError> {
        if self.account.as_deref() == Some("codex") {
            return self.codex_models().await;
        }
        if matches!(self.protocol, Protocol::Chat | Protocol::Responses) {
            return self.chat_models().await;
        }
        let mut ids = Vec::new();
        let mut cursor: Option<String> = None;
        let gemini = self.protocol == Protocol::Gemini;
        for _ in 0..32 {
            let mut req = self
                .account_headers(self.transport.get("models"))
                .query(&[(if gemini { "pageSize" } else { "limit" }, 100)]);
            if let Some(page) = &cursor {
                req = req.query(&[(if gemini { "pageToken" } else { "after_id" }, page)]);
            }
            let data = self.list_page(req).await?;
            let entries =
                data[if gemini { "models" } else { "data" }].as_array().ok_or(ListError::Unsupported)?;
            for item in entries {
                if gemini
                    && item["supportedGenerationMethods"]
                        .as_array()
                        .is_some_and(|methods| !methods.iter().any(|v| v == "generateContent"))
                {
                    continue;
                }
                if let Some(name) = item[if gemini { "name" } else { "id" }].as_str() {
                    ids.push(discovered(name, item, gemini));
                }
            }
            let next = if gemini {
                data["nextPageToken"].as_str()
            } else if data["has_more"] == true {
                data["last_id"].as_str()
            } else {
                None
            };
            // A repeated cursor would only return the same page again.
            let Some(next) = next.filter(|s| !s.is_empty() && cursor.as_deref() != Some(s)) else { break };
            cursor = Some(next.to_owned());
        }
        ids.sort_by(|a: &super::Discovered, b| a.id.cmp(&b.id));
        ids.dedup_by(|a, b| a.id == b.id);
        Ok(ids)
    }
}

fn discovered(name: &str, item: &Value, gemini: bool) -> super::Discovered {
    let output = if gemini { super::reported_output(&item["outputTokenLimit"]) } else { output_limit(item) };
    super::Discovered::from_item(
        name.trim_start_matches("models/"),
        item,
        output,
        super::effort::reported(item),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn gemini_reports_separate_token_limits() {
        let item = json!({"inputTokenLimit":1048576,"outputTokenLimit":65536});
        let model = discovered("models/test", &item, true);
        assert_eq!(model.window, Some(1_048_576));
        assert_eq!(model.input, Some(1_048_576));
        assert_eq!(model.output, Some(65_536));
    }

    #[tokio::test]
    async fn messages_uses_output_not_context_and_preserves_smaller_budgets() {
        assert_eq!(output_limit(&json!({"max_input_tokens":1000000,"max_tokens":64000})), Some(64000));
        for value in [json!(null), json!(0), json!(-1), json!("64000")] {
            assert_eq!(output_limit(&json!({"max_tokens":value})), None);
        }
        let mut client =
            LlmClient::new("http://invalid.test".into(), None, "gateway/claude-sonnet-4-6".into());
        client.protocol = Protocol::Messages;
        assert_eq!(client.messages_limit(None).await, 64000);
        assert_eq!(client.messages_limit(Some(1500)).await, 1500);
        assert_eq!(client.messages_limit(Some(99999)).await, 64000);
        assert_eq!(messages_fallback("claude-opus-4-6"), 128000);
        assert_eq!(messages_fallback("claude-3-haiku-20240307"), 4096);
    }
}
