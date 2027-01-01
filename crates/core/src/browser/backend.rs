//! Launch-time policy only: never accept a host path from a client or a model.
use super::*;
#[derive(Clone, Copy, Debug, clap::ValueEnum)]
pub(crate) enum Mode {
    Disabled,
    Cdp,
}

#[derive(Debug, PartialEq)]
pub(super) enum Backend {
    Cdp(String),
}

fn select(mode: Option<Mode>, cdp: Option<String>) -> Result<Option<Backend>> {
    let url = cdp.filter(|url| !url.is_empty());
    match mode {
        Some(Mode::Disabled) => Ok(None),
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
        url: Option<String>,
        vault: ::vault::BrowserVault,
        idle: Duration,
    ) -> Self {
        let backend = select(mode, url).unwrap_or_else(|error| {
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
    fn only_explicit_server_endpoints_are_used() -> Result<()> {
        use clap::ValueEnum;
        let url = Some("http://browser:9222".to_owned());
        assert_eq!(select(None, None)?, None);
        assert_eq!(select(None, url.clone())?, url.clone().map(Backend::Cdp));
        assert_eq!(select(Some(Mode::Disabled), url)?, None);
        assert!(select(Some(Mode::Cdp), None).is_err());
        assert!(Mode::from_str("embedded", false).is_err());
        Ok(())
    }
}
