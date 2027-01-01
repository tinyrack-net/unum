//! Provider counters are cumulative snapshots, sometimes split across stream events.
use super::{LlmClient, Protocol, Usage};
use serde_json::Value;

#[derive(Debug, Default)]
pub(super) struct ProviderUsage {
    input: Option<usize>,
    output: Option<usize>,
    cache_read: Option<usize>,
    cache_creation: Option<usize>,
    reasoning: Option<usize>,
}

fn count(value: &Value) -> Option<usize> {
    value.as_u64().and_then(|n| usize::try_from(n).ok())
}

impl ProviderUsage {
    // Chat passes its usage object; native protocols pass the whole event.
    pub(super) fn update(&mut self, protocol: Protocol, event: &Value) {
        let (input, output, read) = match protocol {
            Protocol::Chat => {
                self.reasoning =
                    count(&event["completion_tokens_details"]["reasoning_tokens"]).or(self.reasoning);
                let details = &event["prompt_tokens_details"];
                self.cache_creation = count(&details["cache_write_tokens"]).or(self.cache_creation);
                // Bifrost can report the same read count under both names.
                let read = count(&details["cached_tokens"])
                    .or_else(|| count(&details["cached_read_tokens"]))
                    .or_else(|| count(&event["prompt_cache_hit_tokens"]));
                (count(&event["prompt_tokens"]), count(&event["completion_tokens"]), read)
            }
            Protocol::Responses => {
                let u = event.pointer("/response/usage").unwrap_or(&event["usage"]);
                self.reasoning = count(&u["output_tokens_details"]["reasoning_tokens"]).or(self.reasoning);
                self.cache_creation =
                    count(&u["input_tokens_details"]["cache_write_tokens"]).or(self.cache_creation);
                (
                    count(&u["input_tokens"]),
                    count(&u["output_tokens"]),
                    count(&u["input_tokens_details"]["cached_tokens"]),
                )
            }
            Protocol::Messages => {
                let u = event.pointer("/message/usage").unwrap_or(&event["usage"]);
                self.cache_creation = count(&u["cache_creation_input_tokens"]).or(self.cache_creation);
                (count(&u["input_tokens"]), count(&u["output_tokens"]), count(&u["cache_read_input_tokens"]))
            }
            Protocol::Gemini => {
                let u = &event["usageMetadata"];
                self.reasoning = count(&u["thoughtsTokenCount"]).or(self.reasoning);
                let output = count(&u["candidatesTokenCount"]);
                (count(&u["promptTokenCount"]), output, count(&u["cachedContentTokenCount"]))
            }
        };
        self.input = input.or(self.input);
        self.output = output.or(self.output);
        self.cache_read = read.or(self.cache_read);
    }

    fn totals(&self, protocol: Protocol) -> Usage {
        // Only Anthropic excludes cache reads and creation from input_tokens.
        let input = match protocol {
            Protocol::Messages => self.input.map(|n| {
                n.saturating_add(self.cache_read.unwrap_or_default())
                    .saturating_add(self.cache_creation.unwrap_or_default())
            }),
            _ => self.input,
        };
        let output = match protocol {
            Protocol::Gemini => self.output.map(|n| n.saturating_add(self.reasoning.unwrap_or_default())),
            _ => self.output,
        };
        Usage { input, output }
    }

    pub(super) fn finish(self, client: &LlmClient) -> Usage {
        let totals = self.totals(client.protocol);
        crate::turn_log::record_usage(unum_proto::client::UsageCall {
            model: client.model.clone(),
            input: totals.input,
            output: totals.output,
            cache_read: self.cache_read,
            cache_creation: self.cache_creation,
            reasoning: self.reasoning,
        });
        let measured = totals.input.zip(self.cache_read).filter(|(total, hits)| hits <= total);
        let uncached = measured.map(|(total, hits)| total - hits);
        let ratio = measured.filter(|(n, _)| *n > 0).map(|(n, hits)| hits as f64 / n as f64);
        // Option fields omit unavailable measurements but retain explicit zeroes.
        let turn = crate::turn_log::current();
        tracing::info!(
            event = turn.as_ref().map(|_| "llm.usage"),
            conversation_id = turn.as_ref().map(|ctx| tracing::field::display(ctx.conversation_id)),
            turn_id = turn.as_ref().map(|ctx| tracing::field::display(ctx.turn_id)),
            step = turn.as_ref().map(|ctx| ctx.step),
            trigger = turn.as_ref().map(|ctx| ctx.trigger),
            protocol = ?client.protocol,
            provider_id = %client.provider_id,
            model = %client.model,
            input_tokens = totals.input,
            output_tokens = totals.output,
            cache_read_input_tokens = self.cache_read,
            cache_creation_input_tokens = self.cache_creation,
            uncached_input_tokens = uncached,
            cache_hit_ratio = ratio,
            "LLM token usage"
        );
        totals
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[tokio::test]
    async fn records_one_call_per_completion_with_inclusive_reasoning() {
        use uuid::Uuid;
        crate::turn_log::scope(Uuid::new_v4(), Uuid::new_v4(), "user", async {
            let mut client = LlmClient::new(String::new(), None, "test".into());
            for (protocol, event, details) in [
                (
                    Protocol::Chat,
                    json!({"completion_tokens":9}),
                    json!({"completion_tokens_details":{"reasoning_tokens":3}}),
                ),
                (
                    Protocol::Responses,
                    json!({"usage":{"output_tokens":9}}),
                    json!({"response":{"usage":{"output_tokens_details":{"reasoning_tokens":3}}}}),
                ),
                (
                    Protocol::Gemini,
                    json!({"usageMetadata":{"candidatesTokenCount":6}}),
                    json!({"usageMetadata":{"thoughtsTokenCount":3}}),
                ),
            ] {
                client.protocol = protocol;
                let mut usage = ProviderUsage::default();
                usage.update(protocol, &event);
                usage.update(protocol, &details);
                usage.update(protocol, &details);
                usage.finish(&client);
            }
            ProviderUsage::default().finish(&client);
            let calls = crate::turn_log::take_usage();
            assert_eq!(calls.len(), 4);
            for call in &calls[..3] {
                assert_eq!(call.model, "test");
                assert_eq!((call.output, call.reasoning), (Some(9), Some(3)));
            }
            assert_eq!((calls[3].output, calls[3].reasoning), (None, None));
        })
        .await;
    }

    #[test]
    fn bifrost_chat_reads_are_aliases_and_writes_are_inclusive() {
        let mut usage = ProviderUsage::default();
        let event = json!({"prompt_tokens":100,"prompt_tokens_details":{
            "cached_read_tokens":64,"cached_tokens":64,"cache_write_tokens":8
        }});
        for _ in 0..2 {
            usage.update(Protocol::Chat, &event);
        }
        usage.update(Protocol::Chat, &json!({"completion_tokens":12}));
        assert_eq!(usage.totals(Protocol::Chat).input, Some(100));
        assert_eq!((usage.cache_read, usage.cache_creation), (Some(64), Some(8)));

        let mut usage = ProviderUsage::default();
        usage.update(Protocol::Chat, &json!({"prompt_tokens_details":{"cached_read_tokens":32}}));
        assert_eq!((usage.cache_read, usage.cache_creation), (Some(32), None));
        usage.update(
            Protocol::Chat,
            &json!({"prompt_tokens_details":{"cached_tokens":0,"cache_write_tokens":0}}),
        );
        assert_eq!((usage.cache_read, usage.cache_creation), (Some(0), Some(0)));
    }

    #[test]
    fn inclusive_prompt_totals_do_not_double_count_cache_hits() {
        for (protocol, event, output) in [
            (
                Protocol::Chat,
                json!({"prompt_tokens":21,"prompt_tokens_details":{"cached_tokens":8},"completion_tokens":3}),
                3,
            ),
            (
                Protocol::Chat,
                json!({"prompt_tokens":21,"prompt_cache_hit_tokens":8,"completion_tokens":3}),
                3,
            ),
            (
                Protocol::Responses,
                json!({"response":{"usage":{"input_tokens":21,"input_tokens_details":{"cached_tokens":8},"output_tokens":9}}}),
                9,
            ),
            (
                Protocol::Gemini,
                json!({"usageMetadata":{"promptTokenCount":21,"cachedContentTokenCount":8,"candidatesTokenCount":3,"thoughtsTokenCount":4}}),
                7,
            ),
        ] {
            let mut usage = ProviderUsage::default();
            usage.update(protocol, &event);
            usage.update(protocol, &event);
            let totals = usage.totals(protocol);
            assert_eq!((totals.input, totals.output), (Some(21), Some(output)));
            assert_eq!((usage.cache_read, usage.cache_creation), (Some(8), None));
        }
    }

    #[test]
    fn anthropic_merges_partial_snapshots_and_adds_cache_tokens_once() {
        let mut usage = ProviderUsage::default();
        let start = json!({"message":{"usage":{
            "input_tokens":8,"cache_read_input_tokens":2,"cache_creation_input_tokens":4,"output_tokens":1
        }}});
        usage.update(Protocol::Messages, &start);
        usage.update(Protocol::Messages, &start);
        usage.update(Protocol::Messages, &json!({"usage":{"output_tokens":12}}));
        let totals = usage.totals(Protocol::Messages);
        assert_eq!((totals.input, totals.output), (Some(14), Some(12)));
        assert_eq!((usage.cache_read, usage.cache_creation), (Some(2), Some(4)));
    }

    #[test]
    fn unsupported_or_invalid_cache_counts_are_not_zero() {
        for (protocol, event) in [
            (Protocol::Chat, json!({"prompt_tokens_details":{"cached_tokens":0}})),
            (Protocol::Responses, json!({"usage":{"input_tokens_details":{"cached_tokens":0}}})),
            (
                Protocol::Messages,
                json!({"usage":{"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}),
            ),
            (Protocol::Gemini, json!({"usageMetadata":{"cachedContentTokenCount":0}})),
        ] {
            let mut usage = ProviderUsage::default();
            usage.update(
                protocol,
                &json!({"prompt_tokens_details":{"cached_tokens":-1},"usage":{},"usageMetadata":{}}),
            );
            assert_eq!((usage.cache_read, usage.cache_creation), (None, None));
            usage.update(protocol, &event);
            assert_eq!(usage.cache_read, Some(0));
            assert_eq!(usage.cache_creation, (protocol == Protocol::Messages).then_some(0));
        }
    }
}
