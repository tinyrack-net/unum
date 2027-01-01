//! Pairing QR generation. The link is a one-time credential; never log it.
mod activation;
pub(crate) mod cleanup;
mod controller;
mod identity;
mod local_keys;
mod pair;
pub(crate) mod peer;
mod protection;
pub(crate) mod push;
mod registration;
mod relay;
mod startup;
pub(crate) mod supervisor;
pub(crate) mod transport;

pub(crate) use controller::Controller;
pub(crate) use startup::startup_with_storage;

use crate::store::connect::delivery::DeliveryProtector;
use anyhow::{Result, anyhow, ensure};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use reqwest::Url;
use rustls::{
    ServerConfig,
    pki_types::{CertificateDer, PrivateKeyDer, pem::PemObject},
};
use sha2::{Digest, Sha256};
use std::{
    ffi::OsString,
    path::{Path, PathBuf},
    sync::Arc,
};
use unum_proto::connect::ConnectInvite;
use uuid::Uuid;

/// A validated manual or restored deployment identity. Never rotate implicitly.
#[derive(Clone)]
pub(crate) struct ServerIdentity {
    pub(crate) server_id: Uuid,
    pub(crate) fingerprint: String,
    /// TLS 1.3 server authentication only. Not proof of client identity for claim.
    tls: Arc<ServerConfig>,
    pub(crate) direct_url: Option<String>,
    relay_url: Option<String>,
    registration: Option<Arc<registration::Central>>,
    relay: Option<Arc<relay::Relay>>,
    protection: Option<Arc<DeliveryProtector>>,
}

impl std::fmt::Debug for ServerIdentity {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("ServerIdentity(<redacted>)")
    }
}

/// No listener, database scan or network activity when Connect or Push is disabled.
pub(crate) fn start_notifications(
    app: &crate::App,
    identity: &Arc<ServerIdentity>,
) -> Option<push::listener::Listener> {
    if !identity.post_pair_push_enabled() {
        return None;
    }
    let protector = identity.protection.clone()?;
    push::listener::start(&app.store, &app.conversations, identity.clone(), protector)
}

impl ServerIdentity {
    fn active_relay(&self) -> Option<&relay::Relay> {
        match &self.registration {
            Some(central) => central.active.get(),
            None => self.relay.as_deref(),
        }
    }

    pub(crate) fn push_only(&self) -> bool {
        self.registration.as_ref().is_some_and(|central| !central.features().remote_access_enabled)
    }

    fn mobile_enabled(&self) -> bool {
        self.registration.as_ref().map_or_else(
            || self.protection.is_some() && controller::push_supported(),
            |central| central.features().mobile_notifications_enabled,
        )
    }

    pub(crate) fn relay_origin(&self) -> Option<&str> {
        if self.push_only() {
            return None;
        }
        self.active_relay()?;
        self.relay_url.as_deref()
    }

    // Automatic deployments must not issue a push invitation without a
    // verified central binding and an independent push protection key.
    pub(crate) fn registration_allows_push(&self) -> bool {
        !self.push_only() && self.post_pair_push_enabled()
    }

    /// Do not advertise delivery just because the local key exists. Only a
    /// server built for a provider-enabled central deployment may opt in.
    pub(crate) fn post_pair_push_enabled(&self) -> bool {
        self.mobile_enabled() && self.active_relay().is_some() && self.delivery_protector().is_some()
    }

    pub(crate) fn delivery_protector(&self) -> Option<&DeliveryProtector> {
        self.protection.as_deref()
    }

    fn load(get: impl Fn(&str) -> Option<OsString>, vault_key: &Path) -> Result<Option<Self>> {
        let text = |name: &str| {
            get(name).map(|v| v.into_string().map_err(|_| anyhow!("invalid {name}"))).transpose()
        };
        match text("CORE_CONNECT_ENABLED")?.as_deref() {
            None | Some("false") => return Ok(None),
            Some("true") => (),
            _ => anyhow::bail!("CORE_CONNECT_ENABLED must be true or false"),
        }
        let server_id = text("CORE_CONNECT_SERVER_ID")?
            .and_then(|v| Uuid::parse_str(&v).ok())
            .filter(|id| id.get_version_num() == 4 && id.get_variant() == uuid::Variant::RFC4122)
            .ok_or_else(|| anyhow!("CORE_CONNECT_SERVER_ID requires a persistent UUIDv4"))?;
        let direct_url = text("CORE_CONNECT_DIRECT_URL")?;
        let relay_url = text("CORE_CONNECT_RELAY_URL")?;
        ensure!(
            (direct_url.is_some() || relay_url.is_some())
                && [direct_url.as_deref(), relay_url.as_deref()].into_iter().flatten().all(valid_origin),
            "Connect requires valid HTTPS origins"
        );
        let path = |name: &str| {
            get(name)
                .map(PathBuf::from)
                .and_then(|p| p.canonicalize().ok())
                .filter(|p| p.is_file())
                .ok_or_else(|| anyhow!("invalid {name}"))
        };
        let cert = path("CORE_CONNECT_CERT_FILE")?;
        let key = path("CORE_CONNECT_KEY_FILE")?;
        protection::distinct(&cert, [vault_key])?;
        protection::distinct(&key, [vault_key, cert.as_path()])?;
        let push_key = get("CORE_CONNECT_PUSH_KEY_FILE").map(PathBuf::from);
        let management = if relay_url.is_some() {
            Some(path("CORE_CONNECT_MANAGEMENT_TOKEN_FILE")?)
        } else if push_key.is_some() {
            get("CORE_CONNECT_MANAGEMENT_TOKEN_FILE").map(PathBuf::from)
        } else {
            None
        };
        let protection = push_key
            .as_deref()
            .map(|file| protection::load(file, vault_key, &cert, &key, management.as_deref()).map(Arc::new))
            .transpose()?;
        let relay = if let Some((origin, file)) = relay_url.as_ref().zip(management) {
            protection::distinct(&file, [vault_key, cert.as_path(), key.as_path()])?;
            Some(Arc::new(relay::Relay::load(origin, &file)?))
        } else {
            None
        };
        let invalid = |_| anyhow!("invalid Connect TLS identity");
        let chain = CertificateDer::pem_file_iter(cert)
            .map_err(invalid)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(invalid)?;
        let leaf = chain.first().ok_or_else(|| anyhow!("missing Connect certificate"))?;
        let fingerprint = URL_SAFE_NO_PAD.encode(Sha256::digest(leaf.as_ref()));
        let key = PrivateKeyDer::from_pem_file(key).map_err(invalid)?;
        // Explicit provider: other workspace users may also enable ring.
        let tls =
            ServerConfig::builder_with_provider(Arc::new(rustls::crypto::aws_lc_rs::default_provider()))
                .with_protocol_versions(&[&rustls::version::TLS13])?
                .with_no_client_auth()
                .with_single_cert(chain, key)
                .map_err(|_| anyhow!("invalid Connect certificate/key pair"))?;
        Ok(Some(Self {
            server_id,
            fingerprint,
            tls: Arc::new(tls),
            direct_url,
            relay_url,
            registration: None,
            relay,
            protection,
        }))
    }
}

pub(crate) fn valid_origin(value: &str) -> bool {
    let Ok(url) = Url::parse(value) else { return false };
    value.len() <= 270
        && url.scheme() == "https"
        && url.domain().is_none_or(|host| {
            host.len() <= 253
                && host.split('.').all(|label| {
                    (1..=63).contains(&label.len())
                        && !label.starts_with('-')
                        && !label.ends_with('-')
                        && label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
                })
        })
        && url.host().is_some()
        && url.port() != Some(0)
        && url.origin().ascii_serialization() == value.strip_suffix('/').unwrap_or(value)
}

pub(crate) fn invite_link(invite: &ConnectInvite, now: i64) -> Option<String> {
    if invite.v != 1
        || invite.expires_at <= now
        || !(invite.remote || invite.push)
        || (invite.remote && invite.relay_url.is_none())
        || (!invite.remote && invite.direct_url.is_none())
        || [invite.server_id, invite.invite_id]
            .iter()
            .any(|id| id.get_version_num() != 4 || id.get_variant() != uuid::Variant::RFC4122)
        || [&invite.secret, &invite.fingerprint]
            .iter()
            .any(|s| s.len() != 43 || !matches!(URL_SAFE_NO_PAD.decode(s), Ok(bytes) if bytes.len() == 32))
        || [invite.direct_url.as_deref(), invite.relay_url.as_deref()]
            .into_iter()
            .flatten()
            .any(|url| !valid_origin(url))
    {
        return None;
    }
    let payload = URL_SAFE_NO_PAD.encode(serde_json::to_vec(invite).ok()?);
    Some(format!("unum://connect/v1#{payload}"))
}

#[cfg(test)]
pub(crate) fn test_identity() -> Result<ServerIdentity> {
    test_identity_with_push(None)
}

#[cfg(test)]
fn test_identity_with_push(push: Option<&Path>) -> Result<ServerIdentity> {
    use base64::engine::general_purpose::STANDARD;
    let pem = |kind: &str, der: &[u8]| {
        format!("-----BEGIN {kind}-----\n{}\n-----END {kind}-----\n", STANDARD.encode(der))
    };
    let dir = tempfile::tempdir()?;
    let cert = dir.path().join("test-cert.pem");
    let key = dir.path().join("test-key.pem");
    let pair = rcgen::generate_simple_self_signed(vec!["connect.invalid".into()])?;
    let der = pair.cert.der().as_ref();
    std::fs::write(&cert, pem("CERTIFICATE", der))?;
    std::fs::write(&key, pem("PRIVATE KEY", &pair.signing_key.serialize_der()))?;
    let id = Uuid::new_v4();
    let get = |name: &str| -> Option<OsString> {
        Some(match name {
            "CORE_CONNECT_ENABLED" => "true".into(),
            "CORE_CONNECT_SERVER_ID" => id.to_string().into(),
            "CORE_CONNECT_DIRECT_URL" => "https://connect.invalid".into(),
            "CORE_CONNECT_CERT_FILE" => cert.clone().into_os_string(),
            "CORE_CONNECT_KEY_FILE" => key.clone().into_os_string(),
            "CORE_CONNECT_PUSH_KEY_FILE" => push?.as_os_str().to_owned(),
            _ => return None,
        })
    };
    let unused = dir.path().join("unused");
    let identity = ServerIdentity::load(get, &unused)?.unwrap();
    assert_eq!(identity.fingerprint, URL_SAFE_NO_PAD.encode(Sha256::digest(der)));
    assert_eq!(identity.server_id, id);
    assert_eq!(identity.delivery_protector().is_some(), push.is_some());
    assert!(ServerIdentity::load(get, &key).is_err());
    let other = rcgen::generate_simple_self_signed(vec!["other.invalid".into()])?;
    std::fs::write(&key, pem("PRIVATE KEY", &other.signing_key.serialize_der()))?;
    let error = ServerIdentity::load(get, &unused).unwrap_err();
    assert!(!format!("{identity:?} {error:?}").contains("test-key.pem"));
    Ok(identity)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn identity_is_explicit_and_pins_the_loaded_leaf() -> Result<()> {
        let disabled = ServerIdentity::load(
            |name| {
                assert_eq!(name, "CORE_CONNECT_ENABLED");
                None
            },
            Path::new("unused"),
        )?;
        assert!(disabled.is_none());
        assert!(
            ServerIdentity::load(
                |name| match name {
                    "CORE_CONNECT_ENABLED" => Some("true".into()),
                    "CORE_CONNECT_SERVER_ID" => Some(Uuid::nil().to_string().into()),
                    _ => panic!("unexpected credential access"),
                },
                Path::new("unused")
            )
            .is_err()
        );
        let identity = test_identity()?;
        rustls::ServerConnection::new(identity.tls.clone())?;
        Ok(())
    }

    #[test]
    fn optional_protection_is_loaded_only_on_opt_in() -> Result<()> {
        use std::io::Write;
        let dir = tempfile::tempdir()?;
        let push = dir.path().join("synthetic-push");
        let mut opts = std::fs::File::options();
        opts.create_new(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        opts.open(&push)?.write_all(&[9; 32])?;
        let identity = test_identity_with_push(Some(&push))?;
        assert!(identity.delivery_protector().is_some());
        assert_eq!(format!("{identity:?}"), "ServerIdentity(<redacted>)");
        Ok(())
    }

    #[test]
    fn pairing_origins_are_canonical_and_have_no_credentials() {
        assert!(valid_origin("https://connect.example:9443"));
        for origin in [
            "http://app.example",
            "https://user@app.example",
            "https://app.example/?x",
            "https://app.example/path",
            "https://app.example#",
            "https://app.example:0",
        ] {
            assert!(!valid_origin(origin));
        }
    }

    #[test]
    fn invite_secret_is_only_in_fragment() {
        let mut invite = ConnectInvite {
            server_name: None,
            v: 1,
            server_id: Uuid::new_v4(),
            invite_id: Uuid::new_v4(),
            secret: URL_SAFE_NO_PAD.encode(rand::random::<[u8; 32]>()),
            fingerprint: URL_SAFE_NO_PAD.encode(rand::random::<[u8; 32]>()),
            expires_at: 101,
            direct_url: None,
            relay_url: Some("https://connect.example".into()),
            remote: true,
            push: false,
        };
        let link = invite_link(&invite, 100).unwrap();
        let (prefix, encoded) = link.split_once('#').unwrap();
        assert_eq!(prefix, "unum://connect/v1");
        let parsed: ConnectInvite =
            serde_json::from_slice(&URL_SAFE_NO_PAD.decode(encoded).unwrap()).unwrap();
        assert!(parsed.secret == invite.secret);
        assert!(invite_link(&invite, 101).is_none());
        invite.relay_url = None;
        assert!(invite_link(&invite, 100).is_none());
    }
}
