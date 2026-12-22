//! One operator-selected host per session. Only its private standard streams
//! carry CDP. The reaper outlives cancelled opens, requests and session drops.
use anyhow::{Context, Result, ensure};
use cdp::{BrowserContext, Cdp};
use std::{path::Path, process::Stdio, time::Duration};
use tokio::{process::Command, task::JoinHandle, time::timeout};
use tracing::warn;

const EXIT_GRACE: Duration = Duration::from_secs(5);

pub(super) fn spawn(executable: &Path, offline: bool) -> Result<(BrowserContext, Cdp, JoinHandle<()>)> {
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
    Ok((context, page, reaper))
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
    cmd = json.loads(data)
    assert 'sessionId' not in cmd and not cmd['method'].startswith('Target.')
    if cmd['method'] == 'Crash': sys.exit(1)
    result = {'home':home}
    if cmd['method'] in ('Storage.getCookies','Network.getAllCookies'):
        assert cmd['params'] == {}
        result = {'cookies':[]}
    sys.stdout.buffer.write(json.dumps({'id':cmd['id'], 'result':result}).encode()+b'\0')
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
        a.close().await;
        assert!(a.disconnected() && !first.exists() && second.exists());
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
        let exe = std::env::var_os("UNUM_TEST_BROWSER_HOST").context("test executable")?;
        let s = Session::open(Arc::new(Services::embedded(exe.into(), vault))).await?;
        assert!(s.shared.context.cookies().await?["cookies"].as_array().unwrap().is_empty());
        assert_eq!(s.shared.cdp.eval("location.href").await?, "about:blank");
        let cookie = super::super::cookie_param(
            &json!({"domain":"example.org", "name":"fixture", "value":"only-here", "path":"/", "secure":true}),
        );
        s.shared.cdp.call("Network.setCookies", json!({"cookies":[cookie]})).await?;
        let cookies = s.shared.context.cookies().await?;
        assert_eq!(cookies["cookies"][0]["domain"], "example.org");
        let sibling =
            s.shared.cdp.call("Network.getCookies", json!({"urls":["https://other.example.org/"]})).await?;
        assert_eq!(sibling["cookies"], json!([]));
        s.close().await;
        assert!(s.disconnected());
        Ok(())
    }
}
