//! One subprocess per invocation. Dropping a turn kills its worker, including
//! while a host call is blocked on an approval or an upstream response.
use anyhow::{Context, Result};
use axum::body::Bytes;
use std::{process::Stdio, time::Instant};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    process::{Child, ChildStdin, ChildStdout, Command},
    time::timeout,
};
use unum_proto::runtime::{Execution, Frame, WorkerMessage, pipe};

use super::{Control, control::Permit};
use std::{sync::Arc, time::Duration};
use unum_proto::runtime::{ResourcePolicy, RuntimeFault};
use unum_runtime::limits::{IPC as LIMIT, IPC_TIMEOUT};

pub(super) struct Worker {
    child: Child,
    input: ChildStdin,
    output: BufReader<ChildStdout>,
    _permit: Permit,
    control: Arc<Control>,
    read_timeout: Duration,
    request: u64,
    push: Option<Bytes>,
}
impl Worker {
    pub async fn start(req: Execution, control: &Arc<Control>) -> Result<Self> {
        Self::with_policy(req, control, control.policy()).await
    }
    pub async fn with_policy(
        mut req: Execution,
        control: &Arc<Control>,
        policy: ResourcePolicy,
    ) -> Result<Self> {
        // Never take execution budgets from user-provided dry-run JSON.
        req.policy = policy;
        let permit = control.acquire().inspect_err(|f| control.report(f))?;
        let mut command = Command::new(std::env::current_exe()?);
        #[cfg(windows)]
        command.creation_flags(0x08000000); // CREATE_NO_WINDOW
        #[cfg(not(test))]
        command.arg("runtime");
        // The unit-test executable is not unum-server; it hosts the same worker as a test.
        #[cfg(test)]
        command.args(["runtime::worker::child", "--exact", "--ignored", "--nocapture"]);
        let mut child = command
            .env_clear()
            .kill_on_drop(true)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()?;
        let mut worker = Self {
            input: child.stdin.take().context("worker stdin")?,
            output: BufReader::new(child.stdout.take().context("worker stdout")?),
            child,
            _permit: permit,
            control: control.clone(),
            request: 0,
            push: None,
            read_timeout: Duration::from_secs((policy.active_seconds + 10).min(policy.wall_seconds)),
        };
        worker.send(serde_json::to_vec(&req)?).await?;
        Ok(worker)
    }
    fn worker_error(&self, code: &str, actual: u64, limit: u64, unit: &str) -> anyhow::Error {
        let f = RuntimeFault {
            code: code.into(),
            actual: Some(actual),
            limit: Some(limit),
            unit: Some(unit.into()),
        };
        self.control.report(&f);
        f.into()
    }
    fn pipe_error(&self, code: &str) -> anyhow::Error {
        let fault = RuntimeFault { code: code.into(), actual: None, limit: None, unit: None };
        self.control.report(&fault);
        fault.into()
    }
    pub async fn send(&mut self, mut data: Vec<u8>) -> Result<()> {
        if data.len() > LIMIT {
            return Err(self.worker_error("WORKER_INPUT_LIMIT", data.len() as u64, LIMIT as u64, "bytes"));
        }
        let start = Instant::now();
        data.push(b'\n');
        timeout(IPC_TIMEOUT, self.input.write_all(&data))
            .await
            .map_err(|_| {
                self.worker_error(
                    "WORKER_TIMEOUT",
                    start.elapsed().as_millis() as u64,
                    IPC_TIMEOUT.as_millis() as u64,
                    "ms",
                )
            })?
            .map_err(|_| self.pipe_error("WORKER_TRANSFER_FAILED"))?;
        Ok(())
    }
    /// One deadline for the whole reply. No extra task or queue between the
    /// authorized data source and the worker waiting for this exact request.
    pub async fn send_bytes(&mut self, request: u64, stream: u64, data: &[u8]) -> Result<()> {
        let start = Instant::now();
        timeout(IPC_TIMEOUT, async {
            let mut rest = data;
            let mut part = 0;
            loop {
                let (chunk, next) = rest.split_at(rest.len().min(pipe::CHUNK));
                let header = pipe::header(request, stream, part, chunk.len(), next.is_empty())?;
                self.input.write_all(&header).await?;
                self.input.write_all(chunk).await?;
                if next.is_empty() {
                    return std::io::Result::Ok(());
                }
                rest = next;
                part += 1;
            }
        })
        .await
        .map_err(|_| {
            self.worker_error(
                "WORKER_TIMEOUT",
                start.elapsed().as_millis() as u64,
                IPC_TIMEOUT.as_millis() as u64,
                "ms",
            )
        })?
        .map_err(|_| self.pipe_error("WORKER_TRANSFER_FAILED"))?;
        Ok(())
    }
    pub(super) fn take_push(&mut self) -> Option<Bytes> {
        self.push.take()
    }
    pub async fn next(&mut self) -> Result<WorkerMessage> {
        let start = Instant::now();
        if self.push.is_some() {
            return Err(self.pipe_error("WORKER_PROTOCOL_ERROR"));
        }
        timeout(self.read_timeout, async {
            let mut bytes = Vec::new();
            (&mut self.output)
                .take((LIMIT + 1) as u64)
                .read_until(b'\n', &mut bytes)
                .await
                .map_err(|_| self.pipe_error("WORKER_TRANSFER_FAILED"))?;
            // Skip the harness's own lines before the first message.
            #[cfg(test)]
            while !bytes.is_empty() && !bytes.starts_with(b"{") {
                bytes.clear();
                (&mut self.output)
                    .take((LIMIT + 1) as u64)
                    .read_until(b'\n', &mut bytes)
                    .await
                    .map_err(|_| self.pipe_error("WORKER_TRANSFER_FAILED"))?;
            }
            if bytes.last() != Some(&b'\n') {
                if bytes.len() > LIMIT {
                    return Err(self.worker_error(
                        "WORKER_MESSAGE_LIMIT",
                        bytes.len() as u64,
                        LIMIT as u64,
                        "bytes",
                    ));
                }
                return Err(self.pipe_error("WORKER_TRANSFER_FAILED"));
            }
            let message =
                serde_json::from_slice(&bytes).map_err(|_| self.pipe_error("WORKER_PROTOCOL_ERROR"))?;
            if let WorkerMessage::Call(frame) = &message {
                self.request =
                    self.request.checked_add(1).ok_or_else(|| self.pipe_error("WORKER_PROTOCOL_ERROR"))?;
                if let Frame::Push { id, length } = frame {
                    let expected = pipe::push_header(self.request, *id, *length)
                        .map_err(|_| self.pipe_error("WORKER_PROTOCOL_ERROR"))?;
                    let mut header = [0; pipe::HEADER];
                    self.output
                        .read_exact(&mut header)
                        .await
                        .map_err(|_| self.pipe_error("WORKER_TRANSFER_FAILED"))?;
                    if header != expected {
                        return Err(self.pipe_error("WORKER_PROTOCOL_ERROR"));
                    }
                    let mut data = vec![0; *length];
                    self.output
                        .read_exact(&mut data)
                        .await
                        .map_err(|_| self.pipe_error("WORKER_TRANSFER_FAILED"))?;
                    self.push = Some(Bytes::from(data));
                }
            }
            if matches!(message, WorkerMessage::Done(_)) {
                if let WorkerMessage::Done(ref out) = message
                    && let Some(f) = &out.fault
                {
                    self.control.report(f);
                }
                if !self.child.wait().await?.success() {
                    return Err(self.pipe_error("WORKER_TRANSFER_FAILED"));
                }
            }
            Ok(message)
        })
        .await
        .map_err(|_| {
            self.worker_error(
                "WORKER_TIMEOUT",
                start.elapsed().as_millis() as u64,
                self.read_timeout.as_millis() as u64,
                "ms",
            )
        })?
    }
}

#[cfg(test)]
#[test]
#[ignore = "worker process of the other tests"]
fn child() {
    println!();
    let done = unum_runtime::worker().is_ok();
    std::process::exit(i32::from(!done));
}

#[cfg(test)]
#[tokio::test]
async fn cancelling_a_blocked_binary_write_releases_the_worker_slot() -> Result<()> {
    let control = Arc::new(Control::default());
    control.apply(1, ResourcePolicy { workers: 1, ..Default::default() });
    // Deliberately keep the disposable fixture away from stdin until cancelled.
    let req = serde_json::from_value(
        serde_json::json!({"live":true,"code":"await tools.search({});while(true){}"}),
    )?;
    let mut worker = Worker::start(req, &control).await?;
    assert!(matches!(worker.next().await?, WorkerMessage::Call(_)));
    worker.send(br#"{"value":[]}"#.to_vec()).await?;
    let data = vec![0; unum_proto::runtime::FILE_READ_BYTES];
    assert!(timeout(Duration::from_millis(200), worker.send_bytes(2, 0, &data)).await.is_err());
    assert!(control.acquire().is_err());
    drop(worker);
    let req = serde_json::from_value(serde_json::json!({"code":"return 42"}))?;
    let mut next = Worker::start(req, &control).await?;
    let WorkerMessage::Done(out) = next.next().await? else { panic!() };
    assert_eq!(out.result, 42);
    Ok(())
}

#[cfg(test)]
#[tokio::test]
async fn mixed_calls_share_push_sequence_and_preserve_view_bytes() -> Result<()> {
    let control = Arc::new(Control::default());
    let code = r#"
        const fake = hostCall(JSON.stringify({push:{id:7,length:3}}));
        if (!JSON.parse(fake).error) throw Error('control-only push');
        if (!JSON.parse(hostPush(7, new Uint8Array(96*1024 + 1))).error) throw Error('oversize');
        await tools.search({});
        const view = new Uint8Array([1,0,10,255,2]).subarray(1,4);
        return JSON.parse(hostPush(7, view)).value;
    "#;
    let req = serde_json::from_value(serde_json::json!({"live":true,"code":code}))?;
    let mut worker = Worker::start(req, &control).await?;
    assert!(matches!(worker.next().await?, WorkerMessage::Call(Frame::Search(_))));
    assert!(worker.take_push().is_none());
    worker.send(br#"{"value":[]}"#.to_vec()).await?;
    assert!(matches!(worker.next().await?, WorkerMessage::Call(Frame::Push { id: 7, length: 3 })));
    assert_eq!(worker.take_push().as_deref(), Some(&[0, 10, 255][..]));
    assert!(worker.take_push().is_none());
    worker.send(br#"{"value":42}"#.to_vec()).await?;
    let WorkerMessage::Done(out) = worker.next().await? else { panic!() };
    assert_eq!(out.result, 42);
    Ok(())
}
