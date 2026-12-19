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
use unum_proto::envd::{HubToEnvd, MCP_CAPABILITY, Op};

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
    // A pre-MCP hub rejects unknown Hello fields, even empty ones.
    let mut old = spawn()?;
    old.stdin.as_mut().unwrap().write_all(format!("{cfg}\n").as_bytes()).await?;
    let mut legacy = tokio_tungstenite::accept_async(listener.accept().await?.0).await?;
    let hello: Value = serde_json::from_str(legacy.next().await.unwrap()?.to_text()?)?;
    assert!(hello.get("mcp").is_none());
    drop(old.stdin.take());
    assert!(old.wait().await?.success());
    let mut child = spawn()?;
    let mut input = child.stdin.take().unwrap();
    input.write_all(format!("{cfg}\n").as_bytes()).await?;
    let mut ws = accept_hdr_async(listener.accept().await?.0, |_: &Request, mut r: Response| {
        r.headers_mut().insert(MCP_CAPABILITY, "1".parse().unwrap());
        Ok(r)
    })
    .await?;
    let hello: Value = serde_json::from_str(ws.next().await.unwrap()?.to_text()?)?;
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
