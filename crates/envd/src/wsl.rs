//! On-demand WSL transport. No guest service or installation. Bind to a
//! registration ID, never a name that can be reused after unregistering.
use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use std::{process::Stdio, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    process::Command,
};
use unum_proto::{
    client::MAX_FILE_BYTES,
    envd::{DirEntry, DirectoryPage, ExecRequest, Op, OpValue},
};

pub struct Distribution(pub uuid::Uuid);

#[cfg(test)]
#[path = "wsl_tests.rs"]
mod tests;

impl Distribution {
    pub(crate) fn command(&self) -> Command {
        #[cfg(test)]
        if self.0.is_nil() {
            return Command::new("/bin/sh");
        }
        let mut cmd = Command::new(
            std::path::PathBuf::from(std::env::var_os("SystemRoot").unwrap_or_else(|| r"C:\Windows".into()))
                .join("System32")
                .join("wsl.exe"),
        );
        cmd.env_remove("ENVD_TOKEN").args([
            "--distribution-id",
            &self.0.braced().to_string(),
            "--cd",
            "~",
            "--exec",
            "/bin/sh",
        ]);
        cmd
    }

    pub fn shell(&self, req: &ExecRequest) -> Result<Command> {
        let mut cmd = self.command();
        // Pass command, cwd and environment as data, never shell source.
        cmd.args([
            "-c",
            r#"
if [ -n "$1" ]; then cd -- "$1" || exit 1; fi
shell=$SHELL
[ -x "$shell" ] || shell=/bin/sh
script=$2
limit=$3
shift 3
if command -v timeout >/dev/null 2>&1; then
  exec timeout -k 1 "$limit" env "$@" "$shell" -lc "$script"
fi
exec env "$@" "$shell" -lc "$script"
"#,
            "unum",
            req.cwd.as_deref().unwrap_or(""),
            &req.cmd,
            &req.timeout_sec
                .unwrap_or(ExecRequest::DEFAULT_TIMEOUT_SEC)
                .clamp(1, ExecRequest::MAX_TIMEOUT_SEC)
                .to_string(),
        ]);
        for (key, value) in &req.env {
            ensure!(
                !key.is_empty() && !key.starts_with('-') && !key.contains('='),
                "Invalid environment variable"
            );
            cmd.arg(format!("{key}={value}"));
        }
        Ok(cmd)
    }

    async fn run(&self, script: &str, path: &str, input: Option<Vec<u8>>, limit: usize) -> Result<Vec<u8>> {
        let mut cmd = self.command();
        // Relative names beginning with '-' must not turn into utility flags.
        let path = if path.starts_with('-') { format!("./{path}") } else { path.to_owned() };
        let mut child = cmd
            .args(["-ec", script, "unum", &path])
            .kill_on_drop(true)
            .stdin(if input.is_some() { Stdio::piped() } else { Stdio::null() })
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()?;
        let mut stdin = child.stdin.take();
        let mut stdout = child.stdout.take().unwrap().take(limit as u64 + 1);
        let mut stderr = child.stderr.take().unwrap();
        let mut bytes = vec![];
        let mut errors = vec![];
        let write = async move {
            if let (Some(mut pipe), Some(data)) = (stdin.take(), input) {
                pipe.write_all(&data).await?;
            }
            std::io::Result::Ok(())
        };
        let read = async {
            stdout.read_to_end(&mut bytes).await?;
            ensure!(bytes.len() <= limit, "WSL output exceeds limit");
            anyhow::Ok(())
        };
        let drain = async {
            (&mut stderr).take(4096).read_to_end(&mut errors).await?;
            tokio::io::copy(&mut stderr, &mut tokio::io::sink()).await?;
            anyhow::Ok(())
        };
        let (_, _, write_result, status) =
            tokio::try_join!(read, drain, async { anyhow::Ok(write.await) }, async {
                anyhow::Ok(child.wait().await?)
            })?;
        ensure!(status.success(), "WSL {status}: {}", String::from_utf8_lossy(&errors).trim());
        write_result?;
        Ok(bytes)
    }

    async fn write(&self, path: &str, data: Vec<u8>) -> Result<OpValue> {
        self.run(
            r#"case "$1" in */*) parent=${1%/*}; [ -z "$parent" ] || mkdir -p "$parent";; esac
cat > "$1""#,
            path,
            Some(data),
            0,
        )
        .await?;
        Ok(OpValue::Done)
    }

    pub async fn files(&self, op: Op) -> Result<OpValue> {
        tokio::time::timeout(Duration::from_secs(28), self.dispatch(op)).await?
    }

    async fn dispatch(&self, op: Op) -> Result<OpValue> {
        match op {
            Op::Home => {
                let path = String::from_utf8(self.run(r#"printf %s "$HOME""#, "", None, 65536).await?)?;
                ensure!(path.starts_with('/'), "Invalid WSL home");
                Ok(OpValue::Home { path })
            }
            Op::ReadFile { path, max_bytes } => {
                let max = max_bytes.unwrap_or(1048576).min(1048576) as usize;
                let mut data =
                    self.run(&format!(r#"head -c {} < "$1""#, max + 1), &path, None, max + 1).await?;
                let truncated = data.len() > max;
                data.truncate(max);
                Ok(OpValue::File { content: String::from_utf8_lossy(&data).into_owned(), truncated })
            }
            Op::ReadBytes { path } => {
                let data = self.run(r#"test -f "$1" && cat < "$1""#, &path, None, MAX_FILE_BYTES).await?;
                Ok(OpValue::Bytes { data: STANDARD.encode(data) })
            }
            Op::WriteBytes { path, data } => self.write(&path, STANDARD.decode(data)?).await,
            Op::WriteFile { path, content } => self.write(&path, content.into_bytes()).await,
            Op::CreateDir { path } => {
                self.run(r#"mkdir "$1""#, &path, None, 0).await?;
                Ok(OpValue::Done)
            }
            Op::Stat { path } => {
                let data = self.run(r#"stat -L -c '%f %s' "$1""#, &path, None, 128).await?;
                entry(path, &data).map(OpValue::Stat)
            }
            Op::ListDir { path, page: Some(window) } => {
                let data = self
                    .run(
                        r#"cd -- "$1"
find . -mindepth 1 -maxdepth 1 -type d -print0"#,
                        &path,
                        None,
                        16 << 20,
                    )
                    .await?;
                tokio::task::spawn_blocking(move || {
                    let names = data
                        .split(|b| *b == 0)
                        .filter_map(|s| s.strip_prefix(b"./"))
                        .map(|s| String::from_utf8(s.to_vec()))
                        .collect::<Result<Vec<_>, _>>()?;
                    Ok(OpValue::Folders(window.select(names)))
                })
                .await?
            }
            Op::ListDir { path, page: None } => {
                // NUL framing preserves whitespace and newlines. Batch stat calls.
                let data=self.run(r#"cd -- "$1"
find . -mindepth 1 -maxdepth 1 -exec sh -c 'for f do printf "%s\0" "$f"; done; stat -c "%f %s" "$@" | tr "\n" "\0"; printf "\0"' sh {} +"#,&path,None,16<<20).await?;
                let mut entries = vec![];
                let mut fields = data.split(|b| *b == 0).peekable();
                while fields.peek().is_some_and(|s| !s.is_empty()) {
                    let mut names = vec![];
                    while fields.peek().is_some_and(|s| s.starts_with(b"./")) {
                        names.push(String::from_utf8(fields.next().unwrap()[2..].to_vec())?);
                    }
                    ensure!(!names.is_empty(), "Invalid WSL directory response");
                    for name in names {
                        entries.push(entry(name, fields.next().context("Missing stat")?)?);
                    }
                    ensure!(fields.next() == Some(&[][..]), "Invalid WSL directory response");
                }
                entries.sort_by(|a, b| b.is_dir.cmp(&a.is_dir).then(a.name.cmp(&b.name)));
                Ok(OpValue::Dir { entries })
            }
            _ => bail!("Not a WSL file operation"),
        }
    }
}

fn entry(name: String, meta: &[u8]) -> Result<DirEntry> {
    let (mode, size) = std::str::from_utf8(meta)?.trim().split_once(' ').context("Invalid WSL stat")?;
    Ok(DirEntry {
        name,
        is_dir: u32::from_str_radix(mode, 16)? & 0xf000 == 0x4000,
        size: size.parse()?,
        hidden: false,
    })
}

// Don't leave a guest process running between requests. Re-read only the bounded
// prefix needed to resume, at a complete NUL-delimited record boundary.
#[derive(Default)]
pub struct Searches(std::sync::Mutex<std::collections::VecDeque<(uuid::Uuid, Walk)>>);
struct Walk {
    terms: (String, String, bool),
    offset: usize,
    found: usize,
}
impl Searches {
    pub async fn page(
        &self,
        guest: &Distribution,
        root: String,
        query: String,
        hidden: bool,
        cursor: Option<uuid::Uuid>,
    ) -> Result<OpValue> {
        const MAX: usize = 8 << 20;
        ensure!(!query.trim().is_empty() && query.len() <= 4096, "Invalid folder search");
        let terms = (root, query.to_lowercase(), hidden);
        let mut walk = if let Some(id) = cursor {
            let mut cache = self.0.lock().unwrap();
            let idx = cache.iter().position(|(key, _)| *key == id).context("Folder search expired")?;
            let (_, walk) = cache.remove(idx).unwrap();
            ensure!(walk.terms == terms, "Folder search changed");
            walk
        } else {
            Walk { terms, offset: 0, found: 0 }
        };
        let (root, query, _) = &walk.terms;
        let prune = if hidden { "" } else { "-name '.*' -prune -o" };
        let limit = (walk.offset + (256 << 10)).min(MAX);
        let script = format!(
            r#"cd -- "$1"; find . -mindepth 1 {prune} -type d -print0 2>/dev/null | head -c {limit}"#
        );
        let data = guest.run(&script, root, None, limit).await?;
        let remaining = data.get(walk.offset..).context("Folder search changed")?;
        let mut paths = vec![];
        for raw in remaining.split_inclusive(|b| *b == 0) {
            let Some(name) = raw.strip_suffix(&[0]) else { break };
            walk.offset += raw.len();
            let Some(name) = name.strip_prefix(b"./") else { bail!("Folder search changed") };
            let Ok(rel) = std::str::from_utf8(name) else { continue };
            let candidate = if query.contains('/') { rel } else { rel.rsplit('/').next().unwrap() };
            if candidate.to_lowercase().contains(query) {
                paths.push(format!("{}/{}", root.trim_end_matches('/'), rel));
                walk.found += 1;
                if paths.len() == 32 || walk.found == 200 {
                    break;
                }
            }
        }
        let truncated = walk.found == 200 || (data.len() == MAX && paths.len() < 32);
        let cursor = if !truncated && (walk.offset < data.len() || data.len() == limit) {
            let id = uuid::Uuid::new_v4();
            let mut cache = self.0.lock().unwrap();
            if cache.len() >= 8 {
                cache.pop_front();
            }
            cache.push_back((id, walk));
            Some(id)
        } else {
            None
        };
        Ok(OpValue::Search(DirectoryPage { paths, cursor, truncated }))
    }
}
