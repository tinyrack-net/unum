//! Files and commands use the local OS account and its permissions.

use std::{
    collections::HashSet,
    path::Path,
    process::Stdio,
    sync::Mutex,
    time::{Duration, Instant},
};

use anyhow::Result;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};
use unum_proto::envd::{DirEntry, EnvdStatus, ExecRequest, ExecResult, Op, OpResult, OpValue};

const MAX_READ_BYTES: u64 = 1024 * 1024;

pub struct State {
    wsl: Option<crate::wsl::Distribution>,
    started: Instant,
    searches: crate::search::Searches,
    guest_searches: crate::wsl::Searches,
    /// Running child groups reported by status.
    pgids: Mutex<HashSet<u32>>,
}

impl State {
    pub fn new(wsl: Option<uuid::Uuid>) -> Self {
        Self {
            wsl: wsl.map(crate::wsl::Distribution),
            searches: Default::default(),
            guest_searches: Default::default(),
            started: Instant::now(),
            pgids: Mutex::new(HashSet::new()),
        }
    }

    pub async fn handle(&self, op: Op) -> OpResult {
        match self.dispatch(op).await {
            Ok(value) => OpResult::Ok { value },
            Err(e) => OpResult::Err { message: format!("{e:#}") },
        }
    }

    async fn dispatch(&self, op: Op) -> Result<OpValue> {
        if let Some(wsl) = &self.wsl
            && !matches!(op, Op::Exec(_) | Op::Status | Op::McpCall { .. } | Op::McpGet | Op::McpUpdate(_))
        {
            if let Op::SearchDirs { root, query, hidden, cursor } = op {
                return tokio::time::timeout(
                    Duration::from_secs(28),
                    self.guest_searches.page(wsl, root, query, hidden, cursor),
                )
                .await?;
            }
            return wsl.files(op).await;
        }
        match op {
            Op::McpCall { .. } | Op::McpGet | Op::McpUpdate(_) => {
                anyhow::bail!("MCP requires a negotiated session")
            }
            Op::Home => anyhow::bail!("Home is advertised at connection"),
            Op::Exec(req) => Ok(OpValue::Exec(self.exec(req).await?)),
            Op::ReadFile { path, max_bytes } => {
                let limit = max_bytes.unwrap_or(MAX_READ_BYTES).min(MAX_READ_BYTES);
                let file = tokio::fs::File::open(&path).await?;
                let mut buf = Vec::new();
                file.take(limit + UTF8_LOOKAHEAD as u64).read_to_end(&mut buf).await?;
                Ok(capped_file(&buf, limit as usize))
            }
            Op::ReadBytes { path } => {
                use base64::{Engine, engine::general_purpose::STANDARD};
                use unum_proto::client::MAX_FILE_BYTES;
                anyhow::ensure!(tokio::fs::metadata(&path).await?.is_file(), "Expected a regular file");
                let file = tokio::fs::File::open(path).await?;
                let mut bytes = Vec::new();
                file.take(MAX_FILE_BYTES as u64 + 1).read_to_end(&mut bytes).await?;
                anyhow::ensure!(bytes.len() <= MAX_FILE_BYTES, "File exceeds attachment limit");
                Ok(OpValue::Bytes { data: STANDARD.encode(bytes) })
            }
            Op::WriteBytes { path, data } => {
                use base64::{Engine, engine::general_purpose::STANDARD};
                let bytes = STANDARD.decode(data)?;
                let path = Path::new(&path);
                if let Some(parent) = path.parent() {
                    tokio::fs::create_dir_all(parent).await?;
                }
                tokio::fs::write(path, bytes).await?;
                Ok(OpValue::Done)
            }
            Op::WriteFile { path, content } => {
                let path = Path::new(&path);
                if let Some(parent) = path.parent() {
                    tokio::fs::create_dir_all(parent).await?;
                }
                tokio::fs::write(path, content).await?;
                Ok(OpValue::Done)
            }
            Op::SearchDirs { root, query, hidden, cursor } => {
                let searches = self.searches.clone();
                let page =
                    tokio::task::spawn_blocking(move || searches.page(root, query, hidden, cursor)).await??;
                Ok(OpValue::Search(page))
            }
            Op::ListDir { path, page } => {
                // An empty path is the drive picker, not the process working directory.
                #[cfg(windows)]
                if path.is_empty() {
                    // SAFETY: GetLogicalDrives takes no pointers and returns a bit mask.
                    let mask = unsafe { windows_sys::Win32::Storage::FileSystem::GetLogicalDrives() };
                    if mask == 0 {
                        return Err(std::io::Error::last_os_error().into());
                    }
                    let entries: Vec<_> = ('A'..='Z')
                        .enumerate()
                        .filter(|(i, _)| mask & (1 << i) != 0)
                        .map(|(_, drive)| DirEntry {
                            name: format!("{drive}:\\"),
                            hidden: false,
                            is_dir: true,
                            size: 0,
                        })
                        .collect();
                    if let Some(window) = page {
                        return Ok(OpValue::Folders(
                            window.select(entries.into_iter().map(|e| e.name).collect()),
                        ));
                    }
                    return Ok(OpValue::Dir { entries });
                }
                if let Some(window) = page {
                    return tokio::task::spawn_blocking(move || {
                        let mut names = Vec::new();
                        for entry in std::fs::read_dir(path)? {
                            let entry = entry?;
                            let kind = match entry.file_type() {
                                Ok(kind) => kind,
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
                            if !kind.is_dir() {
                                continue;
                            }
                            #[cfg(windows)]
                            if !window.hidden
                                && entry
                                    .metadata()
                                    .map_or(true, |meta| crate::search::hidden_attribute(&meta))
                            {
                                continue;
                            }
                            names.push(entry.file_name().to_string_lossy().into_owned());
                        }
                        Ok(OpValue::Folders(window.select(names)))
                    })
                    .await?;
                }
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
                        hidden: crate::search::hidden_attribute(&meta),
                        name: e.file_name().to_string_lossy().into_owned(),
                        is_dir: meta.is_dir(),
                        size: meta.len(),
                    });
                }
                entries.sort_by(|a, b| b.is_dir.cmp(&a.is_dir).then(a.name.cmp(&b.name)));
                Ok(OpValue::Dir { entries })
            }
            Op::CreateDir { path } => {
                // Never reuse an existing directory or implicitly create parents.
                tokio::fs::create_dir(path).await?;
                Ok(OpValue::Done)
            }
            Op::Stat { path } => {
                let meta = tokio::fs::metadata(&path).await?;
                Ok(OpValue::Stat(DirEntry {
                    hidden: crate::search::hidden_attribute(&meta),
                    name: path,
                    is_dir: meta.is_dir(),
                    size: meta.len(),
                }))
            }
            Op::Status => Ok(OpValue::Status(self.status())),
        }
    }

    async fn exec(&self, req: ExecRequest) -> Result<ExecResult> {
        let timeout = Duration::from_secs(
            req.timeout_sec.unwrap_or(ExecRequest::DEFAULT_TIMEOUT_SEC).min(ExecRequest::MAX_TIMEOUT_SEC),
        );
        let mut cmd = if let Some(wsl) = &self.wsl {
            wsl.shell(&req)?
        } else {
            #[cfg(unix)]
            let mut cmd = shell_command(&req.cmd);
            #[cfg(windows)]
            let mut cmd = crate::windows_shell::command(&req.cmd).await;
            if let Some(cwd) = &req.cwd {
                cmd.current_dir(cwd);
            }
            cmd.envs(req.env.iter().map(|(k, v)| (k, v)));
            cmd
        };
        cmd.stdin(if req.stdin.is_some() { Stdio::piped() } else { Stdio::null() })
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

// Up to three more bytes distinguish a split scalar from malformed UTF-8.
pub(crate) const UTF8_LOOKAHEAD: usize = 3;

fn capped_text(data: &[u8], limit: usize) -> (String, bool) {
    let truncated = data.len() > limit;
    let mut end = limit.min(data.len());
    if truncated {
        for start in limit.saturating_sub(UTF8_LOOKAHEAD)..limit {
            let valid = data[start..].utf8_chunks().next().unwrap().valid();
            if valid.chars().next().is_some_and(|c| start + c.len_utf8() > limit) {
                end = start;
                break;
            }
        }
    }
    (String::from_utf8_lossy(&data[..end]).into_owned(), truncated)
}

pub(crate) fn capped_file(data: &[u8], limit: usize) -> OpValue {
    let (content, truncated) = capped_text(data, limit);
    OpValue::File { content, truncated }
}

async fn read_capped<R: AsyncRead + Unpin>(mut r: R) -> (String, bool) {
    let mut buf = Vec::new();
    let mut chunk = [0u8; 8192];
    loop {
        match r.read(&mut chunk).await {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                let room = ExecRequest::MAX_OUTPUT_BYTES + UTF8_LOOKAHEAD - buf.len();
                buf.extend_from_slice(&chunk[..n.min(room)]);
            }
        }
    }
    capped_text(&buf, ExecRequest::MAX_OUTPUT_BYTES)
}

#[cfg(test)]
mod capped_tests {
    use super::*;

    #[tokio::test]
    async fn output_drains_past_a_split_scalar() {
        let prefix = "x".repeat(ExecRequest::MAX_OUTPUT_BYTES - 1);
        let input = format!("{prefix}\u{1f600}{}", "y".repeat(16384));
        let mut bytes = input.as_bytes();
        assert_eq!(read_capped(&mut bytes).await, (prefix, true));
        assert!(bytes.is_empty());
    }

    #[tokio::test]
    async fn file_read_respects_utf8_boundaries() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("unicode.txt");
        let text = "a\u{d55c}\u{1f600}";
        tokio::fs::write(&file, text).await.unwrap();
        let state = State::new(None);
        for limit in 0..=text.len() {
            let op =
                Op::ReadFile { path: file.to_string_lossy().into_owned(), max_bytes: Some(limit as u64) };
            let OpValue::File { content, truncated } = state.dispatch(op).await.unwrap() else {
                panic!("expected file");
            };
            let end = (0..=limit).rev().find(|&i| text.is_char_boundary(i)).unwrap();
            assert_eq!(content, &text[..end]);
            assert_eq!(truncated, limit < text.len());
        }
    }

    #[test]
    fn malformed_bytes_remain_lossy() {
        assert_eq!(capped_text(b"\xff\xe2x", 2), ("\u{fffd}\u{fffd}".into(), true));
        assert_eq!(capped_text(b"\xe2", 1), ("\u{fffd}".into(), false));
    }
}

#[cfg(unix)]
fn shell_command(cmd: &str) -> tokio::process::Command {
    let mut c = tokio::process::Command::new("/bin/sh");
    crate::unix_locale::configure(&mut c);
    c.arg("-c").arg(cmd);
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

#[cfg(test)]
mod folder_tests {
    use super::*;
    use unum_proto::envd::FolderWindow;

    #[tokio::test]
    async fn pages_filter_before_count_and_order_across_boundaries() -> Result<()> {
        let root = tempfile::tempdir()?;
        for name in [".hidden", "Alpha", "beta", "Zulu"] {
            std::fs::create_dir(root.path().join(name))?;
        }
        std::fs::write(root.path().join("a-file"), b"")?;
        let state = State::new(None);
        for (offset, hidden, expected, total) in [
            (0, false, vec!["Alpha", "beta"], 3),
            (2, false, vec!["Zulu"], 3),
            (0, true, vec![".hidden", "Alpha"], 4),
            (usize::MAX, true, vec![], 4),
        ] {
            let page = Some(FolderWindow { offset, hidden, limit: 2 });
            let op = Op::ListDir { path: root.path().display().to_string(), page };
            let OpValue::Folders(reply) = state.dispatch(op).await? else { panic!() };
            assert_eq!(reply.total, total);
            assert_eq!(reply.names, expected);
        }
        Ok(())
    }
}
