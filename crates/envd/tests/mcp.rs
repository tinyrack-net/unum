//! Exercise the desktop stdin contract and paired WebSocket with a real child.
#![cfg(unix)]
use futures::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::{process::Stdio, time::Duration};
use tokio::{io::AsyncWriteExt, net::TcpListener, process::Command, time::timeout};
use tokio_tungstenite::{
    accept_hdr_async,
    tungstenite::{
        Message,
        handshake::server::{Request, Response},
    },
};
use unum_proto::envd::{ENVD_PROTOCOL_HEADER, ENVD_PROTOCOL_VERSION, HubToEnvd, MCP_CAPABILITY, Op};

#[tokio::test]
async fn desktop_probe_and_call() -> anyhow::Result<()> {
    timeout(Duration::from_secs(6), round_trip()).await?
}

async fn round_trip() -> anyhow::Result<()> {
    let script = r#"import json,os,sys
assert 'ENVD_TOKEN' not in os.environ
for line in sys.stdin:
    msg=json.loads(line)
    if 'id' not in msg: continue
    if msg['method']=='initialize': result=dict(protocolVersion='2025-11-25',capabilities={'tools':{}},serverInfo=dict(name='fixture',version='1'))
    elif msg['method']=='tools/list': result=dict(tools=[dict(name='echo',inputSchema=dict(type='object'))])
    else: result=dict(content=[dict(type='text',text=msg['params']['arguments']['text'])])
    print(json.dumps(dict(jsonrpc='2.0',id=msg['id'],result=result)),flush=True)
"#;
    let mut cfg = json!({"mcpServers":{"fixture":{"command":"python3","args":["-c",script]}}});
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_envd"));
    cmd.args(["--mcp-config", "-"]).stdin(Stdio::piped()).stdout(Stdio::piped()).kill_on_drop(true);
    let mut probe = cmd.arg("--mcp-probe").spawn()?;
    probe.stdin.take().unwrap().write_all(format!("{cfg}\n").as_bytes()).await?;
    let output = probe.wait_with_output().await?;
    assert!(output.status.success());
    cfg["cachedTools"] = serde_json::from_slice(&output.stdout)?;
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let spawn = || -> anyhow::Result<_> {
        Ok(Command::new(env!("CARGO_BIN_EXE_envd"))
            .args([
                "--hub-url",
                &format!("ws://{}", listener.local_addr()?),
                "--name",
                "desktop",
                "--exit-with-stdin",
                "--mcp-config",
                "-",
            ])
            .env("ENVD_TOKEN", "test-only")
            .stdin(Stdio::piped())
            .kill_on_drop(true)
            .spawn()?)
    };
    // A hub without a protocol version must not receive a hello or catalog.
    let mut old = spawn()?;
    old.stdin.as_mut().unwrap().write_all(format!("{cfg}\n").as_bytes()).await?;
    let mut legacy = tokio_tungstenite::accept_async(listener.accept().await?.0).await?;
    assert!(matches!(legacy.next().await, None | Some(Err(_)) | Some(Ok(Message::Close(_)))));
    drop(old.stdin.take());
    assert!(old.wait().await?.success());
    let mut child = spawn()?;
    let mut input = child.stdin.take().unwrap();
    input.write_all(format!("{cfg}\n").as_bytes()).await?;
    let mut ws = accept_hdr_async(listener.accept().await?.0, |_: &Request, mut r: Response| {
        r.headers_mut().insert(ENVD_PROTOCOL_HEADER, ENVD_PROTOCOL_VERSION.into());
        r.headers_mut().insert(MCP_CAPABILITY, "1".parse().unwrap());
        Ok(r)
    })
    .await?;
    let hello: Value = serde_json::from_str(ws.next().await.unwrap()?.to_text()?)?;
    assert_eq!(hello["protocol_version"], ENVD_PROTOCOL_VERSION);
    assert_eq!(hello["mcp"], cfg["cachedTools"]);
    assert!(!hello.to_string().contains("python3"));
    let op =
        Op::McpCall { server: "fixture".into(), tool: "echo".into(), arguments: json!({"text":"roundtrip"}) };
    let id = uuid::Uuid::new_v4();
    ws.send(Message::text(serde_json::to_string(&HubToEnvd::Request { id, op })?)).await?;
    let reply: Value = serde_json::from_str(ws.next().await.unwrap()?.to_text()?)?;
    assert_eq!(reply["id"], id.to_string());
    assert_eq!(reply["result"]["value"]["result"]["content"][0]["text"], "roundtrip");
    drop(input);
    assert!(child.wait().await?.success());
    Ok(())
}

/// A hub that negotiates settings access reads and edits them, and envd keeps
/// them in its own file. A hub without it sees no settings fields at all.
#[tokio::test]
async fn hub_edits_saved_settings() -> anyhow::Result<()> {
    timeout(Duration::from_secs(20), edit_round_trip()).await?
}

async fn edit_round_trip() -> anyhow::Result<()> {
    use unum_proto::envd::{
        EnvdToHub, LocalMcpUpdate, LocalServerState, MCP_CONFIG_CAPABILITY, OpResult, OpValue,
    };
    let script = "import json,sys\nfor line in sys.stdin:\n    m=json.loads(line)\n    if 'id' not in m: continue\n    r=dict(protocolVersion='2025-11-25',capabilities={'tools':{}},serverInfo=dict(name='f',version='1')) if m['method']=='initialize' else dict(tools=[dict(name='echo',inputSchema=dict(type='object'))])\n    print(json.dumps(dict(jsonrpc='2.0',id=m['id'],result=r)),flush=True)\n";
    let dir = tempfile::tempdir()?;
    let path = dir.path().join("nested/mcp.json");
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let spawn = || -> anyhow::Result<_> {
        Ok(Command::new(env!("CARGO_BIN_EXE_envd"))
            .args([
                "--hub-url",
                &format!("ws://{}", listener.local_addr()?),
                "--name",
                "desktop",
                "--exit-with-stdin",
            ])
            .arg("--mcp-config")
            .arg(&path)
            .env("ENVD_TOKEN", "test-only")
            .stdin(Stdio::piped())
            .kill_on_drop(true)
            .spawn()?)
    };

    // MCP-only hub: tools may be offered, settings fields must not be sent.
    let mut old = spawn()?;
    let mut ws = accept_hdr_async(listener.accept().await?.0, |_: &Request, mut r: Response| {
        r.headers_mut().insert(ENVD_PROTOCOL_HEADER, ENVD_PROTOCOL_VERSION.into());
        r.headers_mut().insert(MCP_CAPABILITY, "1".parse().unwrap());
        Ok(r)
    })
    .await?;
    let first: Value = serde_json::from_str(ws.next().await.unwrap()?.to_text()?)?;
    assert!(first.get("mcp_config").is_none() && first.get("mcp_servers").is_none(), "{first}");
    drop(old.stdin.take());
    assert!(old.wait().await?.success());

    let mut child = spawn()?;
    let input = child.stdin.take().unwrap();
    let mut ws = accept_hdr_async(listener.accept().await?.0, |_: &Request, mut r: Response| {
        r.headers_mut().insert(ENVD_PROTOCOL_HEADER, ENVD_PROTOCOL_VERSION.into());
        r.headers_mut().insert(MCP_CAPABILITY, "1".parse().unwrap());
        r.headers_mut().insert(MCP_CONFIG_CAPABILITY, "1".parse().unwrap());
        Ok(r)
    })
    .await?;
    let first: Value = serde_json::from_str(ws.next().await.unwrap()?.to_text()?)?;
    assert_eq!(first["mcp_config"], true, "{first}");
    let mut send = async |op: Op| -> anyhow::Result<Vec<EnvdToHub>> {
        let id = uuid::Uuid::new_v4();
        ws.send(Message::text(serde_json::to_string(&HubToEnvd::Request { id, op })?)).await?;
        let mut frames = vec![];
        loop {
            let frame: EnvdToHub = serde_json::from_str(ws.next().await.unwrap()?.to_text()?)?;
            let done = matches!(&frame, EnvdToHub::Response { id: got, .. } if *got == id);
            frames.push(frame);
            if done {
                return Ok(frames);
            }
        }
    };
    let config = |frame: &EnvdToHub| match frame {
        EnvdToHub::Response { result: OpResult::Ok { value: OpValue::McpConfig(c) }, .. } => c.clone(),
        other => panic!("unexpected {other:?}"),
    };
    let got = send(Op::McpGet).await?;
    let empty = config(&got[0]);
    assert!(empty.writable && empty.servers.is_empty());

    let mut set = serde_json::Map::new();
    set.insert("fixture".into(), json!({"command":"python3","args":["-c",script]}));
    let got = send(Op::McpUpdate(LocalMcpUpdate { set, ..Default::default() })).await?;
    // The catalog arrives before the reply so the hub routes new calls at once.
    let [EnvdToHub::Catalog { mcp, mcp_servers }, reply] = &got[..] else { panic!("{got:?}") };
    assert_eq!(mcp[0].name, "echo");
    assert_eq!(mcp_servers[0].state, LocalServerState::Ready);
    assert_eq!(config(reply).status[0].tools, 1);
    let saved: Value = serde_json::from_slice(&std::fs::read(&path)?)?;
    assert_eq!(saved["mcpServers"]["fixture"]["command"], "python3");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&path)?.permissions().mode() & 0o777, 0o600);
        assert_eq!(std::fs::metadata(path.parent().unwrap())?.permissions().mode() & 0o777, 0o700);
    }

    // A failing change is rejected and the saved file stays as it was.
    let mut set = serde_json::Map::new();
    set.insert("broken".into(), json!({"command":"/nonexistent/unum-mcp"}));
    let got = send(Op::McpUpdate(LocalMcpUpdate { set, ..Default::default() })).await?;
    assert!(
        matches!(got.last(), Some(EnvdToHub::Response { result: OpResult::Err { message }, .. }) if message.contains("not found")),
        "{got:?}"
    );
    assert_eq!(serde_json::from_slice::<Value>(&std::fs::read(&path)?)?, saved);

    let got =
        send(Op::McpUpdate(LocalMcpUpdate { remove: vec!["fixture".into()], ..Default::default() })).await?;
    assert!(matches!(&got[0], EnvdToHub::Catalog { mcp, .. } if mcp.is_empty()));
    drop(input);
    assert!(child.wait().await?.success());
    Ok(())
}
