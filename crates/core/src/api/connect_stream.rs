use super::{AppStream, UserScope, activity_session, chat_session, guarded};
use anyhow::{Result, bail, ensure};
use axum::{extract::Query, http::Uri};
use std::sync::Arc;
use tokio::sync::mpsc;
use unum_proto::client::{ActivityOptions, ChatOptions};
use uuid::Uuid;

enum Target {
    Chat(ChatOptions),
    Activity(ActivityOptions),
}

// Check literal names and values before Query can decode escapes or ignore fields.
// Use the direct handlers' deserializers for defaults and duplicate rejection.
fn target(path: &str) -> Result<Target> {
    let (route, query) = path.split_once('?').map_or((path, None), |(route, q)| (route, Some(q)));
    let allowed: &[&str] = match route {
        "/ws" => &["compact_runs", "paged_items", "bounded_items", "lazy_tools"],
        "/api/events" => &["sparse"],
        _ => bail!("invalid Connect stream path"),
    };
    if let Some(query) = query {
        for pair in query.split('&') {
            ensure!(
                matches!(pair.split_once('='), Some((name, "true" | "false")) if allowed.contains(&name)),
                "invalid Connect stream option"
            );
        }
    }
    let uri: Uri = path.parse()?;
    if route == "/ws" {
        Ok(Target::Chat(Query::try_from_uri(&uri)?.0))
    } else {
        Ok(Target::Activity(Query::try_from_uri(&uri)?.0))
    }
}

/// One activated mTLS stream. The caller supplies the authenticated scope and
/// session, retains device/transport revocation checks and owns frame boundaries.
/// Each channel item is one complete WebSocket-equivalent text message.
pub(crate) async fn serve_connect_stream(
    scope: Arc<UserScope>,
    session: Uuid,
    path: &str,
    incoming: mpsc::Receiver<String>,
    outgoing: mpsc::Sender<String>,
) -> Result<()> {
    let target = target(path)?;
    let guard = scope.clone();
    let closed = outgoing.clone();
    let stream = AppStream::Connect(incoming, outgoing);
    let work = async move {
        match target {
            Target::Chat(options) => {
                let archives = scope.archives().subscribe();
                let updates = scope.context_updates().subscribe();
                chat_session(scope, session, stream, archives, updates, options).await;
            }
            Target::Activity(options) => activity_session(scope, stream, options).await,
        }
    };
    tokio::select! {
        _ = closed.closed() => {},
        _ = guarded(guard, session, work) => {},
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_app::TestApp;
    use std::time::Duration;
    use tokio::time::timeout;

    #[test]
    fn only_explicit_stream_options() -> Result<()> {
        let Target::Chat(defaults) = target("/ws")? else { panic!() };
        assert!(
            !defaults.compact_runs
                && !defaults.paged_items
                && !defaults.bounded_items
                && !defaults.lazy_tools
        );
        let Target::Chat(chat) =
            target("/ws?lazy_tools=true&paged_items=false&compact_runs=true&bounded_items=true")?
        else {
            panic!()
        };
        assert!(chat.compact_runs && !chat.paged_items && chat.bounded_items && chat.lazy_tools);
        assert!(matches!(target("/api/events?sparse=true")?, Target::Activity(o) if o.sparse));
        assert!(matches!(target("/api/events")?, Target::Activity(o) if !o.sparse));
        for path in [
            "wss://example.invalid/ws",
            "//example.invalid/ws",
            "/ws/",
            "/devices/ws",
            "/api/me",
            "/ws?token=x",
            "/api/events?sparse=true&token=x",
            "/ws?%74oken=x",
            "/ws?compact_runs=1",
            "/ws?sparse=true",
            "/api/events?lazy_tools=true",
            "/api/events?sparse=true&sparse=false",
            "/ws?paged_items=true#x",
            "/ws?",
            "/ws?bounded_items=false&",
            "/api/events?sparse=true\r\n",
        ] {
            assert!(target(path).is_err(), "{path:?}");
        }
        Ok(())
    }

    #[tokio::test]
    async fn mock_chat_and_activity_stop_on_revocation() -> Result<()> {
        let test = TestApp::new().await?;
        let scope = &test.app;
        for (path, expected) in [("/ws", "pong"), ("/api/events?sparse=true", "snapshot")] {
            let (session, _) = scope.store.create_session("mock", None).await?;
            let (tx, incoming) = mpsc::channel(1);
            let (outgoing, mut rx) = mpsc::channel(1);
            tx.send(r#"{"type":"ping"}"#.to_owned()).await?;
            let task =
                tokio::spawn(serve_connect_stream(scope.clone(), session.id, path, incoming, outgoing));
            let first = timeout(Duration::from_secs(5), rx.recv()).await?.unwrap();
            assert_eq!(serde_json::from_str::<serde_json::Value>(&first)?["type"], expected);
            assert!(scope.store.delete_session(session.id).await?);
            timeout(Duration::from_secs(5), task).await???;
            assert!(tx.is_closed());
        }
        Ok(())
    }

    #[tokio::test]
    async fn mock_unknown_session_never_receives_snapshot() -> Result<()> {
        let test = TestApp::new().await?;
        let (_tx, incoming) = mpsc::channel(1);
        let (outgoing, mut rx) = mpsc::channel(1);
        timeout(
            Duration::from_secs(5),
            serve_connect_stream(test.app.clone(), Uuid::new_v4(), "/api/events", incoming, outgoing),
        )
        .await??;
        assert_eq!(rx.recv().await, None);
        Ok(())
    }
}
