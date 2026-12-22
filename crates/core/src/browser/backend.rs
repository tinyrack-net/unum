//! Launch-time policy only: never accept a host path from a client or a model.
use super::*;
use std::path::{Path, PathBuf};

#[derive(Clone, Copy, Debug, clap::ValueEnum)]
pub(crate) enum Mode {
    Disabled,
    Embedded,
    Cdp,
}

#[derive(Debug, PartialEq)]
pub(super) enum Backend {
    Embedded(PathBuf),
    Cdp(String),
}

fn host_path(server: &Path) -> Result<PathBuf> {
    let dir = server.parent().context("missing server directory")?;
    if cfg!(target_os = "macos") {
        return Ok(dir
            .parent()
            .context("missing application bundle")?
            .join("Helpers/Unum Browser.app/Contents/MacOS/Unum Browser"));
    }
    Ok(dir.join("browser").join(if cfg!(windows) { "bootstrap.exe" } else { "unum-browser" }))
}

fn bundled(server: &Path) -> Result<PathBuf> {
    let host = host_path(server)?;
    #[cfg(windows)]
    anyhow::ensure!(host.with_file_name("unum_browser.dll").is_file(), "missing CEF module");
    anyhow::ensure!(host.is_file(), "missing bundled browser");
    Ok(host)
}

fn select(
    mode: Option<Mode>,
    desktop: bool,
    cdp: Option<String>,
    server: impl FnOnce() -> Result<PathBuf>,
) -> Result<Option<Backend>> {
    let url = cdp.filter(|url| !url.is_empty());
    match mode {
        Some(Mode::Disabled) => Ok(None),
        Some(Mode::Embedded) => {
            anyhow::ensure!(desktop, "embedded browser requires desktop hosting");
            Ok(Some(Backend::Embedded(bundled(&server()?)?)))
        }
        None if url.is_none() => Ok(None),
        None | Some(Mode::Cdp) => {
            let raw = url.context("missing BROWSER_CDP_URL")?;
            anyhow::ensure!(
                browser_hub::valid_endpoint(&raw),
                "expected a private CDP HTTP origin with port"
            );
            Ok(Some(Backend::Cdp(raw)))
        }
    }
}

impl Browsers {
    pub(crate) fn from_config(
        mode: Option<Mode>,
        desktop: bool,
        url: Option<String>,
        vault: ::vault::BrowserVault,
        idle: Duration,
    ) -> Self {
        let backend = select(mode, desktop, url, || Ok(std::env::current_exe()?)).unwrap_or_else(|error| {
            tracing::warn!(%error, "browser unavailable; no alternative backend will be used");
            None
        });
        Self::new(backend, vault, idle)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn legacy_and_explicit_modes_do_not_cross_trust_boundaries() -> Result<()> {
        let url = Some("http://browser:9222".to_owned());
        let no_path = || panic!("must not discover a local browser");
        assert_eq!(select(None, true, None, no_path)?, None);
        assert_eq!(select(None, false, url.clone(), no_path)?, url.clone().map(Backend::Cdp));
        assert_eq!(select(Some(Mode::Disabled), true, url.clone(), no_path)?, None);
        assert!(select(Some(Mode::Cdp), true, None, no_path).is_err());
        assert!(select(Some(Mode::Embedded), false, url.clone(), no_path).is_err());
        let dir = tempfile::tempdir()?;
        let server = || Ok(dir.path().join("MacOS/unum-server"));
        assert!(select(Some(Mode::Embedded), true, url.clone(), server).is_err());
        let host = host_path(&server()?)?;
        let root = host.parent().unwrap();
        std::fs::create_dir_all(root)?;
        std::fs::write(&host, [])?;
        #[cfg(windows)]
        std::fs::write(root.join("unum_browser.dll"), [])?;
        assert_eq!(select(Some(Mode::Embedded), true, url, server)?, Some(Backend::Embedded(host)));
        Ok(())
    }
}
