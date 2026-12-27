//! One subprocess per invocation. Dropping a turn kills its worker, including
//! while a host call is blocked on an approval or an upstream response.
use anyhow::{Context, Result, ensure};
use std::{process::Stdio, time::Instant};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    process::{Child, ChildStdin, ChildStdout, Command},
    sync::{Semaphore, SemaphorePermit},
    time::timeout,
};
use unum_proto::runtime::{Execution, WorkerMessage};

use unum_runtime::limits::{self, IPC as LIMIT, IPC_TIMEOUT};
static SLOTS: Semaphore =
    // Unit tests share one process and must not see each other as load.
    Semaphore::const_new(if cfg!(test) { 64 } else { limits::WORKERS });

pub(super) struct Worker {
    child: Child,
    input: ChildStdin,
    output: BufReader<ChildStdout>,
    _permit: SemaphorePermit<'static>,
}
impl Worker {
    pub async fn start(req: Execution) -> Result<Self> {
        let permit = SLOTS.try_acquire().with_context(|| {
            format!("runtime busy: occupied={} limit={}", limits::WORKERS, limits::WORKERS)
        })?;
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
        };
        worker.send(serde_json::to_vec(&req)?).await?;
        Ok(worker)
    }
    pub async fn send(&mut self, mut data: Vec<u8>) -> Result<()> {
        limits::check("worker input bytes", data.len(), LIMIT)?;
        let start = Instant::now();
        data.push(b'\n');
        timeout(IPC_TIMEOUT, self.input.write_all(&data))
            .await
            .map_err(|_| limits::timeout("worker input", start, IPC_TIMEOUT))??;
        Ok(())
    }
    pub async fn next(&mut self) -> Result<WorkerMessage> {
        let start = Instant::now();
        timeout(IPC_TIMEOUT, async {
            let mut bytes = Vec::new();
            (&mut self.output).take((LIMIT + 1) as u64).read_until(b'\n', &mut bytes).await?;
            // Skip the harness's own lines before the first message.
            #[cfg(test)]
            while !bytes.is_empty() && !bytes.starts_with(b"{") {
                bytes.clear();
                (&mut self.output).take((LIMIT + 1) as u64).read_until(b'\n', &mut bytes).await?;
            }
            if bytes.last() != Some(&b'\n') {
                ensure!(
                    bytes.len() <= LIMIT,
                    "worker message bytes: actual_at_least={} limit={LIMIT}",
                    bytes.len()
                );
                anyhow::bail!("runtime stopped before completing message: received_bytes={}", bytes.len());
            }
            let message = serde_json::from_slice(&bytes)?;
            if matches!(message, WorkerMessage::Done(_)) {
                ensure!(self.child.wait().await?.success(), "runtime failed");
            }
            Ok(message)
        })
        .await
        .map_err(|_| limits::timeout("worker response", start, IPC_TIMEOUT))?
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
