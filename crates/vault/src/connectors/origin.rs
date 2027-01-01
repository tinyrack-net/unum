use anyhow::{Result, ensure};
use unum_proto::vault::SecretKind;

/// Exact scope for a TLS socket. No URL normalization, DNS resolution or default port.
pub fn tls_origin(host: &str, port: u16) -> Result<String> {
    ensure!(port != 0, "TLS requires a nonzero port");
    let host = host.to_ascii_lowercase();
    let last = host.rsplit('.').next().unwrap_or_default();
    ensure!(
        host.len() <= 253
            && host.split('.').all(|label| {
                (1..=63).contains(&label.len())
                    && !label.starts_with('-')
                    && !label.ends_with('-')
                    && label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
            })
            // Exclude IP literals, including short, octal and hexadecimal IPv4 forms.
            && !last.bytes().all(|b| b.is_ascii_digit())
            && !last.strip_prefix("0x").is_some_and(|s| s.bytes().all(|b| b.is_ascii_hexdigit())),
        "TLS requires an ASCII DNS hostname"
    );
    Ok(format!("tls://{host}:{port}"))
}

/// Registration only. Web consumers must keep using the web-only origin parser.
pub fn credential_origin(kind: SecretKind, raw: &str) -> Option<String> {
    if kind == SecretKind::BrowserState {
        return None;
    }
    let Some(authority) = raw.strip_prefix("tls://") else {
        let url = reqwest::Url::parse(raw.trim()).ok()?;
        if !url.username().is_empty() || url.password().is_some() {
            return None;
        }
        return crate::origin_of(url.as_str());
    };
    if !matches!(kind, SecretKind::Login | SecretKind::ApiToken) {
        return None;
    }
    let (host, port) = authority.split_once(':')?;
    if port.starts_with('0') || !port.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    tls_origin(host, port.parse().ok()?).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{App, BrowserVault, ProxyRequest, PutSecret, Sealer, Store, Vault};
    use axum::http::StatusCode;
    use unum_proto::browser::FillRequest;

    #[test]
    fn explicit_tls_only() {
        for kind in [SecretKind::Login, SecretKind::ApiToken] {
            let canonical = tls_origin("Mail.Example", 443).unwrap();
            assert_eq!(canonical, "tls://mail.example:443");
            assert_eq!(credential_origin(kind, "tls://Mail.Example:443"), Some(canonical));
            assert_eq!(
                credential_origin(kind, "https://Mail.Example:443/path").unwrap(),
                "https://mail.example"
            );
        }
        for kind in [SecretKind::OAuth, SecretKind::BrowserState] {
            assert!(credential_origin(kind, "tls://mail.example:443").is_none());
        }
        for raw in [
            "mail.example:443",
            "TLS://mail.example:443",
            "tls://mail.example",
            "tls://:443",
            "tls://mail.example:0",
            "tls://mail.example:65536",
            "tls://mail.example:+1",
            "tls://mail.example:0443",
            "tls://mail.example:443/",
            "tls://mail.example:443#",
            "tls://mail.example:443?",
            "tls://user@mail.example:443",
            "tls://mail.example.:443",
            "tls://mail..example:443",
            "tls://mail.-example:443",
            "tls://mail_.example:443",
            "tls://127.0.0.1:443",
            "tls://127.1:443",
            "tls://0x7f000001:443",
            "tls://[::1]:443",
            "tls://m%61il.example:443",
            "tls://mail.example:443\n",
            "https://user@mail.example",
        ] {
            assert!(credential_origin(SecretKind::Login, raw).is_none(), "{raw:?}");
        }
        assert!(tls_origin("mail.example", 0).is_err());
        assert!(tls_origin(&"a".repeat(64), 1).is_err());
        assert!(tls_origin("mail.example", 65535).is_ok());
    }

    #[tokio::test]
    async fn tls_registration_never_authorizes_browser_or_proxy() -> Result<()> {
        let vault = Vault(
            App {
                store: Store::connect(&unum_test_db::fresh().await?, Sealer::new([3; 32])).await?,
                http: Default::default(),
                llm: Default::default(),
                flows: Default::default(),
                providers: Default::default(),
                refreshing: Default::default(),
                profiles: Default::default(),
            }
            .into(),
        );
        let browser = BrowserVault(vault.0.clone(), None);
        let mut req = PutSecret {
            origins: vec!["tls://Mail.Example:443".into()],
            kind: SecretKind::Login,
            name: "Mail".into(),

            fields: [("username".into(), "fixture".into())].into(),
        };
        let info = vault.create(&req).await?;
        assert_eq!(info.origins, ["tls://mail.example:443"]);
        let secret = info.id;
        for (target, status) in [
            ("https://mail.example:443", StatusCode::FORBIDDEN),
            (info.origins[0].as_str(), StatusCode::BAD_REQUEST),
        ] {
            let fill = FillRequest { secret, origin: target.into() };
            assert_eq!(browser.fill(fill).await.err().unwrap().0, status);
            let proxy = ProxyRequest {
                secret,
                method: "GET".into(),
                url: target.into(),
                headers: Default::default(),
                secret_headers: Default::default(),
                body: None,
            };
            assert_eq!(vault.proxy_client().proxy(&proxy).await.unwrap_err().0, status);
        }
        req.kind = SecretKind::ApiToken;
        req.fields = [("token".into(), "fixture".into())].into();
        assert_eq!(vault.replace(secret, &req).await?.origins, info.origins);
        req.kind = SecretKind::OAuth;
        assert_eq!(vault.replace(secret, &req).await.unwrap_err().0, StatusCode::BAD_REQUEST);
        assert_eq!(vault.info(secret).await?.kind, SecretKind::ApiToken);
        Ok(())
    }
}
