use super::{ApiError, AppState, authorize};
use agent_proto::runtime::{Execution, Output};
use anyhow::{Context, Result, ensure};
use axum::{Json, extract::State, http::HeaderMap};
#[cfg(not(windows))]
use std::process::Stdio;
use std::time::Duration;
use tokio::sync::Semaphore;
#[cfg(not(windows))]
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    process::Command,
};

use agent_proto::runtime::Frame;
use axum::{
    extract::ws::{Message, WebSocket, WebSocketUpgrade},
    response::Response,
};
use std::io::{BufRead, BufReader, Read, Write};
use tokio::sync::mpsc;

pub(super) async fn live(
    State(app): State<AppState>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    authorize(&app, &headers)?;
    Ok(ws.max_message_size(2 * 1024 * 1024).on_upgrade(|mut socket| async move {
        if let Err(e) = relay(&mut socket).await {
            let _ = socket
                .send(Message::Text(serde_json::to_string(&Frame::Failed(e.to_string())).unwrap().into()))
                .await;
        }
    }))
}
async fn receive(ws: &mut WebSocket, seconds: u64) -> Result<String> {
    let Some(Ok(Message::Text(s))) = tokio::time::timeout(Duration::from_secs(seconds), ws.recv()).await?
    else {
        anyhow::bail!("core disconnected")
    };
    Ok(s.to_string())
}
async fn relay(ws: &mut WebSocket) -> Result<()> {
    let mut req: Execution = serde_json::from_str(&receive(ws, 120).await?)?;
    req.live = true;
    let slot = SLOTS.try_acquire().context("runtime busy")?;
    let (input, rx) = mpsc::channel::<String>(1);
    let (tx, mut output) = mpsc::channel::<String>(1);
    let handle = tokio::task::spawn_blocking(move || {
        let _slot = slot;
        live_child(rx, tx)
    });
    input.send(serde_json::to_string(&req)?).await?;
    for _ in 0..65 {
        let Some(line) = tokio::time::timeout(Duration::from_secs(8), output.recv()).await? else {
            handle.await??;
            anyhow::bail!("child stopped")
        };
        let frame: Frame = serde_json::from_str(&line)?;
        let done = matches!(frame, Frame::Done(_) | Frame::Failed(_));
        if done {
            drop(input);
            handle.await??;
            ws.send(Message::Text(line.into())).await?;
            return Ok(());
        }
        ws.send(Message::Text(line.into())).await?;
        let seconds = if matches!(
            frame,
            Frame::Browser(
                agent_proto::runtime::BrowserStep::Help { .. } | agent_proto::runtime::BrowserStep::Login
            ) | Frame::Tab {
                step: agent_proto::runtime::BrowserStep::Help { .. }
                    | agent_proto::runtime::BrowserStep::Login,
                ..
            }
        ) {
            600
        } else {
            120
        };
        let reply: serde_json::Value = serde_json::from_str(&receive(ws, seconds).await?)?;
        input.send(reply.to_string()).await?;
    }
    anyhow::bail!("runtime operation limit")
}
fn live_child(mut rx: mpsc::Receiver<String>, tx: mpsc::Sender<String>) -> Result<()> {
    #[cfg(windows)]
    let scratch = tempfile::tempdir()?;
    #[cfg(windows)]
    let (mut child, _sandbox) = {
        use sandboxrs_windows::{BackendPreference, Sandbox, Stdio};
        let bin = scratch.path().join("agent-runtime.exe");
        std::fs::copy(std::env::current_exe()?.with_file_name("agent-runtime.exe"), &bin)?;
        let sandbox = Sandbox::builder(scratch.path())
            .preferred_backend(BackendPreference::AppContainer)
            .max_memory(256 * 1024 * 1024)
            .max_processes(1)
            .timeout(Duration::from_secs(750))
            .build()?;
        let child = sandbox
            .command(bin)
            .env_clear()
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()?;
        (child, sandbox)
    };
    #[cfg(not(windows))]
    let mut child = std::process::Command::new(std::env::current_exe()?.with_file_name("agent-runtime"))
        .env_clear()
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let mut stdin = child.stdin.take().context("stdin")?;
    let stdout = child.stdout.take().context("stdout")?;
    let writer = std::thread::spawn(move || {
        while let Some(line) = rx.blocking_recv() {
            if writeln!(stdin, "{line}").is_err() {
                break;
            }
        }
    });
    let reader = std::thread::spawn(move || -> Result<()> {
        let mut stdout = BufReader::new(stdout);
        loop {
            let mut line = String::new();
            if Read::by_ref(&mut stdout).take(2 * 1024 * 1024 + 1).read_line(&mut line)? == 0 {
                break;
            }
            ensure!(line.ends_with('\n'), "invalid frame");
            tx.blocking_send(line)?;
        }
        Ok(())
    });
    let status = child.wait()?;
    // Do not wait for the input channel here: it closes when the relay ends.
    drop(writer);
    reader.join().map_err(|_| anyhow::anyhow!("reader failed"))??;
    ensure!(status.success(), "runtime failed");
    Ok(())
}

static SLOTS: Semaphore = Semaphore::const_new(4);

pub(super) async fn execute(
    State(app): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<Execution>,
) -> Result<Json<Output>, ApiError> {
    authorize(&app, &headers)?;
    if req.live {
        return Err(ApiError::bad_request("live calls require websocket"));
    }
    let _slot = SLOTS.try_acquire().map_err(|_| ApiError::bad_request("runtime busy"))?;
    tokio::time::timeout(Duration::from_secs(5), run(req))
        .await
        .map_err(|_| ApiError::bad_request("runtime timeout"))?
        .map(Json)
        .map_err(ApiError::bad_request)
}
#[cfg(windows)]
async fn run(req: Execution) -> Result<Output> {
    use sandboxrs_windows::{BackendPreference, Sandbox, Stdio};
    use std::io::{Read, Write};
    tokio::task::spawn_blocking(move || -> Result<Output> {
        let scratch = tempfile::tempdir()?;
        let bin = scratch.path().join("agent-runtime.exe");
        std::fs::copy(std::env::current_exe()?.with_file_name("agent-runtime.exe"), &bin)?;
        let sandbox = Sandbox::builder(scratch.path())
            .preferred_backend(BackendPreference::AppContainer)
            .max_memory(256 * 1024 * 1024)
            .max_processes(1)
            .timeout(Duration::from_secs(4))
            .build()?;
        let mut child = sandbox
            .command(&bin)
            .env_clear()
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()?;
        let mut stdin = child.stdin.take().context("stdin")?;
        let stdout = child.stdout.take().context("stdout")?;
        let data = serde_json::to_vec(&req)?;
        let writer = std::thread::spawn(move || stdin.write_all(&data));
        let reader = std::thread::spawn(move || {
            let mut bytes = vec![];
            stdout.take(1024 * 1024 + 2).read_to_end(&mut bytes)?;
            Ok::<_, std::io::Error>(bytes)
        });
        ensure!(child.wait()?.success(), "sandbox failed");
        writer.join().map_err(|_| anyhow::anyhow!("stdin failed"))??;
        let out = reader.join().map_err(|_| anyhow::anyhow!("stdout failed"))??;
        ensure!(out.len() <= 1024 * 1024 + 1, "output too large");
        Ok(serde_json::from_slice(&out)?)
    })
    .await?
}

#[cfg(not(windows))]
async fn run(req: Execution) -> Result<Output> {
    let bin =
        std::env::current_exe()?.with_file_name(format!("agent-runtime{}", std::env::consts::EXE_SUFFIX));
    let mut child = Command::new(bin)
        .env_clear()
        .kill_on_drop(true)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .context("runtime unavailable")?;
    let mut stdin = child.stdin.take().unwrap();
    let mut stdout = child.stdout.take().unwrap().take(1024 * 1024 + 2);
    let mut stderr = child.stderr.take().unwrap().take(4096);
    let (mut out, mut err) = (vec![], vec![]);
    let data = serde_json::to_vec(&req)?;
    let send = async move {
        let result = stdin.write_all(&data).await;
        drop(stdin);
        result
    };
    let (sent, read, errors, status) =
        tokio::join!(send, stdout.read_to_end(&mut out), stderr.read_to_end(&mut err), child.wait());
    read?;
    errors?;
    ensure!(status?.success(), "runtime failed: {}", String::from_utf8_lossy(&err));
    sent?;
    ensure!(out.len() <= 1024 * 1024 + 1, "runtime output too large");
    Ok(serde_json::from_slice(&out)?)
}
