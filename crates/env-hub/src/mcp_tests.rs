use super::*;
use serde_json::json;
use unum_proto::envd::{Hello, HubToEnvd, OpValue};

#[tokio::test]
async fn only_the_advertising_connection_receives_calls() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let hub = Environments::open(tmp.path().into(), None).await?;
    let (changes, mut events) = mpsc::unbounded_channel();
    hub.on_owner_change(move |_| changes.send(()).unwrap());
    hub.create(&CreateEnvRequest { name: "desktop".into(), wsl: None }).await?;
    let hello: Hello = serde_json::from_value(
        json!({"protocol_version":ENVD_PROTOCOL_VERSION,"env_name":"desktop","envd_version":"1","os":"linux","hostname":"host","mcp":[{"server":"demo","name":"echo","schema":{"type":"object"}}]}),
    )?;
    let (tx, mut rx) = mpsc::channel(1);
    let conn = hub.0.conns.register("desktop", hello.clone(), tx.clone(), &hub.0.conns.subscribe())?;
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
    let newer = hub.0.conns.register("desktop", hello, tx, &hub.0.conns.subscribe())?;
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
    let hub = Environments::open(tmp.path().into(), None).await?;
    let created = hub.create(&CreateEnvRequest { name: "desktop".into(), wsl: None }).await?;
    let token = created.pairing_token;
    let server = |state| LocalServer {
        name: "demo".into(),
        transport: "stdio".into(),
        state,
        tools: 1,
        error: None,
        tool_names: None,
    };
    let hello: Hello = serde_json::from_value(json!({
        "protocol_version":ENVD_PROTOCOL_VERSION,"env_name":"desktop","envd_version":"1","os":"linux","hostname":"host","mcp_config":true,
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
    let legacy = hub.0.conns.register(
        "desktop",
        Hello { mcp_config: false, ..hello.clone() },
        tx.clone(),
        &hub.0.conns.subscribe(),
    )?;
    assert_eq!(hub.mcp_settings("desktop").await.err().and_then(status), Some(StatusCode::CONFLICT));
    assert!(hub.all().await?[0].mcp_servers.is_empty());
    hub.0.conns.unregister("desktop", legacy.generation);

    let conn = hub.0.conns.register("desktop", hello.clone(), tx, &hub.0.conns.subscribe())?;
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
        let config = LocalMcpConfig {
            servers: Default::default(),
            status: vec![],
            writable: true,
            supports_disabled_save: false,
            path: None,
        };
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

#[tokio::test]
async fn owner_scoped_pairings_connections_and_suspension() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let root = Environments::open(tmp.path().into(), None).await?;
    let id = uuid::Uuid::new_v4();
    let other = root.scoped(id);
    let (tx, mut changes) = mpsc::unbounded_channel();
    root.on_owner_change(move |owner| tx.send(owner).unwrap());
    let parent = CreateEnvRequest { name: "pc".into(), wsl: None };
    let child = CreateEnvRequest {
        name: "linux".into(),
        wsl: Some(unum_proto::hub::WslOrigin {
            parent_env: "pc".into(),
            distribution: "Ubuntu".into(),
            version: 2,
        }),
    };
    root.create(&parent).await?;
    assert_eq!(changes.try_recv()?, registry::PRIMARY);
    assert!(other.create(&child).await.is_err());
    let token = other.create(&parent).await?.pairing_token;
    assert_eq!(changes.try_recv()?, id);
    assert_eq!(root.0.registry.authenticate("pc", &token).await?.unwrap().0, id);
    assert!(other.create(&parent).await.is_err());
    for (hub, label) in [(&root, "first"), (&other, "second")] {
        hub.set_details(
            "pc",
            unum_proto::hub::EnvDetails { display_name: label.into(), description: String::new() },
        )
        .await?;
        hub.create(&child).await?;
        assert!(hub.get("linux").await?.display_name.starts_with(label));
    }
    let hello = |host: &str| {
        serde_json::from_value::<Hello>(
            json!({"protocol_version":ENVD_PROTOCOL_VERSION,"env_name":"pc", "envd_version":"1", "os":"test", "hostname":host}),
        )
    };
    let (tx, mut rx) = mpsc::channel(1);
    let first = &root.0.conns;
    let second = &other.0.conns;
    first.register("pc", hello("first")?, tx.clone(), &first.subscribe())?;
    let stale = second.subscribe();
    let conn = second.register("pc", hello("second")?, tx.clone(), &stale)?;
    assert_eq!(other.get("pc").await?.hostname.as_deref(), Some("second"));
    let mut pending = Box::pin(conn.call(Op::McpGet, Duration::from_secs(30)));
    tokio::select! { _ = &mut pending => panic!("not yet answered"), msg = rx.recv() => assert!(msg.is_some()) }
    root.scoped(id).set_account_active(false);
    assert!(tokio::time::timeout(Duration::from_secs(1), pending).await?.is_err());
    assert!(other.mcp_catalog("pc").is_none());
    assert!(other.get("pc").await.is_err());
    assert!(second.register("pc", hello("inactive")?, tx.clone(), &second.subscribe()).is_err());
    other.set_account_active(true);
    assert!(second.register("pc", hello("stale")?, tx.clone(), &stale).is_err());
    second.register("pc", hello("new")?, tx, &second.subscribe())?;
    second.unregister("pc", conn.generation);
    assert_eq!(other.get("pc").await?.hostname.as_deref(), Some("new"));
    other.delete("pc").await?;
    assert!(root.0.registry.authenticate("pc", &token).await?.is_none());
    assert_eq!(root.get("pc").await?.hostname.as_deref(), Some("first"));
    Ok(())
}
