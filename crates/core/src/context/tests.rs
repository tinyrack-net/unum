use super::*;
use crate::{chat::Conversations, db::Db};
use axum::{Json, Router, routing::post};
use serde_json::{Value, json};
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};

#[test]
fn tool_boundaries_and_private_reasoning() {
    let mut m = Message::assistant("a");
    m.reasoning_content = Some("private".into());
    let h = [Message::user("u"), m.clone(), Message::tool("a", "one"), Message::tool("b", "two")];
    assert_eq!(cutoff(&h, &[1, 1, 1, 1], 2, false), 4);
    assert_eq!(cutoff(&h, &[1, 1, 1, 1], 3, false), 1);
    assert!(!render(m).contains("private"));
}

#[tokio::test]
async fn shrink_recursive_current_model_and_reload() -> Result<()> {
    exercise(4096, " a 한글".repeat(5000)).await
}

#[tokio::test]
#[ignore = "large model switch regression; run explicitly"]
async fn million_to_256k() -> Result<()> {
    exercise(256000, " foo".repeat(950000)).await
}

async fn exercise(window: usize, input: String) -> Result<()> {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let url = format!("http://{}", listener.local_addr()?);
    let calls = Arc::new(AtomicUsize::new(0));
    let seen = calls.clone();
    let router = Router::new().route(
        "/chat/completions",
        post(move |Json(j): Json<Value>| {
            seen.fetch_add(1, Ordering::Relaxed);
            async move {
                assert_eq!(j["model"], "small");
                assert_eq!(j["tools"], json!([]));
                assert!(
                    count(tiktoken_rs::o200k_base_singleton(), &j.to_string())
                        + (j["max_tokens"].as_u64().unwrap() as usize)
                        < window
                );
                Json(json!({"choices":[{"message":{"role":"assistant","content":"Keep the changes"}}]}))
            }
        }),
    );
    let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    let db = Db::connect("sqlite::memory:").await?;
    let conversations = Conversations::load(db.clone()).await?;
    let conv = conversations.create("test", None).await?;
    conv.commit_reply(&Message::assistant(input)).await?;
    conv.commit_reply(&Message::assistant("last reply")).await?;
    let llm = LlmClient::new(url, None, "small".into()).with_window(Some(window));
    let manager = Manager::new(&llm, "system", &[])?;
    let (messages, usage, cp) = manager.prepare(&conv, None, false).await?;
    assert!(calls.load(Ordering::Relaxed) > 2);
    assert_eq!(messages.last().unwrap().content.as_deref(), Some("last reply"));
    assert!(usage.history < usage.budget * 4 / 10);
    assert_eq!(conv.active_history().0, 0);
    conv.checkpoint(cp.unwrap()).await?;
    let restored = Conversations::load(db).await?.get(conv.id).await?.unwrap();
    assert_eq!(restored.active_history().0, 1);
    assert_eq!(restored.open().items.len(), 3);
    assert!(manager.prepare(&restored, None, false).await?.2.is_none());
    server.abort();
    Ok(())
}

// Ignore the requested cap to simulate a provider returning an inflated handoff.
async fn verbose_model(
    failures: usize,
) -> Result<(LlmClient, Arc<AtomicUsize>, tokio::task::JoinHandle<()>)> {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let url = format!("http://{}", listener.local_addr()?);
    let calls = Arc::new(AtomicUsize::new(0));
    let seen = calls.clone();
    let router = Router::new().route(
        "/chat/completions",
        post(move |Json(_): Json<Value>| {
            let large = seen.fetch_add(1, Ordering::Relaxed) < failures;
            async move {
                let content = if large { " verbose".repeat(4000) } else { "handoff".to_owned() };
                Json(json!({"choices":[{"message":{"role":"assistant","content":content}}]}))
            }
        }),
    );
    let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    Ok((LlmClient::new(url, None, "small".into()).with_window(Some(4096)), calls, server))
}

#[tokio::test]
async fn proactive_failure_keeps_full_request_but_manual_and_required_fail() -> Result<()> {
    let (llm, _, server) = verbose_model(usize::MAX).await?;
    let manager = Manager::new(&llm, "mandatory", &[])?;
    let conversations = Conversations::load(Db::connect("sqlite::memory:").await?).await?;
    let conv = conversations.create("test", None).await?;
    let mut call = Message::assistant("calling");
    call.tool_calls
        .push(serde_json::from_value(json!({"id":"a","function":{"name":"test","arguments":"{}"}}))?);
    conv.commit_reply(&call).await?;
    conv.commit_reply(&Message::tool("a", " data".repeat(manager.budget * 83 / 100))).await?;
    conv.commit_reply(&Message::user("latest instruction")).await?;
    let before = manager.estimate(&conv).await?;
    assert!(before.history >= before.compact_at && before.history < before.budget);
    let (messages, usage, checkpoint) = manager.prepare(&conv, None, false).await?;
    assert!(checkpoint.is_none());
    assert_eq!(usage.history, before.history);
    assert_eq!(messages[0].content.as_deref(), Some("mandatory"));
    assert_eq!(json!(&messages[1..]), json!(conv.active_history().2));
    let command = ChatCommand::Compact { instructions: String::new() };
    assert!(manager.prepare(&conv, Some(&command), false).await.is_err());
    assert!(manager.prepare(&conv, None, true).await.is_err());
    conv.commit_reply(&Message::assistant(" more".repeat(1000))).await?;
    assert!(manager.estimate(&conv).await?.history >= manager.budget);
    assert!(manager.prepare(&conv, None, false).await.is_err());
    assert_eq!(conv.active_history().0, 0);
    server.abort();
    Ok(())
}

#[tokio::test]
async fn overflow_repartitions_nonshrinking_input() -> Result<()> {
    let (llm, calls, server) = verbose_model(1).await?;
    let manager = Manager::new(&llm, "mandatory", &[])?;
    let conversations = Conversations::load(Db::connect("sqlite::memory:").await?).await?;
    let conv = conversations.create("test", None).await?;
    conv.commit_reply(&Message::assistant(" data".repeat(1500))).await?;
    conv.commit_reply(&Message::user("latest instruction")).await?;
    let (messages, usage, checkpoint) = manager.prepare(&conv, None, true).await?;
    let cp = checkpoint.unwrap();
    assert_eq!(cp.covered_until, 1);
    assert_eq!(cp.trigger, "overflow");
    assert!(usage.history < cp.before * 2 / 3);
    assert_eq!(messages.last().unwrap().content.as_deref(), Some("latest instruction"));
    assert!(calls.load(Ordering::Relaxed) >= 4); // original, at least two parts, merge
    server.abort();
    Ok(())
}
