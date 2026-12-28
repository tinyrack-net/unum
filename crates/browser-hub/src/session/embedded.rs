//! One operator-selected host per context. Only its private standard streams
//! carry CDP. The reaper outlives cancelled opens, requests and session drops.
use anyhow::{Context, Result, ensure};
use cdp::{BrowserContext, Cdp};
use std::{path::Path, process::Stdio, time::Duration};
use tokio::{process::Command, task::JoinHandle, time::timeout};
use tracing::warn;

const EXIT_GRACE: Duration = Duration::from_secs(5);

pub(super) fn spawn(
    executable: &Path,
    offline: bool,
) -> Result<(BrowserContext, Cdp, JoinHandle<()>, Channels)> {
    ensure!(executable.is_absolute(), "the embedded browser needs an absolute executable path");
    let mut builder = tempfile::Builder::new();
    builder.prefix("unum-cef-");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        builder.permissions(std::fs::Permissions::from_mode(0o700));
    }
    let tmp = std::path::absolute(std::env::temp_dir())?;
    // Chromium creates AF_UNIX singleton sockets below TMPDIR (108-byte limit).
    #[cfg(target_os = "linux")]
    let tmp = if tmp.as_os_str().len() > 32 { std::path::PathBuf::from("/tmp") } else { tmp };
    let home = builder.tempdir_in(tmp)?;
    let profile = home.path().join("profile");
    std::fs::create_dir(&profile)?;
    let mut host = Command::new(executable);
    host.env_clear()
        .current_dir(home.path())
        .env("HOME", home.path())
        .env("UNUM_CEF_PROFILE", profile)
        .env("TMPDIR", home.path());
    if offline {
        host.env("UNUM_CEF_OFFLINE", "1");
    }
    #[cfg(unix)]
    {
        host.env("PATH", "/usr/bin:/bin").env("LANG", "C.UTF-8").env("XDG_RUNTIME_DIR", home.path());
        for key in ["DISPLAY", "XAUTHORITY"] {
            if let Some(value) = std::env::var_os(key) {
                host.env(key, value);
            }
        }
    }
    #[cfg(windows)]
    {
        host.arg("--module=unum_browser").creation_flags(0x08000000); // CREATE_NO_WINDOW
        for key in ["SystemRoot", "WINDIR"] {
            if let Some(value) = std::env::var_os(key) {
                host.env(key, value);
            }
        }
        for key in ["USERPROFILE", "TEMP", "TMP", "APPDATA", "LOCALAPPDATA"] {
            host.env(key, home.path());
        }
    }
    let mut child = host
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .context("start embedded browser")?;
    let io = tokio::io::join(child.stdout.take().unwrap(), child.stdin.take().unwrap());
    let (io, channels) = multiplex(io);
    let (context, page) = BrowserContext::open_page_pipe(io);
    let monitor = page.clone();
    let reaper = tokio::spawn(async move {
        let status = tokio::select! {
            result = child.wait() => result,
            _ = monitor.closed() => match timeout(EXIT_GRACE, child.wait()).await {
                Ok(result) => result,
                Err(_) => {
                    warn!("embedded browser did not exit after EOF; killing it");
                    let _ = child.start_kill();
                    child.wait().await
                }
            }
        };
        match status {
            Ok(s) if !s.success() => warn!(%s, "embedded browser exited abnormally"),
            Err(e) => warn!(%e, "could not reap embedded browser"),
            _ => (),
        }
        if let Err(e) = home.close() {
            warn!(%e, "could not remove embedded browser profile");
        }
    });
    Ok((context, page, reaper, channels))
}

// Keep CDP's page-only parser (including child-session checks) on each channel.
// Channel zero is the private control page. Its EOF tears down the whole host.
use std::{
    collections::HashMap,
    sync::atomic::{AtomicU64, Ordering},
};
use tokio::{
    io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader, DuplexStream},
    sync::{mpsc, oneshot},
};

enum ChannelCommand {
    Open(u64, DuplexStream, oneshot::Sender<()>),
    Data(u64, Vec<u8>),
    Close(u64),
}

pub(super) struct Channels {
    tx: mpsc::Sender<ChannelCommand>,
    next: AtomicU64,
}
impl Channels {
    pub(super) async fn page(&self) -> Result<(BrowserContext, Cdp)> {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        let (client, host) = tokio::io::duplex(65536);
        let (ready, wait) = oneshot::channel();
        self.tx.send(ChannelCommand::Open(id, host, ready)).await.context("embedded host closed")?;
        timeout(Duration::from_secs(30), wait).await?.context("embedded tab failed")?;
        Ok(BrowserContext::open_page_pipe(client))
    }
}

const LIMIT: u64 = 64 * 1024 * 1024;
async fn frame(read: &mut (impl tokio::io::AsyncBufRead + Unpin)) -> Result<Vec<u8>> {
    let mut data = vec![];
    read.take(LIMIT).read_until(0, &mut data).await?;
    ensure!(data.last() == Some(&0), "invalid embedded frame");
    Ok(data)
}
struct Route {
    write: tokio::io::WriteHalf<DuplexStream>,
    ready: Option<oneshot::Sender<()>>,
    task: tokio::task::AbortHandle,
}
impl Drop for Route {
    fn drop(&mut self) {
        self.task.abort();
    }
}
fn route(
    id: u64,
    stream: DuplexStream,
    tx: mpsc::Sender<ChannelCommand>,
    ready: Option<oneshot::Sender<()>>,
) -> Route {
    let (read, write) = tokio::io::split(stream);
    let task = tokio::spawn(async move {
        let mut read = BufReader::new(read);
        while let Ok(data) = frame(&mut read).await {
            if tx.send(ChannelCommand::Data(id, data)).await.is_err() {
                return;
            }
        }
        let _ = tx.send(ChannelCommand::Close(id)).await;
    });
    Route { write, ready, task: task.abort_handle() }
}
fn parse_channel(buf: &[u8]) -> Option<(u64, &[u8])> {
    if !buf.starts_with(b"@") {
        return Some((0, buf));
    }
    let pos = buf.iter().position(|b| *b == b':')?;
    let id = std::str::from_utf8(&buf[1..pos]).ok()?.parse::<u64>().ok()?;
    (id != 0).then_some((id, &buf[pos + 1..]))
}

fn multiplex(io: impl AsyncRead + AsyncWrite + Unpin + Send + 'static) -> (DuplexStream, Channels) {
    let (client, root) = tokio::io::duplex(65536);
    let (tx, mut rx) = mpsc::channel(64);
    let channels = Channels { tx: tx.clone(), next: AtomicU64::new(1) };
    let (read, mut write) = tokio::io::split(io);
    tokio::spawn(async move {
        let mut routes = HashMap::from([(0, route(0, root, tx.clone(), None))]);
        let mut read = BufReader::new(read);
        // read_until is cancellation-safe when its buffer survives select!.
        let mut buf = vec![];
        loop {
            let mut limited = (&mut read).take(LIMIT - buf.len() as u64);
            tokio::select! {
                result = limited.read_until(0, &mut buf) => {
                    if !matches!(result, Ok(n) if n > 0) || buf.last() != Some(&0) { break; }
                    let Some((id, data)) = parse_channel(&buf) else { break };
                    if let Some(channel) = routes.get_mut(&id) {
                        match data {
                            b"ready\0" => if let Some(done) = channel.ready.take() { let _ = done.send(()); },
                            b"closed\0" => { routes.remove(&id); },
                            _ => { let _ = channel.write.write_all(data).await; }
                        }
                    }
                    buf.clear();
                }
                command = rx.recv() => {
                    let (id, data) = match command {
                        Some(ChannelCommand::Open(id, stream, ready)) => {
                            routes.insert(id, route(id, stream, tx.clone(), Some(ready)));
                            (id, b"open\0".to_vec())
                        }
                        Some(ChannelCommand::Data(id, data)) if routes.contains_key(&id) => (id, data),
                        Some(ChannelCommand::Data(..)) => continue,
                        Some(ChannelCommand::Close(0)) | None => break,
                        Some(ChannelCommand::Close(id)) => {
                            if routes.remove(&id).is_none() { continue; }
                            (id, b"close\0".to_vec())
                        }
                    };
                    if id != 0 && write.write_all(format!("@{id}:").as_bytes()).await.is_err() { break; }
                    if write.write_all(&data).await.is_err() { break; }
                }
            }
        }
    });
    (client, channels)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Services, Session};
    use serde_json::json;
    use std::{path::PathBuf, sync::Arc};

    #[tokio::test]
    async fn saved_state_belongs_to_the_site() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let (_, vault) = vault::Vault::open(dir.path().into(), None, None).await?;
        let vault = vault.profile(uuid::Uuid::from_u128(1));
        let chrome = Services::new("http://browser:9222".into(), vault.clone());
        let cef = Services::embedded(PathBuf::from("unused"), vault.clone());
        let other = Services::new("http://other:9222".into(), vault.clone());
        let state =
            unum_proto::browser::BrowserState { cookies: vec![json!({"name":"test"})], ..Default::default() };
        chrome.save_state("example.org", &state).await?;
        for s in [cef, other] {
            assert_eq!(s.state("example.org").await?.cookies, state.cookies);
            assert!(s.state("example.net").await?.cookies.is_empty());
        }
        vault.reset().await?;
        assert!(chrome.state("example.org").await?.cookies.is_empty());
        assert!(spawn(Path::new("relative"), false).is_err());
        Ok(())
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn isolated_hosts_close_discard_and_crash() -> Result<()> {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir()?;
        let (_, vault) = vault::Vault::open(dir.path().into(), None, None).await?;
        let vault = vault.profile(uuid::Uuid::from_u128(1));
        let host = dir.path().join("fake");
        std::fs::write(
            &host,
            r#"#!/usr/bin/python3 -I
import json, os, sys
home = os.environ['HOME']
profile = os.environ['UNUM_CEF_PROFILE']
assert os.path.isabs(home) and os.path.dirname(profile) == home and not os.listdir(profile)
assert not set(os.environ).difference({'HOME','UNUM_CEF_PROFILE','TMPDIR','PATH','LANG','XDG_RUNTIME_DIR','DISPLAY','XAUTHORITY','LC_CTYPE'})
while True:
    data = bytearray()
    while (b := sys.stdin.buffer.read(1)) != b'\0':
        if not b: sys.exit(0)
        data.extend(b)
    prefix = b''
    if data.startswith(b'@'):
        prefix, _, data = data.partition(b':')
        prefix += b':'
        if data in (b'open',b'close'):
            sys.stdout.buffer.write(prefix+(b'ready' if data==b'open' else b'closed')+b'\0')
            sys.stdout.buffer.flush()
            continue
    cmd = json.loads(data)
    assert 'sessionId' not in cmd and not cmd['method'].startswith('Target.')
    if cmd['method'] == 'Crash': sys.exit(1)
    result = {'home':home}
    if cmd['method'] == 'Page.getFrameTree':
        result = {'frameTree':{'frame':{'id':'page'}}}
    if cmd['method'] in ('Storage.getCookies','Network.getAllCookies'):
        assert cmd['params'] == {}
        result = {'cookies':[]}
    sys.stdout.buffer.write(prefix+json.dumps({'id':cmd['id'], 'result':result}).encode()+b'\0')
    sys.stdout.buffer.flush()
"#,
        )?;
        std::fs::set_permissions(&host, std::fs::Permissions::from_mode(0o700))?;
        let services = Arc::new(Services::embedded(host, vault));
        let open = || async {
            let s = Session::open(services.clone()).await?;
            let value = s.shared.cdp.call("Home", json!({})).await?;
            Ok::<_, anyhow::Error>((s, PathBuf::from(value["home"].as_str().unwrap())))
        };
        let (a, first) = open().await?;
        let (b, second) = open().await?;
        assert_ne!(first, second);
        let sibling = a.sibling().await?;
        a.close().await;
        assert!(a.disconnected() && first.exists() && second.exists());
        let reply = sibling.shared.cdp.call("Home", json!({})).await?;
        assert_eq!(reply["home"], first.to_str().unwrap());
        sibling.close().await;
        assert!(!first.exists() && second.exists());
        assert!(timeout(Duration::from_secs(2), b.shared.cdp.call("Crash", json!({}))).await?.is_err());
        b.discard().await;
        assert!(b.disconnected() && !second.exists());
        Ok(())
    }

    #[tokio::test]
    #[ignore = "requires a packaged native host and a display"]
    async fn packaged_host() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let (_, vault) = vault::Vault::open(dir.path().into(), None, None).await?;
        let vault = vault.profile(uuid::Uuid::from_u128(1));
        let exe = std::env::var_os("UNUM_TEST_BROWSER_HOST").context("test executable")?;
        let s = Session::open(Arc::new(Services::embedded(exe.into(), vault))).await?;
        assert!(s.shared.profile.context.cookies().await?["cookies"].as_array().unwrap().is_empty());
        assert_eq!(s.shared.cdp.eval("location.href").await?, "about:blank");
        let cookie = super::super::cookie_param(
            &json!({"domain":"example.org", "name":"fixture", "value":"only-here", "path":"/", "secure":true}),
        );
        s.shared.cdp.call("Network.setCookies", json!({"cookies":[cookie]})).await?;
        let cookies = s.shared.profile.context.cookies().await?;
        assert_eq!(cookies["cookies"][0]["domain"], "example.org");
        let sibling =
            s.shared.cdp.call("Network.getCookies", json!({"urls":["https://other.example.org/"]})).await?;
        assert_eq!(sibling["cookies"], json!([]));
        s.close().await;
        assert!(s.disconnected());
        Ok(())
    }
}
