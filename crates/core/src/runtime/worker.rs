//! One subprocess per invocation. Dropping a turn kills its worker, including
//! while a host call is blocked on an approval or an upstream response.
use anyhow::{Context, Result, ensure};
use std::{process::Stdio, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    process::{Child, ChildStdin, ChildStdout, Command},
    sync::{Semaphore, SemaphorePermit},
    time::timeout,
};
use unum_proto::runtime::{Execution, WorkerMessage};

const LIMIT: usize = 2 * 1024 * 1024;
static SLOTS: Semaphore = Semaphore::const_new(4);

pub(super) struct Worker {
    child: Child,
    input: ChildStdin,
    output: BufReader<ChildStdout>,
    _permit: SemaphorePermit<'static>,
}
impl Worker {
    pub async fn start(req: Execution) -> Result<Self> {
        let permit = SLOTS.try_acquire().context("runtime busy")?;
        let mut command = Command::new(std::env::current_exe()?);
        #[cfg(windows)]
        command.creation_flags(0x08000000); // CREATE_NO_WINDOW
        let mut child = command
            .arg("runtime")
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
        ensure!(data.len() <= LIMIT, "runtime input too large");
        data.push(b'\n');
        timeout(Duration::from_secs(5), self.input.write_all(&data))
            .await
            .context("worker input timeout")??;
        Ok(())
    }
    pub async fn next(&mut self) -> Result<WorkerMessage> {
        timeout(Duration::from_secs(5), async {
            let mut bytes = Vec::new();
            (&mut self.output).take((LIMIT + 1) as u64).read_until(b'\n', &mut bytes).await?;
            ensure!(bytes.last() == Some(&b'\n'), "runtime stopped or exceeded output limit");
            let message = serde_json::from_slice(&bytes)?;
            if matches!(message, WorkerMessage::Done(_)) {
                ensure!(self.child.wait().await?.success(), "runtime failed");
            }
            Ok(message)
        })
        .await
        .context("runtime timed out")?
    }
}
