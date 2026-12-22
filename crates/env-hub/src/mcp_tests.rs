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

#[tokio::test]
async fn catalog_updates_replace_routes_and_survive_disconnects() -> Result<()> {
    use unum_proto::envd::{LocalMcpConfig, LocalServer, LocalServerState, LocalTool};
    let tmp = tempfile::tempdir()?;
    let hub = Environments::open(tmp.path().into(), None, None).await?;
    let created = hub
        .create(&CreateEnvRequest { name: "desktop".into(), provider: ProviderKind::Node, wsl: None })
        .await?;
    let token = created.pairing_token.unwrap();
    let server =
        |state| LocalServer { name: "demo".into(), transport: "stdio".into(), state, tools: 1, error: None };
    let hello: Hello = serde_json::from_value(json!({
        "env_name":"desktop","envd_version":"1","os":"linux","hostname":"host","mcp_config":true,
        "mcp":[{"server":"demo","name":"echo","schema":{"type":"object"}}],
        "mcp_servers":[server(LocalServerState::Ready)],
    }))?;
    // Older envd: no settings access.
    let (tx, mut rx) = mpsc::channel(4);
    let status = |e: anyhow::Error| error_status(&e);
    assert_eq!(
        hub.mcp_settings("desktop").await.err().and_then(status),
        Some(StatusCode::SERVICE_UNAVAILABLE)
    );
    let legacy = hub.0.conns.register("desktop", Hello { mcp_config: false, ..hello.clone() }, tx.clone());
    assert_eq!(hub.mcp_settings("desktop").await.err().and_then(status), Some(StatusCode::CONFLICT));
    assert!(hub.all().await?[0].mcp_servers.is_empty());
    hub.0.conns.unregister("desktop", legacy.generation);

    let conn = hub.0.conns.register("desktop", hello.clone(), tx);
    hub.0.remember_servers("desktop", &token, hello.mcp_servers.clone()).await;
    let info = &hub.all().await?[0];
    assert!(info.mcp_config);
    assert_eq!(info.mcp_servers[0].state, LocalServerState::Ready);
    // Generic operations cannot reach the settings.
    assert!(hub.op("desktop", &Op::McpGet).await.is_err());

    let (session, tools) = hub.mcp_catalog("desktop").unwrap();
    assert_eq!(tools.len(), 1);
    let (result, ()) = tokio::join!(hub.mcp_settings("desktop"), async {
        let HubToEnvd::Request { id, op } = rx.recv().await.unwrap() else { panic!() };
        assert!(matches!(op, Op::McpGet));
        let config =
            LocalMcpConfig { servers: Default::default(), status: vec![], writable: true, path: None };
        conn.complete(id, OpResult::Ok { value: OpValue::McpConfig(config) });
    });
    assert!(result?.writable);
    // envd's refusal is the caller's mistake, not a gateway failure.
    let (result, ()) = tokio::join!(hub.update_mcp("desktop", Default::default()), async {
        let HubToEnvd::Request { id, .. } = rx.recv().await.unwrap() else { panic!() };
        conn.complete(id, OpResult::Err { message: "Invalid settings".into() });
    });
    assert_eq!(result.err().and_then(status), Some(StatusCode::BAD_REQUEST));

    // A new catalog invalidates calls planned against the previous one.
    let tool = LocalTool {
        server: "demo".into(),
        name: "other".into(),
        description: String::new(),
        schema: json!({}),
    };
    conn.replace_catalog(conn::Catalog { tools: vec![tool], servers: vec![server(LocalServerState::Error)] });
    hub.0.remember_servers("desktop", &token, vec![server(LocalServerState::Error)]).await;
    assert!(hub.mcp_call("desktop", session, "demo", "echo", json!({})).await.is_err());
    let (fresh, tools) = hub.mcp_catalog("desktop").unwrap();
    assert_ne!(fresh, session);
    assert_eq!(tools[0].name, "other");

    // Offline: the last reported states remain visible, tools do not.
    hub.0.conns.unregister("desktop", conn.generation);
    let info = &hub.all().await?[0];
    assert!(info.mcp_tools.is_empty() && !info.mcp_config);
    assert_eq!(info.mcp_servers[0].state, LocalServerState::Error);
    // A stale token cannot overwrite the record.
    hub.0.remember_servers("desktop", "old-token", vec![]).await;
    assert_eq!(hub.all().await?[0].mcp_servers.len(), 1);
    Ok(())
}
