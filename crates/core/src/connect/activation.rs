//! First protected application frame on a fresh Connect session stream.
//! Not reachable from pairing or HTTP. Close the stream on any error.

use super::{ServerIdentity, peer::VerifiedPeer};
use crate::store::Session;
use std::sync::Arc;

mod control;
mod me;
mod mux;
mod read;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use sha2::{Digest, Sha256};
use std::time::Duration;
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite},
    sync::watch,
    time::timeout,
};
use tokio_rustls::server::TlsStream;
use unum_proto::connect::{CONNECT_ACTIVATION_BYTES, CONNECT_ACTIVATION_PREFIX};
use uuid::Uuid;

/// Selected by the server transport, never by a frame or a request header.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Path {
    Direct,
    Relay,
}

#[derive(Debug, PartialEq, Eq)]
pub(super) enum Failure {
    Transport,
    Denied,
    Unavailable,
}

/// Neither serializable nor cloneable. No bearer survives activation here.
pub(super) struct Active {
    root: Arc<crate::App>,
    scope: Arc<crate::UserScope>,
    session: Session,
    fingerprint: String,
    path: Path,
    changes: watch::Receiver<()>,
    account_changes: watch::Receiver<bool>,
}

impl Active {
    pub(super) fn ids(&self) -> (Uuid, Uuid) {
        (self.scope.owner, self.session.id)
    }

    // connect_device joins the live session and active account in the resolved owner scope.
    async fn permitted(&self) -> Result<bool, Failure> {
        if self.scope.owner != self.session.owner
            || !self.scope.is_active()
            || self.account_changes.has_changed().map_err(|_| Failure::Unavailable)?
        {
            return Ok(false);
        }
        self.scope
            .store
            .connect_device(self.session.id, &self.fingerprint)
            .await
            .map(|device| device.is_some_and(|d| self.path == Path::Direct || d.remote))
            .map_err(|_| Failure::Unavailable)
    }

    /// Race against the entire session. Stop on either outcome; only Ok means
    /// confirmed revocation. Recheck on entry even if a previous wait was cancelled.
    pub(super) async fn revoked(&self) -> Result<(), Failure> {
        let mut changes = self.changes.clone();
        loop {
            changes.borrow_and_update();
            if !self.permitted().await? {
                return Ok(());
            }
            // Like api::guarded, end the lease on any owner lifecycle transition.
            // Never consume that transition on the original receiver.
            let mut account = self.account_changes.clone();
            tokio::select! {
                changed = account.changed() => return changed.map_err(|_| Failure::Unavailable),
                changed = changes.changed() => changed.map_err(|_| Failure::Unavailable)?,
            }
        }
    }
}

/// A one-shot account probe. Never forward a client request or the account body.
async fn probe(active: &Active) -> Result<(), Failure> {
    use axum::http::StatusCode;
    let lookup = async {
        match active.get_me().await.status() {
            StatusCode::OK if active.permitted().await? => Ok(()),
            StatusCode::OK | StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN | StatusCode::NOT_FOUND => {
                Err(Failure::Denied)
            }
            _ => Err(Failure::Unavailable),
        }
    };
    tokio::select! {
        biased;
        ended = active.revoked() => {
            ended?;
            Err(Failure::Denied)
        }
        result = lookup => result,
    }
}

/// Assigned by the outbound dispatcher, never by the peer or by an HTTP header.
#[derive(Clone, Copy, Eq, PartialEq)]
pub(super) struct BoundRelay {
    pub(super) owner: Uuid,
    pub(super) session: Uuid,
    pub(super) device: Uuid,
}

impl BoundRelay {
    async fn check(&self, active: &Active, server: Uuid) -> Result<(), Failure> {
        if active.path != Path::Relay || active.ids() != (self.owner, self.session) {
            return Err(Failure::Denied);
        }
        let registered = active
            .scope
            .store
            .connect_remote_active(server, self.session, self.device)
            .await
            .map_err(|_| Failure::Unavailable)?;
        if !registered {
            return Err(Failure::Denied);
        }
        Ok(())
    }
}

pub(super) async fn serve<S: AsyncRead + AsyncWrite + Unpin>(
    mut tls: TlsStream<S>,
    peer: VerifiedPeer,
    identity: &ServerIdentity,
    root: &Arc<crate::App>,
    expected: Option<BoundRelay>,
) -> anyhow::Result<()> {
    use tokio::io::AsyncWriteExt;
    use unum_proto::connect::{
        CONNECT_ACTIVATION_OK, CONNECT_ACTIVATION_REJECTED, CONNECT_ACTIVATION_UNAVAILABLE,
    };
    let result = async {
        let path = if expected.is_some() { Path::Relay } else { Path::Direct };
        let active = activate(&mut tls, peer, identity, root, path).await?;
        if let Some(binding) = expected {
            binding.check(&active, identity.server_id).await?;
        }
        probe(&active).await?;
        Ok::<_, Failure>(active)
    };
    let (reply, live) = match timeout(Duration::from_secs(20), result).await {
        Ok(Ok(active)) => (CONNECT_ACTIVATION_OK, Some(active)),
        Ok(Err(Failure::Denied)) => (CONNECT_ACTIVATION_REJECTED, None),
        Ok(Err(Failure::Transport)) => return Ok(()),
        Ok(Err(Failure::Unavailable)) | Err(_) => (CONNECT_ACTIVATION_UNAVAILABLE, None),
    };
    timeout(Duration::from_secs(5), async {
        tls.write_all(reply).await?;
        tls.flush().await
    })
    .await??;
    if let Some(active) = live {
        // Drop every unfinished read as soon as the verified binding stops being valid.
        tokio::select! {
            biased;
            _ = active.revoked() => (),
            _ = mux::serve(&active, identity, &mut tls) => (),
        }
    }
    timeout(Duration::from_secs(5), tls.shutdown()).await??;
    Ok(())
}

struct Frame([u8; CONNECT_ACTIVATION_BYTES]);

impl Drop for Frame {
    fn drop(&mut self) {
        self.0.fill(0);
    }
}

/// The caller supplies the proof from verify_completed on this exact stream.
/// Read exactly one frame, leaving any following bytes inside TLS. No reply.
pub(super) async fn activate<S: AsyncRead + AsyncWrite + Unpin>(
    tls: &mut TlsStream<S>,
    peer: VerifiedPeer,
    identity: &ServerIdentity,
    root: &Arc<crate::App>,
    path: Path,
) -> Result<Active, Failure> {
    let Some([leaf]) = tls.get_ref().1.peer_certificates() else {
        return Err(Failure::Denied);
    };
    if URL_SAFE_NO_PAD.encode(Sha256::digest(leaf.as_ref())) != peer.fingerprint() {
        return Err(Failure::Denied);
    }
    let mut frame = Frame([0; CONNECT_ACTIVATION_BYTES]);
    timeout(Duration::from_secs(10), tls.read_exact(&mut frame.0))
        .await
        .map_err(|_| Failure::Transport)?
        .map_err(|_| Failure::Transport)?;
    let bytes = &frame.0;
    if &bytes[..4] != CONNECT_ACTIVATION_PREFIX || &bytes[4..20] != identity.server_id.as_bytes() {
        return Err(Failure::Denied);
    }
    let token = &bytes[52..];
    if !token.iter().all(|b| b.is_ascii_digit() || matches!(*b, b'a'..=b'f')) {
        return Err(Failure::Denied);
    }
    let token = std::str::from_utf8(token).map_err(|_| Failure::Denied)?;
    let session =
        root.store.resolve(token).await.map_err(|_| Failure::Unavailable)?.ok_or(Failure::Denied)?;
    if &bytes[20..36] != session.owner.as_bytes() || &bytes[36..52] != session.id.as_bytes() {
        return Err(Failure::Denied);
    }
    drop(frame);
    // Retain the owner's lease and subscribe before the authoritative live-device check.
    let scope = crate::api::authenticated_scope(root, &session).map_err(|_| Failure::Denied)?;
    let changes = scope.store.revocations.subscribe();
    let active = Active {
        root: root.clone(),
        account_changes: scope.active.subscribe(),
        scope,
        session,
        fingerprint: peer.fingerprint().to_owned(),
        path,
        changes,
    };
    if !active.permitted().await? {
        return Err(Failure::Denied);
    }
    Ok(active)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{connect::peer, store::Store, test_app::TestApp};
    use rustls::{ClientConfig, RootCertStore, ServerConfig, pki_types::PrivatePkcs8KeyDer};
    use tokio::io::{AsyncWriteExt, duplex};
    use tokio_rustls::{TlsAcceptor, TlsConnector};

    include!("activation/relay_contract.rs");
    include!("activation/flutter_attachment.rs");
    include!("activation/android_peer.rs");

    struct Fixture {
        root: Arc<crate::App>,
        owner: Store,
        identity: ServerIdentity,
        client: Arc<ClientConfig>,
        leaf: rustls::pki_types::CertificateDer<'static>,
        id: Uuid,
        frame: Frame,
        _app: TestApp,
    }

    impl Fixture {
        async fn new() -> anyhow::Result<Self> {
            let app = TestApp::on_disk(None).await?;
            let root = app.root.clone();
            let account = Uuid::new_v4();
            sqlx::query(
                "INSERT INTO accounts(id,email,display_name,role,status)
                 VALUES ($1,'activation@example.invalid','Test','user','active')",
            )
            .bind(account.to_string())
            .execute(&root.store.db.pool)
            .await?;
            let owner = root.store.scoped(account);
            let (session, token) = owner.create_session("phone", None).await?;
            let server = rcgen::generate_simple_self_signed(vec!["connect.invalid".into()])?;
            let device = rcgen::generate_simple_self_signed(vec!["device.invalid".into()])?;
            let cert = server.cert.der().clone();
            let leaf = device.cert.der().clone();
            let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
            let tls = ServerConfig::builder_with_provider(provider.clone())
                .with_protocol_versions(&[&rustls::version::TLS13])?
                .with_no_client_auth()
                .with_single_cert(
                    vec![cert.clone()],
                    PrivatePkcs8KeyDer::from(server.signing_key.serialize_der()).into(),
                )?;
            let identity = ServerIdentity {
                server_id: Uuid::new_v4(),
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
            let client = ClientConfig::builder_with_provider(provider)
                .with_protocol_versions(&[&rustls::version::TLS13])?
                .with_root_certificates(roots)
                .with_client_auth_cert(
                    vec![leaf.clone()],
                    PrivatePkcs8KeyDer::from(device.signing_key.serialize_der()).into(),
                )?;
            let mut frame = Frame([0; CONNECT_ACTIVATION_BYTES]);
            frame.0[..4].copy_from_slice(CONNECT_ACTIVATION_PREFIX);
            frame.0[4..20].copy_from_slice(identity.server_id.as_bytes());
            frame.0[20..36].copy_from_slice(account.as_bytes());
            frame.0[36..52].copy_from_slice(session.id.as_bytes());
            frame.0[52..].copy_from_slice(token.as_bytes());
            Ok(Self {
                root,
                owner,
                identity,
                client: Arc::new(client),
                leaf,
                id: session.id,
                frame,
                _app: app,
            })
        }

        async fn register(&self, remote: bool) -> anyhow::Result<()> {
            let fp = URL_SAFE_NO_PAD.encode(Sha256::digest(self.leaf.as_ref()));
            assert!(self.owner.register_connect_device(self.id, &fp, false, remote).await?);
            Ok(())
        }

        async fn attempt(&self, path: Path) -> anyhow::Result<Result<Active, Failure>> {
            let (a, b) = duplex(65536);
            let acceptor = TlsAcceptor::from(self.identity.pairing_config(self.leaf.clone())?);
            let connector = TlsConnector::from(self.client.clone());
            let (mut server, mut client) =
                tokio::try_join!(acceptor.accept(a), connector.connect("connect.invalid".try_into()?, b),)?;
            let proof = peer::verify_completed(server.get_ref().1, &self.leaf)?;
            client.write_all(&self.frame.0[..31]).await?;
            client.write_all(&self.frame.0[31..]).await?;
            client.write_all(b"!").await?;
            client.flush().await?;
            let result = activate(&mut server, proof, &self.identity, &self.root, path).await;
            if result.is_ok() {
                assert_eq!(server.read_u8().await?, b'!');
            }
            Ok(result)
        }
    }

    #[tokio::test]
    async fn loopback_chat_and_activity_with_read() -> anyhow::Result<()> {
        use crate::connect::transport::{session_client, session_listener};
        use unum_proto::connect::stream::{Decoder, Frame as Packet, Kind};
        let f = Fixture::new().await?;
        f.register(false).await?;
        let url = session_listener(f.root.clone(), &f.identity).await?;
        let io = session_client(&url, &f.leaf).await?;
        let mut tls = TlsConnector::from(f.client.clone()).connect("connect.invalid".try_into()?, io).await?;
        tls.write_all(&f.frame.0).await?;
        tls.flush().await?;
        let mut ack = [0; 4];
        timeout(Duration::from_secs(5), tls.read_exact(&mut ack)).await??;
        assert_eq!(&ack, b"UCO1");
        for (id, meta) in [
            (1, r#"{"socket":"/ws"}"#),
            (2, r#"{"socket":"/api/events?sparse=true"}"#),
            (3, r#"{"path":"/api/me"}"#),
        ] {
            let request = Packet { kind: Kind::Open, id, payload: meta.as_bytes().to_vec() }.encode()?;
            tls.write_all(&request).await?;
        }
        tls.flush().await?;
        let mut decoder = Decoder::default();
        let mut ready = [false; 3];
        let (mut pong, mut snapshot, mut account) = (false, false, false);
        timeout(Duration::from_secs(6), async {
            let mut buf = [0; 97];
            while !(pong && snapshot && account) {
                let n = tls.read(&mut buf).await?;
                anyhow::ensure!(n > 0, "early eof");
                for pkt in decoder.feed(&buf[..n])? {
                    let i = pkt.id as usize - 1;
                    match pkt.kind {
                        Kind::Response => {
                            let response: serde_json::Value = serde_json::from_slice(&pkt.payload)?;
                            assert_eq!(response["status"], if i == 2 { 200 } else { 101 });
                            ready[i] = true;
                            if i == 0 {
                                let ping = Packet {
                                    kind: Kind::Text,
                                    id: 1,
                                    payload: br#"{"type":"ping"}"#.to_vec(),
                                }
                                .encode()?;
                                tls.write_all(&ping).await?;
                                tls.flush().await?;
                            }
                        }
                        Kind::Text if ready[i] && i < 2 => {
                            let value: serde_json::Value = serde_json::from_slice(&pkt.payload)?;
                            if i == 0 {
                                pong = value["type"] == "pong";
                            } else {
                                snapshot = value["type"] == "snapshot";
                            }
                        }
                        Kind::Data if i == 2 && ready[i] => (),
                        Kind::Finish if i == 2 && ready[i] => account = true,
                        _ => anyhow::bail!("unexpected channel response"),
                    }
                }
            }
            Ok::<_, anyhow::Error>(())
        })
        .await??;
        assert!(f.root.for_owner(f.owner.db.owner).store.delete_session(f.id).await?);
        let mut tail = Vec::new();
        timeout(Duration::from_secs(3), tls.take(1024).read_to_end(&mut tail)).await??;
        for packet in decoder.feed(&tail)? {
            assert!(matches!(packet.kind, Kind::Finish | Kind::Failure));
        }
        decoder.finish()?;
        Ok(())
    }

    #[tokio::test]
    async fn loopback_concurrent_reads_and_revocation() -> anyhow::Result<()> {
        use crate::connect::transport::{session_client, session_listener};
        use unum_proto::connect::{
            http::{ReadRequest, ReadResponse},
            stream::{Decoder, Frame as AppFrame, Kind},
        };
        let f = Fixture::new().await?;
        f.register(false).await?;
        let scope = f.root.for_owner(f.owner.db.owner);
        let upload =
            scope.attachments.upload("sample.bin", (0..90_000).map(|i| (i % 251) as u8).collect()).await?;
        let url = session_listener(f.root.clone(), &f.identity).await?;
        let io = session_client(&url, &f.leaf).await?;
        let mut tls = TlsConnector::from(f.client.clone()).connect("connect.invalid".try_into()?, io).await?;
        tls.write_all(&f.frame.0).await?;
        tls.flush().await?;
        let mut ack = [0; 4];
        timeout(Duration::from_secs(5), tls.read_exact(&mut ack)).await??;
        assert_eq!(&ack, b"UCO1");
        let mut requests = Vec::new();
        for (id, path, range) in [
            (1, "/api/me".to_owned(), None),
            (2, format!("/api/attachments/{}", upload.id), Some("bytes=7-80006".to_owned())),
            (3, "/api/setup".to_owned(), None),
        ] {
            let frame =
                AppFrame { kind: Kind::Open, id, payload: serde_json::to_vec(&ReadRequest { path, range })? };
            requests.extend(frame.encode()?);
        }
        for chunk in requests.chunks(7) {
            tls.write_all(chunk).await?;
        }
        tls.flush().await?;
        let mut complete = [false; 3];
        let mut status = [0; 3];
        let mut bytes = Vec::new();
        let mut decoder = Decoder::default();
        timeout(Duration::from_secs(8), async {
            let mut buf = [0; 2048];
            while !complete.iter().all(|done| *done) {
                let n = tls.read(&mut buf).await?;
                anyhow::ensure!(n > 0, "early close");
                for frame in decoder.feed(&buf[..n])? {
                    let i = frame.id as usize - 1;
                    assert!(!complete[i]);
                    match frame.kind {
                        Kind::Response => {
                            assert_eq!(status[i], 0);
                            let meta: ReadResponse = serde_json::from_slice(&frame.payload)?;
                            status[i] = meta.status;
                            if i == 1 {
                                assert_eq!(meta.content_range.as_deref(), Some("bytes 7-80006/90000"));
                            }
                        }
                        Kind::Data => {
                            assert_ne!(status[i], 0);
                            if i == 1 {
                                bytes.extend(frame.payload);
                            }
                        }
                        Kind::Finish => complete[i] = true,
                        _ => anyhow::bail!("unexpected frame"),
                    }
                }
            }
            Ok::<_, anyhow::Error>(())
        })
        .await??;
        decoder.finish()?;
        assert_eq!(status, [200, 206, 400]);
        assert_eq!(bytes.len(), 80000);
        assert!(bytes.iter().enumerate().all(|(i, b)| *b == ((i + 7) % 251) as u8));
        assert!(scope.store.delete_session(f.id).await?);
        let mut last = [0; 1];
        assert_eq!(timeout(Duration::from_secs(3), tls.read(&mut last)).await??, 0);
        Ok(())
    }

    #[tokio::test]
    async fn session_loopback_mtls_only_fixed_account_probe() -> anyhow::Result<()> {
        use crate::connect::transport::{session_client, session_listener};
        use unum_proto::connect::CONNECT_SESSION_PATH;
        let f = Fixture::new().await?;
        let req =
            axum::extract::Request::builder().uri(CONNECT_SESSION_PATH).body(axum::body::Body::empty())?;
        assert_eq!(public(f.root.clone(), req).await.status(), 404);
        let url = session_listener(f.root.clone(), &f.identity).await?;
        assert!(session_client(&format!("{url}?uri=/api/me"), &f.leaf).await.is_err());
        let connector = TlsConnector::from(f.client.clone());
        // TLS 1.3 may report client-side completion before the server rejects
        // a mismatched leaf. No application byte may come back in either case.
        let other = rcgen::generate_simple_self_signed(vec!["other.invalid".into()])?;
        let wrong = session_client(&url, other.cert.der()).await?;
        if let Ok(mut tls) = connector.connect("connect.invalid".try_into()?, wrong).await {
            assert!(timeout(Duration::from_secs(3), tls.read_u8()).await?.is_err());
        }
        let exchange = || async {
            let io = session_client(&url, &f.leaf).await?;
            let mut tls = connector.connect("connect.invalid".try_into()?, io).await?;
            tls.write_all(&f.frame.0[..3]).await?;
            tls.write_all(&f.frame.0[3..]).await?;
            tls.write_all(b"GET /api/users HTTP/1.1\r\n\r\n").await?;
            tls.flush().await?;
            let mut reply = Vec::new();
            timeout(Duration::from_secs(3), tls.take(5).read_to_end(&mut reply)).await??;
            Ok::<_, anyhow::Error>(reply)
        };
        assert_eq!(exchange().await?, b"UCR1");
        f.register(false).await?;
        assert_eq!(exchange().await?, b"UCO1");
        // Only the account directory lookup needs this table. Activation still succeeds.
        sqlx::query("ALTER TABLE oidc_identities RENAME TO offline_identities")
            .execute(&f.owner.db.pool)
            .await?;
        assert_eq!(exchange().await?, b"UCE1");
        assert!(f.root.for_owner(f.owner.db.owner).store.delete_session(f.id).await?);
        assert_eq!(exchange().await?, b"UCR1");
        Ok(())
    }

    #[tokio::test]
    async fn checks_every_binding_and_active_account() -> anyhow::Result<()> {
        let mut f = Fixture::new().await?;
        assert!(matches!(f.attempt(Path::Direct).await?, Err(Failure::Denied)));
        f.register(false).await?;
        for index in [0, 4, 20, 36, 52] {
            let original = f.frame.0[index];
            f.frame.0[index] = if original == b'0' { b'1' } else { b'0' };
            assert!(matches!(f.attempt(Path::Direct).await?, Err(Failure::Denied)));
            f.frame.0[index] = original;
        }
        assert!(matches!(f.attempt(Path::Relay).await?, Err(Failure::Denied)));
        let direct = f.attempt(Path::Direct).await?.unwrap();
        assert_eq!(direct.ids(), (f.owner.db.owner, f.id));
        sqlx::query("UPDATE accounts SET status='disabled' WHERE id=$1")
            .bind(f.owner.db.owner.to_string())
            .execute(&f.root.store.db.pool)
            .await?;
        f.root.for_owner(f.owner.db.owner).store.sessions_revoked();
        assert_eq!(timeout(Duration::from_secs(2), direct.revoked()).await?, Ok(()));
        assert!(matches!(f.attempt(Path::Direct).await?, Err(Failure::Denied)));
        Ok(())
    }

    #[tokio::test]
    async fn rejects_another_registered_leaf() -> anyhow::Result<()> {
        let f = Fixture::new().await?;
        let other = URL_SAFE_NO_PAD.encode([9; 32]);
        assert!(f.owner.register_connect_device(f.id, &other, false, true).await?);
        assert!(matches!(f.attempt(Path::Direct).await?, Err(Failure::Denied)));
        Ok(())
    }

    #[tokio::test]
    async fn relay_activation_requires_exact_local_registration() -> anyhow::Result<()> {
        let f = Fixture::new().await?;
        f.register(true).await?;
        let relay = f.attempt(Path::Relay).await?.unwrap();
        let direct = f.attempt(Path::Direct).await?.unwrap();
        let server = f.identity.server_id;
        let target = BoundRelay { owner: f.owner.db.owner, session: f.id, device: Uuid::new_v4() };
        assert_eq!(target.check(&relay, server).await, Err(Failure::Denied));
        assert!(f.owner.save_connect_remote(f.id, &relay.fingerprint, server, target.device).await?);
        assert_eq!(target.check(&relay, server).await, Ok(()));
        assert_eq!(target.check(&direct, server).await, Err(Failure::Denied));
        assert_eq!(target.check(&relay, Uuid::new_v4()).await, Err(Failure::Denied));
        for other in [
            BoundRelay { session: Uuid::new_v4(), ..target },
            BoundRelay { owner: Uuid::new_v4(), ..target },
            BoundRelay { device: Uuid::new_v4(), ..target },
        ] {
            assert_eq!(other.check(&relay, server).await, Err(Failure::Denied));
        }
        assert!(f.owner.set_connect_permissions(f.id, f.id, false, false).await?);
        assert_eq!(target.check(&relay, server).await, Err(Failure::Denied));
        assert!(direct.permitted().await.unwrap());
        Ok(())
    }

    #[tokio::test]
    async fn relay_permission_and_session_revocation() -> anyhow::Result<()> {
        let f = Fixture::new().await?;
        f.register(true).await?;
        let relay = f.attempt(Path::Relay).await?.unwrap();
        let direct = f.attempt(Path::Direct).await?.unwrap();
        let (ended, changed) = timeout(Duration::from_secs(2), async {
            tokio::join!(
                relay.revoked(),
                direct.scope.store.set_connect_permissions(f.id, f.id, false, false)
            )
        })
        .await?;
        assert!(changed?);
        assert_eq!(ended, Ok(()));
        assert!(direct.permitted().await.unwrap());
        assert!(matches!(f.attempt(Path::Relay).await?, Err(Failure::Denied)));
        assert!(direct.scope.store.delete_session(f.id).await?);
        assert_eq!(timeout(Duration::from_secs(2), direct.revoked()).await?, Ok(()));
        assert!(matches!(f.attempt(Path::Direct).await?, Err(Failure::Denied)));
        Ok(())
    }

    #[tokio::test]
    async fn outage_is_not_revocation() -> anyhow::Result<()> {
        let f = Fixture::new().await?;
        f.register(true).await?;
        let active = f.attempt(Path::Direct).await?.unwrap();
        f.root.store.db.pool.close().await;
        assert_eq!(active.revoked().await, Err(Failure::Unavailable));
        assert!(matches!(f.attempt(Path::Direct).await?, Err(Failure::Unavailable)));
        Ok(())
    }

    async fn public(root: Arc<crate::App>, req: axum::extract::Request) -> axum::response::Response {
        use axum::{handler::Handler, routing::get_service};
        get_service(crate::api::router(root)).call(req, ()).await
    }

    async fn account(response: axum::response::Response) -> anyhow::Result<serde_json::Value> {
        assert_eq!(response.status(), 200);
        assert_eq!(response.headers()["cache-control"], "no-store");
        let data = axum::body::to_bytes(response.into_body(), 8192).await?;
        let body: serde_json::Value = serde_json::from_slice(&data)?;
        assert!(body.get("token").is_none());
        Ok(body)
    }

    #[tokio::test]
    async fn me_is_owner_bound_and_public_headers_cannot_inject() -> anyhow::Result<()> {
        use axum::{body::Body, extract::Request};
        let f = Fixture::new().await?;
        f.register(true).await?;
        let active = f.attempt(Path::Direct).await?.unwrap();
        let user = account(active.get_me().await).await?;
        assert_eq!(user["id"], f.owner.db.owner.to_string());
        let (other, bearer) = f.root.store.create_session("other", None).await?;
        let request = || {
            Request::builder()
                .uri("/api/me")
                .header("x-connect-session", f.id.to_string())
                .header("x-connect-owner", f.owner.db.owner.to_string())
                .header("x-connect-verified", "true")
        };
        assert_eq!(public(f.root.clone(), request().body(Body::empty())?).await.status(), 401);
        let req = request().header("authorization", format!("Bearer {bearer}")).body(Body::empty())?;
        let direct = account(public(f.root.clone(), req).await).await?;
        assert_eq!(direct["id"], other.owner.to_string());
        assert_ne!(direct["id"], user["id"]);
        f.root.accounts.set_active(f.owner.db.owner, false);
        assert_eq!(active.get_me().await.status(), 401);
        Ok(())
    }

    #[tokio::test]
    async fn me_rechecks_device_relay_and_session_without_waiting_for_watch() -> anyhow::Result<()> {
        let f = Fixture::new().await?;
        f.register(true).await?;
        let relay = f.attempt(Path::Relay).await?.unwrap();
        let direct = f.attempt(Path::Direct).await?.unwrap();
        assert_eq!(relay.get_me().await.status(), 200);
        assert!(f.owner.set_connect_permissions(f.id, f.id, false, false).await?);
        assert_eq!(relay.get_me().await.status(), 401);
        assert_eq!(direct.get_me().await.status(), 200);
        sqlx::query("DELETE FROM connect_devices WHERE session_id=$1")
            .bind(f.id.to_string())
            .execute(&f.owner.db.pool)
            .await?;
        assert_eq!(direct.get_me().await.status(), 401);
        f.register(false).await?;
        assert_eq!(direct.get_me().await.status(), 200);
        assert!(f.owner.delete_session(f.id).await?);
        assert_eq!(direct.get_me().await.status(), 401);
        Ok(())
    }

    #[tokio::test]
    async fn owner_signals_are_independent_of_root_and_disable_ends_lease() -> anyhow::Result<()> {
        let f = Fixture::new().await?;
        f.register(true).await?;
        let active = f.attempt(Path::Relay).await?.unwrap();
        let owner = f.root.for_owner(f.owner.db.owner);
        assert!(active.changes.same_channel(&owner.store.revocations.subscribe()));
        let root = f.root.store.revocations.subscribe();
        assert!(!active.changes.same_channel(&root));
        let (ended, ()) = timeout(Duration::from_secs(2), async {
            tokio::join!(active.revoked(), async {
                f.root.accounts.set_active(owner.owner, false);
                f.root.accounts.set_active(owner.owner, true);
            })
        })
        .await?;
        assert_eq!(ended, Ok(()));
        assert!(!root.has_changed()?);
        assert_eq!(active.get_me().await.status(), 401);
        Ok(())
    }
}
