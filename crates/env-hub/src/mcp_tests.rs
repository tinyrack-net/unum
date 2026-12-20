use super::*;
use serde_json::json;
use unum_proto::envd::{Hello, HubToEnvd, OpValue};

#[tokio::test]
async fn only_the_advertising_connection_receives_calls() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let hub = Environments::open(tmp.path().into(), None, None).await?;
    let (changes, mut events) = mpsc::unbounded_channel();
    hub.on_change(move || changes.send(()).unwrap());
    hub.create(&CreateEnvRequest { name: "desktop".into(), provider: ProviderKind::Node, wsl: None }).await?;
    let hello: Hello = serde_json::from_value(
        json!({"env_name":"desktop","envd_version":"1","os":"linux","hostname":"host","mcp":[{"server":"demo","name":"echo","schema":{"type":"object"}}]}),
    )?;
    let (tx, mut rx) = mpsc::channel(1);
    let conn = hub.0.conns.register("desktop", hello.clone(), tx.clone());
    let (generation, tools) = hub.mcp_catalog("desktop").unwrap();
    assert_eq!(tools, hello.mcp);
    let call = || hub.mcp_call("desktop", generation, "demo", "echo", json!({"value":42}));
    let (result, ()) = tokio::join!(call(), async {
        let HubToEnvd::Request { id, op } = rx.recv().await.unwrap() else { panic!("expected request") };
        assert!(matches!(op,Op::McpCall{arguments,..} if arguments["value"]==42));
        conn.complete(id, OpResult::Ok { value: OpValue::McpResult { result: json!(42) } });
    });
    assert!(matches!(result?,OpResult::Ok{value:OpValue::McpResult{result}} if result==42));
    let mut waiting = Box::pin(call());
    let request =
        tokio::select! { _ = &mut waiting => panic!("no response yet"), frame = rx.recv() => frame.unwrap() };
    let HubToEnvd::Request { id, .. } = request else { panic!("expected request") };
    drop(waiting);
    assert!(matches!(rx.recv().await,Some(HubToEnvd::CancelMcp{id:cancelled}) if cancelled==id));
    for enabled in [false, true] {
        hub.set_enabled("desktop", &unum_proto::hub::EnvEnabled { enabled }).await?;
        assert!(call().await.is_err());
    }
    let refreshed = hub.mcp_catalog("desktop").unwrap().0;
    let newer = hub.0.conns.register("desktop", hello, tx);
    // Pair, connect, disable, enable, reconnect. Stale disconnects must be silent.
    for _ in 0..5 {
        events.try_recv()?;
    }
    hub.0.conns.unregister("desktop", conn.generation);
    hub.all().await?;
    assert!(events.is_empty());
    assert!(hub.mcp_call("desktop", refreshed, "demo", "echo", json!({})).await.is_err());
    assert!(call().await.is_err());
    assert!(rx.try_recv().is_err());
    hub.0.conns.unregister("desktop", newer.generation);
    events.try_recv()?;
    assert!(events.is_empty());
    Ok(())
}
