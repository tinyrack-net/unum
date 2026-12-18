//! Native protocol dispatch. Only completed tool calls enter the agent loop.
mod requests;
mod stream;
use super::{LlmClient, Message, Protocol, ToolSpec};
use anyhow::{Context, Result, ensure};
use serde_json::Value;

impl LlmClient {
    pub async fn chat_stream(
        &self,
        messages: &[Message],
        tools: &[ToolSpec],
        max_tokens: Option<usize>,
        on_text: impl FnMut(&str),
        on_progress: impl FnMut(Option<&str>),
        on_summary: impl FnMut(&str),
    ) -> Result<(Message, Option<usize>)> {
        if self.protocol == Protocol::Chat {
            return self
                .chat_completions(messages, tools, max_tokens, on_text, on_progress, on_summary)
                .await;
        }
        let (path, mut body) = self.native_request(messages, tools)?;
        if let Some(n) = max_tokens {
            match self.protocol {
                Protocol::Responses => body["max_output_tokens"] = n.into(),
                Protocol::Messages => body["max_tokens"] = n.into(),
                Protocol::Gemini => body["generationConfig"]["maxOutputTokens"] = n.into(),
                Protocol::Chat => unreachable!(),
            }
        }
        let resp = self
            .transport
            .send(self.transport.post(&path).json(&body))
            .await
            .context("LLM request failed")?;
        let resp = super::check_response(resp).await?;
        Ok((stream::decode(self, resp, on_text, on_progress, on_summary).await?, None))
    }

    pub async fn models(&self) -> Result<Vec<(String, Option<usize>)>> {
        if matches!(self.protocol, Protocol::Chat | Protocol::Responses) {
            return self.chat_models().await;
        }
        let mut ids = Vec::new();
        let mut cursor = None;
        let gemini = self.protocol == Protocol::Gemini;
        for _ in 0..32 {
            let mut req =
                self.transport.get("models").query(&[(if gemini { "pageSize" } else { "limit" }, 100)]);
            if let Some(page) = &cursor {
                req = req.query(&[(if gemini { "pageToken" } else { "after_id" }, page)]);
            }
            let response = self.transport.send(req).await?;
            ensure!(response.status().is_success(), "Model discovery returned {}", response.status());
            let data: Value = response.json().await?;
            let entries =
                data[if gemini { "models" } else { "data" }].as_array().context("missing model list")?;
            for item in entries {
                if gemini
                    && item["supportedGenerationMethods"]
                        .as_array()
                        .is_some_and(|methods| !methods.iter().any(|v| v == "generateContent"))
                {
                    continue;
                }
                if let Some(name) = item[if gemini { "name" } else { "id" }].as_str() {
                    ids.push((name.trim_start_matches("models/").to_owned(), super::detected(item)));
                }
            }
            let next = if gemini {
                data["nextPageToken"].as_str()
            } else if data["has_more"] == true {
                data["last_id"].as_str()
            } else {
                None
            };
            let Some(next) = next.filter(|s| !s.is_empty()) else { break };
            ensure!(cursor.as_deref() != Some(next), "repeated model cursor");
            cursor = Some(next.to_owned());
        }
        ids.sort();
        ids.dedup();
        Ok(ids)
    }
}
