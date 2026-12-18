//! Operation handlers. Mode and root checks live here so that every op goes
//! through the same gate.

use std::{
    collections::HashSet,
    path::{Path, PathBuf},
    process::Stdio,
    sync::Mutex,
    time::{Duration, Instant},
};

use agent_proto::{
    AccessMode,
    envd::{DirEntry, EnvdStatus, ExecRequest, ExecResult, Op, OpResult, OpValue},
};
use anyhow::{Result, bail};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};

const MAX_READ_BYTES: u64 = 1024 * 1024;

pub struct State {
    pub mode: AccessMode,
    pub roots: Vec<PathBuf>,
    started: Instant,
    /// Running child groups reported by status.
    pgids: Mutex<HashSet<u32>>,
}

impl State {
    pub fn new(mode: AccessMode, roots: Vec<PathBuf>) -> Self {
        Self { mode, roots, started: Instant::now(), pgids: Mutex::new(HashSet::new()) }
    }

    pub async fn handle(&self, op: Op) -> OpResult {
        match self.dispatch(op).await {
            Ok(value) => OpResult::Ok { value },
            Err(e) => OpResult::Err { message: format!("{e:#}") },
        }
    }

    async fn dispatch(&self, op: Op) -> Result<OpValue> {
        match op {
            Op::Exec(req) => {
                self.require_write("exec")?;
                if !self.roots.is_empty() {
                    // Commands can touch anything; only allow exec when the
                    // user granted read-write, and pin cwd inside a root.
                    let cwd = req.cwd.as_deref().unwrap_or(".");
                    self.resolve(cwd, false)?;
                }
                Ok(OpValue::Exec(self.exec(req).await?))
            }
            Op::ReadFile { path, max_bytes } => {
                let path = self.resolve(&path, false)?;
                let limit = max_bytes.unwrap_or(MAX_READ_BYTES).min(MAX_READ_BYTES);
                let file = tokio::fs::File::open(&path).await?;
                let mut buf = Vec::new();
                file.take(limit + 1).read_to_end(&mut buf).await?;
                let truncated = buf.len() as u64 > limit;
                buf.truncate(limit as usize);
                Ok(OpValue::File { content: String::from_utf8_lossy(&buf).into_owned(), truncated })
            }
            Op::WriteFile { path, content } => {
                self.require_write("write_file")?;
                let path = self.resolve(&path, true)?;
                if let Some(parent) = path.parent() {
                    tokio::fs::create_dir_all(parent).await?;
                }
                tokio::fs::write(&path, content).await?;
                Ok(OpValue::Done)
            }
            Op::ListDir { path } => {
                // An empty path is the drive picker, not the process working directory.
                #[cfg(windows)]
                if path.is_empty() && self.roots.is_empty() {
                    // SAFETY: GetLogicalDrives takes no pointers and returns a bit mask.
                    let mask = unsafe { windows_sys::Win32::Storage::FileSystem::GetLogicalDrives() };
                    if mask == 0 {
                        return Err(std::io::Error::last_os_error().into());
                    }
                    let entries = ('A'..='Z')
                        .enumerate()
                        .filter(|(i, _)| mask & (1 << i) != 0)
                        .map(|(_, drive)| DirEntry { name: format!("{drive}:\\"), is_dir: true, size: 0 })
                        .collect();
                    return Ok(OpValue::Dir { entries });
                }
                let path = self.resolve(&path, false)?;
                let mut rd = tokio::fs::read_dir(&path).await?;
                let mut entries = Vec::new();
                while let Some(e) = rd.next_entry().await? {
                    let meta = match e.metadata().await {
                        Ok(meta) => meta,
                        Err(e)
                            if matches!(
                                e.kind(),
                                std::io::ErrorKind::PermissionDenied | std::io::ErrorKind::NotFound
                            ) =>
                        {
                            continue;
                        }
                        Err(e) => return Err(e.into()),
                    };
                    entries.push(DirEntry {
                        name: e.file_name().to_string_lossy().into_owned(),
                        is_dir: meta.is_dir(),
                        size: meta.len(),
                    });
                }
                entries.sort_by(|a, b| b.is_dir.cmp(&a.is_dir).then(a.name.cmp(&b.name)));
                Ok(OpValue::Dir { entries })
            }
            Op::Stat { path } => {
                let resolved = self.resolve(&path, false)?;
                let meta = tokio::fs::metadata(&resolved).await?;
                Ok(OpValue::Stat(DirEntry { name: path, is_dir: meta.is_dir(), size: meta.len() }))
            }
            Op::Status => Ok(OpValue::Status(self.status())),
        }
    }

    fn require_write(&self, what: &str) -> Result<()> {
        if self.mode == AccessMode::ReadOnly {
            bail!("{what} is not allowed: this environment is read-only");
        }
        Ok(())
    }

    /// Resolves `path` and checks it is inside an allowed root. For paths that
    /// may not exist yet (`allow_missing`), the parent must exist.
    fn resolve(&self, path: &str, allow_missing: bool) -> Result<PathBuf> {
        let p = Path::new(path);
        let resolved = match std::fs::canonicalize(p) {
            Ok(r) => r,
            Err(e) if allow_missing && e.kind() == std::io::ErrorKind::NotFound => {
                let parent = p.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or(Path::new("."));
                let name = p.file_name().ok_or_else(|| anyhow::anyhow!("invalid path {path}"))?;
                let parent = std::fs::canonicalize(parent).or_else(|_| nearest_existing(parent))?;
                parent.join(name)
            }
            Err(e) => return Err(anyhow::anyhow!("{path}: {e}")),
        };
        if self.roots.is_empty() || self.roots.iter().any(|r| resolved.starts_with(r)) {
            Ok(resolved)
        } else {
            bail!("{path} is outside the allowed roots")
        }
    }

    async fn exec(&self, req: ExecRequest) -> Result<ExecResult> {
        let timeout = Duration::from_secs(
            req.timeout_sec.unwrap_or(ExecRequest::DEFAULT_TIMEOUT_SEC).min(ExecRequest::MAX_TIMEOUT_SEC),
        );
        let mut cmd = shell_command(&req.cmd);
        if let Some(cwd) = &req.cwd {
            cmd.current_dir(cwd);
        }
        cmd.envs(req.env.iter().map(|(k, v)| (k, v)))
            .stdin(if req.stdin.is_some() { Stdio::piped() } else { Stdio::null() })
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        #[cfg(unix)]
        cmd.process_group(0);

        let started = Instant::now();
        let mut child = cmd.spawn()?;
        let pgid = child.id();
        if let Some(pgid) = pgid {
            self.pgids.lock().unwrap().insert(pgid);
        }
        if let (Some(input), Some(mut stdin)) = (req.stdin, child.stdin.take()) {
            tokio::spawn(async move {
                let _ = stdin.write_all(input.as_bytes()).await;
            });
        }
        let out = tokio::spawn(read_capped(child.stdout.take().unwrap()));
        let err = tokio::spawn(read_capped(child.stderr.take().unwrap()));

        let (exit_code, timed_out) = match tokio::time::timeout(timeout, child.wait()).await {
            Ok(status) => (status?.code(), false),
            Err(_) => {
                if let Some(pgid) = pgid {
                    kill_group(pgid);
                }
                let _ = child.kill().await;
                (None, true)
            }
        };
        if let Some(pgid) = pgid {
            // Background children of the command keep the pipes open; kill
            // the whole group so the readers finish.
            kill_group(pgid);
            self.pgids.lock().unwrap().remove(&pgid);
        }
        let (stdout, t1) = out.await?;
        let (stderr, t2) = err.await?;
        Ok(ExecResult {
            exit_code,
            stdout,
            stderr,
            truncated: t1 || t2,
            timed_out,
            duration_ms: started.elapsed().as_millis() as u64,
        })
    }

    fn status(&self) -> EnvdStatus {
        EnvdStatus {
            uptime_sec: self.started.elapsed().as_secs(),
            running_processes: self.pgids.lock().unwrap().len(),
            load_avg_1m: std::fs::read_to_string("/proc/loadavg")
                .ok()
                .and_then(|s| s.split_whitespace().next()?.parse().ok()),
            mem_available_kb: std::fs::read_to_string("/proc/meminfo").ok().and_then(|s| {
                s.lines().find(|l| l.starts_with("MemAvailable:"))?.split_whitespace().nth(1)?.parse().ok()
            }),
            disk_free_kb: disk_free_kb(),
        }
    }
}

fn nearest_existing(p: &Path) -> std::io::Result<PathBuf> {
    let mut cur = p.to_path_buf();
    let mut rest = Vec::new();
    loop {
        if let Ok(c) = std::fs::canonicalize(&cur) {
            return Ok(rest.into_iter().rev().fold(c, |acc: PathBuf, n| acc.join(n)));
        }
        match (cur.file_name().map(|n| n.to_owned()), cur.parent()) {
            (Some(n), Some(parent)) => {
                rest.push(n);
                cur = parent.to_path_buf();
            }
            _ => {
                return Err(std::io::Error::new(std::io::ErrorKind::NotFound, "no existing ancestor"));
            }
        }
    }
}

async fn read_capped<R: AsyncRead + Unpin>(mut r: R) -> (String, bool) {
    let mut buf = Vec::new();
    let mut chunk = [0u8; 8192];
    let mut truncated = false;
    loop {
        match r.read(&mut chunk).await {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                let room = ExecRequest::MAX_OUTPUT_BYTES.saturating_sub(buf.len());
                if n > room {
                    truncated = true;
                }
                buf.extend_from_slice(&chunk[..n.min(room)]);
            }
        }
    }
    (String::from_utf8_lossy(&buf).into_owned(), truncated)
}

#[cfg(unix)]
fn shell_command(cmd: &str) -> tokio::process::Command {
    let mut c = tokio::process::Command::new("/bin/sh");
    c.arg("-c").arg(cmd);
    c
}

#[cfg(windows)]
fn shell_command(cmd: &str) -> tokio::process::Command {
    let mut c = tokio::process::Command::new("powershell.exe");
    c.args(["-NoProfile", "-NonInteractive", "-Command", cmd]);
    c
}

#[cfg(unix)]
fn kill_group(pgid: u32) {
    // SAFETY: killpg only sends a signal.
    unsafe {
        libc::killpg(pgid as libc::pid_t, libc::SIGKILL);
    }
}

#[cfg(windows)]
fn kill_group(_pgid: u32) {
    // TODO: use a Job Object on Windows.
}

#[cfg(unix)]
fn disk_free_kb() -> Option<u64> {
    let path = std::ffi::CString::new("/").ok()?;
    let mut st: libc::statvfs = unsafe { std::mem::zeroed() };
    // SAFETY: path is a valid C string and st is a valid out pointer.
    if unsafe { libc::statvfs(path.as_ptr(), &mut st) } != 0 {
        return None;
    }
    Some(st.f_bavail as u64 * st.f_frsize as u64 / 1024)
}

#[cfg(windows)]
fn disk_free_kb() -> Option<u64> {
    None
}
