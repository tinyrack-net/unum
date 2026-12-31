//! Device authentication only. Neither a valid certificate nor its fingerprint
//! approves an invite, creates a session, or grants any permissions.
use super::ServerIdentity;
use anyhow::{Result, ensure};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use rustls::{
    HandshakeKind, ProtocolVersion, RootCertStore, ServerConfig, ServerConnection, pki_types::CertificateDer,
    server::WebPkiClientVerifier,
};
use sha2::{Digest, Sha256};
use std::sync::Arc;

/// Only produced after a full handshake and an exact, single-leaf pin check.
pub(crate) struct VerifiedPeer(String);

impl VerifiedPeer {
    pub(crate) fn fingerprint(&self) -> &str {
        &self.0
    }
}

impl ServerIdentity {
    /// Pin one device for this handshake only. Prefer a pre-enrolled leaf.
    /// A candidate supplied during enrollment proves only possession of its
    /// key, never that it belongs to a trusted device or account.
    pub(crate) fn pairing_config(&self, expected: CertificateDer<'static>) -> Result<Arc<ServerConfig>> {
        let provider = self.tls.crypto_provider().clone();
        let mut roots = RootCertStore::empty();
        roots.add(expected)?;
        let verifier = WebPkiClientVerifier::builder_with_provider(Arc::new(roots), provider.clone())
            .clear_root_hint_subjects()
            .build()?;
        // Reuse only the server identity, not a session cache or ticket keys.
        let mut config = ServerConfig::builder_with_provider(provider)
            .with_protocol_versions(&[&rustls::version::TLS13])?
            .with_client_cert_verifier(verifier)
            .with_cert_resolver(self.tls.cert_resolver.clone());
        config.send_tls13_tickets = 0;
        Ok(Arc::new(config))
    }
}

/// Call immediately after successful TLS accept with the SAME expected DER
/// used for pairing_config, before reading or writing application data.
pub(crate) fn verify_completed(
    tls: &ServerConnection,
    expected: &CertificateDer<'_>,
) -> Result<VerifiedPeer> {
    ensure!(
        tls.protocol_version() == Some(ProtocolVersion::TLSv1_3)
            && !tls.is_handshaking()
            && matches!(
                tls.handshake_kind(),
                Some(HandshakeKind::Full | HandshakeKind::FullWithHelloRetryRequest)
            ),
        "expected a full TLS 1.3 pairing handshake"
    );
    // WebPKI validates client usage, validity and signature; rustls checks
    // CertificateVerify and Finished. A trust anchor alone also allows other
    // leaves it signed, so check the entire presented chain before exposing IO.
    let Some([leaf]) = tls.peer_certificates() else {
        anyhow::bail!("expected a single device certificate");
    };
    ensure!(leaf.as_ref() == expected.as_ref(), "unexpected device certificate");
    let peer = VerifiedPeer(URL_SAFE_NO_PAD.encode(Sha256::digest(leaf.as_ref())));
    Ok(peer)
}

#[cfg(test)]
mod tests {
    use super::*;
    use rcgen::{CertificateParams, KeyPair};
    use rustls::{
        ClientConfig, ClientConnection,
        pki_types::PrivatePkcs8KeyDer,
        sign::{CertifiedKey, SingleCertAndKey},
    };

    fn device(name: &str, key: &KeyPair) -> Result<CertificateDer<'static>> {
        Ok(CertificateParams::new(vec![name.to_owned()])?.self_signed(key)?.der().clone())
    }

    fn pair(
        registered: &CertificateDer<'static>,
        chain: Vec<CertificateDer<'static>>,
        signer: &KeyPair,
    ) -> Result<VerifiedPeer> {
        let server = rcgen::generate_simple_self_signed(vec!["connect.invalid".into()])?;
        let cert = server.cert.der().clone();
        let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
        let tls = ServerConfig::builder_with_provider(provider.clone())
            .with_protocol_versions(&[&rustls::version::TLS13])?
            .with_no_client_auth()
            .with_single_cert(
                vec![cert.clone()],
                PrivatePkcs8KeyDer::from(server.signing_key.serialize_der()).into(),
            )?;
        let identity = ServerIdentity {
            server_id: uuid::Uuid::new_v4(),
            fingerprint: URL_SAFE_NO_PAD.encode(Sha256::digest(cert.as_ref())),
            tls: Arc::new(tls),
            direct_url: None,
            relay_url: None,
            protection: None,
            relay: None,
            registration: None,
        };
        let mut roots = RootCertStore::empty();
        roots.add(cert)?;
        let client = ClientConfig::builder_with_provider(provider.clone())
            .with_protocol_versions(&[&rustls::version::TLS13])?
            .with_root_certificates(roots);
        let client = if chain.is_empty() {
            client.with_no_client_auth()
        } else {
            // Permit a deliberately mismatched test signer so the server must
            // actually reject CertificateVerify, not a local key-pair check.
            let key = provider
                .key_provider
                .load_private_key(PrivatePkcs8KeyDer::from(signer.serialize_der()).into())?;
            let resolver = SingleCertAndKey::from(CertifiedKey::new(chain, key));
            client.with_client_cert_resolver(Arc::new(resolver))
        };
        let mut app = ClientConnection::new(Arc::new(client), "connect.invalid".try_into()?)?;
        let mut hs = ServerConnection::new(identity.pairing_config(registered.clone())?)?;
        assert!(verify_completed(&hs, registered).is_err());
        while hs.is_handshaking() {
            let mut flight = Vec::new();
            while app.wants_write() {
                app.write_tls(&mut flight)?;
            }
            ensure!(!flight.is_empty(), "stalled handshake");
            let mut input = flight.as_slice();
            while !input.is_empty() {
                ensure!(hs.read_tls(&mut input)? > 0);
                hs.process_new_packets()?;
            }
            flight.clear();
            while hs.wants_write() {
                hs.write_tls(&mut flight)?;
            }
            let mut input = flight.as_slice();
            while !input.is_empty() {
                ensure!(app.read_tls(&mut input)? > 0);
                app.process_new_packets()?;
            }
        }
        let peer = verify_completed(&hs, registered)?;
        assert_eq!(hs.protocol_version(), Some(ProtocolVersion::TLSv1_3));
        let [leaf] = app.peer_certificates().unwrap() else { panic!("expected server leaf") };
        assert_eq!(URL_SAFE_NO_PAD.encode(Sha256::digest(leaf.as_ref())), identity.fingerprint);
        Ok(peer)
    }

    #[test]
    fn pairing_proves_possession_and_pins_both_leaves() -> Result<()> {
        let key = KeyPair::generate()?;
        let cert = device("app.invalid", &key)?;
        let peer = pair(&cert, vec![cert.clone()], &key)?;
        assert_eq!(peer.fingerprint(), URL_SAFE_NO_PAD.encode(Sha256::digest(cert.as_ref())));
        let other = KeyPair::generate()?;
        let err = pair(&cert, vec![cert.clone()], &other).err().expect("wrong signing key accepted");
        assert!(matches!(
            err.downcast_ref::<rustls::Error>(),
            Some(rustls::Error::InvalidCertificate(rustls::CertificateError::BadSignature))
        ));
        assert!(pair(&cert, vec![device("app.invalid", &other)?], &other).is_err());
        assert!(pair(&cert, vec![device("reissued.invalid", &key)?], &key).is_err());
        assert!(pair(&cert, vec![cert.clone(), cert.clone()], &key).is_err());
        assert!(pair(&cert, vec![], &key).is_err());
        Ok(())
    }

    #[test]
    fn even_the_registered_leaf_must_be_current() -> Result<()> {
        let key = KeyPair::generate()?;
        let mut params = CertificateParams::new(vec!["expired.invalid".into()])?;
        params.not_after = rcgen::date_time_ymd(2001, 1, 1);
        let cert = params.self_signed(&key)?.der().clone();
        assert!(pair(&cert, vec![cert.clone()], &key).is_err());
        Ok(())
    }
}
