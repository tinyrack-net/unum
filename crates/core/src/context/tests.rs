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
    conv.commit_reply(&Message::assistant(input)).await;
    conv.commit_reply(&Message::assistant("last reply")).await;
    let llm = LlmClient::new(url, None, "small".into()).with_window(Some(window));
    let manager = Manager::new(&llm, "system", &[])?;
    let (messages, usage, cp) = manager.prepare(&conv, None, false).await?;
    assert!(calls.load(Ordering::Relaxed) > 2);
    assert_eq!(messages.last().unwrap().content.as_deref(), Some("last reply"));
    assert!(usage.history < usage.budget * 4 / 10);
    assert_eq!(conv.active_history().0, 0);
    conv.checkpoint(cp.unwrap()).await?;
    let restored = Conversations::load(db).await?.get(conv.id).await.unwrap();
    assert_eq!(restored.active_history().0, 1);
    assert_eq!(restored.open().items.len(), 3);
    assert!(manager.prepare(&restored, None, false).await?.2.is_none());
    server.abort();
    Ok(())
}
