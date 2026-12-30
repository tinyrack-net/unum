//! Retry only the current inference. No dispatcher, history replay or tool execution here.
use super::{LlmClient, Message, ToolSpec, Usage};
use anyhow::Result;
use std::time::{Duration, SystemTime};

#[derive(Debug)]
pub(super) struct Transient {
    pub status: reqwest::StatusCode,
    pub after: Option<Duration>,
}
impl std::fmt::Display for Transient {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "LLM returned {}. Try again later.", self.status)
    }
}
impl std::error::Error for Transient {}

pub(super) fn retry_after(value: &str) -> Option<Duration> {
    let value = value.trim();
    if let Ok(seconds) = value.parse::<u64>() {
        return Some(Duration::from_secs(seconds));
    }
    Some(httpdate::parse_http_date(value).ok()?.duration_since(SystemTime::now()).unwrap_or_default())
}

fn delay(error: &anyhow::Error, attempt: usize, active_goal: bool) -> Option<Duration> {
    // One shared budget across transport, HTTP and in-stream failures.
    let schedule: &[u64] = if active_goal { &[1, 2, 4] } else { &[1, 2] };
    let backoff = Duration::from_secs(*schedule.get(attempt)?);
    if let Some(e) = error.downcast_ref::<Transient>() {
        let wait = backoff.max(e.after.unwrap_or_default());
        // Don't violate long Retry-After directives or sleep indefinitely.
        return (wait <= Duration::from_secs(60)).then_some(wait);
    }
    let network = error.chain().any(|cause| {
        cause
            .downcast_ref::<reqwest::Error>()
            .is_some_and(|e| e.is_timeout() || e.is_connect() || e.is_body())
            || cause.downcast_ref::<std::io::Error>().is_some_and(|e| {
                matches!(
                    e.kind(),
                    std::io::ErrorKind::UnexpectedEof
                        | std::io::ErrorKind::ConnectionReset
                        | std::io::ErrorKind::ConnectionAborted
                        | std::io::ErrorKind::BrokenPipe
                        | std::io::ErrorKind::TimedOut
                )
            })
            || cause
                .downcast_ref::<vault::ApiError>()
                .is_some_and(|e| e.0 == reqwest::StatusCode::BAD_GATEWAY)
    });
    network.then_some(backoff)
}

impl LlmClient {
    pub async fn chat_stream(
        &self,
        messages: &[Message],
        tools: &[ToolSpec],
        max_tokens: Option<usize>,
        text: impl FnMut(&str),
        progress: impl FnMut(Option<&str>),
        summary: impl FnMut(&str),
    ) -> Result<(Message, Usage)> {
        self.chat_stream_with_goal(false, messages, tools, max_tokens, text, progress, summary).await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn chat_stream_with_goal(
        &self,
        active_goal: bool,
        messages: &[Message],
        tools: &[ToolSpec],
        max_tokens: Option<usize>,
        mut text: impl FnMut(&str),
        mut progress: impl FnMut(Option<&str>),
        mut summary: impl FnMut(&str),
    ) -> Result<(Message, Usage)> {
        let mut attempt = 0;
        let mut summarized = false;
        loop {
            let mut separate = summarized;
            // Never append a second generation to a visible answer. Reasoning alone
            // is not an answer: retry it and start a new paragraph.
            let mut emitted = false;
            let result = self
                .chat_once(
                    messages,
                    tools,
                    max_tokens,
                    |s| {
                        emitted |= !s.is_empty();
                        text(s);
                    },
                    &mut progress,
                    |s| {
                        if std::mem::take(&mut separate) {
                            summary("\n\n");
                        }
                        summarized |= !s.is_empty();
                        summary(s);
                    },
                )
                .await;
            let Err(error) = &result else { return result };
            if emitted && max_tokens.is_none() {
                return result;
            }
            let Some(wait) = delay(error, attempt, active_goal) else { return result };
            let turn = crate::turn_log::current();
            // Never format provider or transport errors: they may contain sensitive data.
            let reason = match error.downcast_ref::<Transient>().map(|e| e.status.as_u16()) {
                Some(429) => "rate_limit",
                Some(408 | 504) => "timeout",
                Some(500..=599) => "server_error",
                Some(_) => "transient",
                None => "network",
            };
            tracing::warn!(
                event = "llm.retry",
                conversation_id = turn.as_ref().map(|ctx| tracing::field::display(ctx.conversation_id)),
                turn_id = turn.as_ref().map(|ctx| tracing::field::display(ctx.turn_id)),
                step = turn.as_ref().map(|ctx| ctx.step),
                trigger = turn.as_ref().map(|ctx| ctx.trigger),
                reason,
                attempt = attempt + 1,
                ?wait,
                "Transient inference failure; retrying model request"
            );
            attempt += 1;
            tokio::time::sleep(wait).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn honors_retry_after_and_bounds_retries() {
        let error = |value| {
            anyhow::Error::new(Transient {
                status: reqwest::StatusCode::TOO_MANY_REQUESTS,
                after: retry_after(value),
            })
        };
        assert_eq!(delay(&error("0"), 2, true), Some(Duration::from_secs(4)));
        assert_eq!(delay(&error("0"), 3, true), None);
        assert_eq!(delay(&error("10"), 0, false), Some(Duration::from_secs(10)));
        assert_eq!(delay(&error("120"), 0, false), None);
        assert_eq!(delay(&error("0"), 2, false), None);
        assert_eq!(delay(&error("Sun, 06 Nov 1994 08:49:37 GMT"), 1, false), Some(Duration::from_secs(2)));
        assert_eq!(delay(&anyhow::anyhow!("invalid credential"), 0, false), None);
    }
}

#[cfg(test)]
mod integration {
    use super::*;
    use axum::{Json, Router, response::IntoResponse, routing::post};
    use serde_json::{Value, json};
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };

    #[tokio::test]
    async fn goal_shares_three_retries_across_http_and_stream_errors() -> Result<()> {
        let count = Arc::new(AtomicUsize::new(0));
        let seen = count.clone();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let client = LlmClient::new(format!("http://{}", listener.local_addr()?), None, "test".into());
        let router = Router::new().route(
            "/chat/completions",
            post(move |Json(body): Json<Value>| {
                assert_eq!(body["messages"][1]["tool_call_id"], "existing");
                assert_eq!(body["messages"][1]["content"], "saved");
                let n = seen.fetch_add(1, Ordering::SeqCst);
                async move {
                    if n == 0 {
                        return reqwest::StatusCode::SERVICE_UNAVAILABLE.into_response();
                    }
                    (
                        [("content-type", "text/event-stream")],
                        "data: {\"error\":{\"code\":\"server_error\"}}\n\n",
                    )
                        .into_response()
                }
            }),
        );
        let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        let err = client
            .chat_stream_with_goal(
                true,
                &[Message::user("test"), Message::tool("existing", "saved")],
                &[],
                None,
                |_| {},
                |_| {},
                |_| {},
            )
            .await
            .err()
            .unwrap();
        server.abort();
        assert!(err.is::<Transient>());
        assert_eq!(count.load(Ordering::SeqCst), 4);
        Ok(())
    }

    #[tokio::test]
    async fn retry_only_before_visible_output() -> Result<()> {
        let count = Arc::new(AtomicUsize::new(0));
        let seen = count.clone();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let client = LlmClient::new(format!("http://{}", listener.local_addr()?), None, "test".into());
        let router = Router::new().route(
            "/chat/completions",
            post(move |Json(body): Json<Value>| {
                let n = seen.fetch_add(1, Ordering::SeqCst);
                async move {
                    assert_eq!(body["messages"][0]["content"], "test");
                    match n {
                        0 => reqwest::StatusCode::SERVICE_UNAVAILABLE.into_response(),
                        1 => Json(json!({"choices":[{"message":{"role":"assistant","content":"ok"}}]}))
                            .into_response(),
                        2 => (
                            [("content-type", "text/event-stream")],
                            "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n",
                        )
                            .into_response(),
                        _ => reqwest::StatusCode::UNAUTHORIZED.into_response(),
                    }
                }
            }),
        );
        let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        let messages = [Message::user("test")];
        let mut text = String::new();
        for (n, expected) in [(2, true), (3, false), (4, false)] {
            let response =
                client.chat_stream(&messages, &[], None, |s| text.push_str(s), |_| {}, |_| {}).await;
            assert_eq!(response.is_ok(), expected);
            assert_eq!(count.load(Ordering::SeqCst), n);
        }
        assert_eq!(text, "okpartial");
        server.abort();
        Ok(())
    }

    #[tokio::test]
    async fn interrupted_reasoning_is_retried_in_a_new_paragraph() -> Result<()> {
        let count = Arc::new(AtomicUsize::new(0));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let client = LlmClient::new(format!("http://{}", listener.local_addr()?), None, "test".into());
        let router = Router::new().route(
            "/chat/completions",
            post(move || {
                let n = count.fetch_add(1, Ordering::SeqCst);
                async move {
                    let thought = "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"think\"}}]}\n\n";
                    let answer = "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\ndata: [DONE]\n\n";
                    let body = if n == 0 { thought.to_owned() } else { format!("{thought}{answer}") };
                    ([("content-type", "text/event-stream")], body)
                }
            }),
        );
        let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        let (mut text, mut shown) = (String::new(), String::new());
        client
            .chat_stream(
                &[Message::user("test")],
                &[],
                None,
                |s| text.push_str(s),
                |_| {},
                |s| shown.push_str(s),
            )
            .await?;
        assert_eq!((text.as_str(), shown.as_str()), ("ok", "think\n\nthink"));
        server.abort();
        Ok(())
    }
}
