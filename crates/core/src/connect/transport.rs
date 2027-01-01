//! The public Connect socket accepts an untrusted pin followed by one TLS stream.
use super::{ServerIdentity, activation, pair, peer};
use crate::store::Store;
use axum::{
    Router,
    body::Bytes,
    extract::ws::{Message, WebSocketUpgrade},
    http::{StatusCode, Uri},
    routing::get,
};
use futures::{Sink, SinkExt, Stream, StreamExt};
use rustls::pki_types::CertificateDer;
use std::{
    io,
    pin::Pin,
    sync::Arc,
    task::{Context, Poll, ready},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    sync::Semaphore,
    time::timeout,
};
use tokio_rustls::TlsAcceptor;
use unum_proto::connect::CONNECT_SESSION_PATH;

const PATH: &str = "/connect/v1/pair";
const MAX_DER: usize = 16 * 1024;
pub(super) const MAX_MESSAGE: usize = 64 * 1024;
const HANDSHAKE: Duration = Duration::from_secs(10);

#[derive(Clone)]
enum Endpoint {
    Pair(Arc<Store>, Option<uuid::Uuid>),
    Session(Arc<crate::App>, Option<activation::BoundRelay>),
}

pub(crate) fn routes(root: Arc<crate::App>) -> Router {
    let identity = root.args.connect.manual_identity();
    endpoint(identity.clone(), Endpoint::Pair(Arc::new(root.store.clone()), None))
        .merge(endpoint(identity, Endpoint::Session(root, None)))
}

fn endpoint(identity: Option<Arc<ServerIdentity>>, target: Endpoint) -> Router {
    let path = match target {
        Endpoint::Pair(..) => PATH,
        Endpoint::Session(..) => CONNECT_SESSION_PATH,
    };
    let Some(identity) = identity else {
        // Do not serve the SPA as a successful Connect response.
        return Router::new().route(path, get(|| async { StatusCode::NOT_FOUND }));
    };
    let slots = Arc::new(Semaphore::new(32));
    Router::new().route(
        path,
        get(move |uri: Uri, ws: WebSocketUpgrade| async move {
            if uri.query().is_some() {
                return Err(StatusCode::BAD_REQUEST);
            }
            let permit = slots.try_acquire_owned().map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
            Ok(ws
                .read_buffer_size(MAX_DER)
                .write_buffer_size(0)
                .max_write_buffer_size(MAX_MESSAGE * 2)
                .max_frame_size(MAX_MESSAGE)
                .max_message_size(MAX_MESSAGE)
                .on_upgrade(move |mut socket| async move {
                    let _permit = permit;
                    // Errors are terminal. Never echo or log frames or diagnostics.
                    let _ = run(&mut socket, &identity, target).await;
                    let _ = timeout(Duration::from_secs(1), socket.close()).await;
                }))
        }),
    )
}

trait Socket:
    Stream<Item = Result<Message, Self::Failure>> + Sink<Message, Error = Self::Failure> + Unpin
{
    type Failure;
}
impl<T, E> Socket for T
where
    T: Stream<Item = Result<Message, E>> + Sink<Message, Error = E> + Unpin,
{
    type Failure = E;
}

pub(super) async fn outbound<S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin>(
    socket: tokio_tungstenite::WebSocketStream<S>,
    identity: &ServerIdentity,
    store: &Store,
    id: uuid::Uuid,
) {
    let mut socket = adapt(socket);
    let _ = run(&mut socket, identity, Endpoint::Pair(Arc::new(store.clone()), Some(id))).await;
    let _ = timeout(Duration::from_secs(1), socket.close()).await;
}

/// The upstream connector has authenticated the server role and consumed `ready`.
/// Device identity and local authorization are checked again inside TLS.
pub(super) async fn outbound_session(
    socket: tokio_tungstenite::WebSocketStream<reqwest::Upgraded>,
    identity: &ServerIdentity,
    root: Arc<crate::App>,
    expected: activation::BoundRelay,
) {
    let mut socket = adapt(socket);
    let _ = run(&mut socket, identity, Endpoint::Session(root, Some(expected))).await;
    let _ = timeout(Duration::from_secs(1), socket.close()).await;
}

fn adapt<S: AsyncRead + AsyncWrite + Unpin>(
    socket: tokio_tungstenite::WebSocketStream<S>,
) -> impl Socket<Failure = tokio_tungstenite::tungstenite::Error> {
    use tokio_tungstenite::tungstenite::{Error, Message as Frame};
    socket
        .map(|item| match item? {
            Frame::Binary(data) => Ok(Message::Binary(data)),
            Frame::Ping(data) => Ok(Message::Ping(data)),
            Frame::Pong(data) => Ok(Message::Pong(data)),
            Frame::Close(_) => Ok(Message::Close(None)),
            _ => Err(Error::ConnectionClosed),
        })
        .with(|message| {
            std::future::ready(match message {
                Message::Binary(data) => Ok(Frame::Binary(data)),
                _ => Err(Error::ConnectionClosed),
            })
        })
}

#[cfg(test)]
pub(super) async fn session_listener(
    root: Arc<crate::App>,
    identity: &ServerIdentity,
) -> anyhow::Result<String> {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let url = format!("ws://{}{CONNECT_SESSION_PATH}", listener.local_addr()?);
    let router = endpoint(Some(Arc::new(identity.clone())), Endpoint::Session(root, None));
    tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    Ok(url)
}

#[cfg(test)]
pub(super) async fn session_client(
    url: &str,
    der: &[u8],
) -> anyhow::Result<impl AsyncRead + AsyncWrite + Unpin + use<>> {
    let (ws, _) = tokio_tungstenite::connect_async(url).await?;
    let mut socket = adapt(ws);
    socket.send(Message::Binary(Bytes::copy_from_slice(der))).await?;
    Ok(BinaryIo { socket, pending: Bytes::new() })
}

#[cfg(test)]
pub(super) async fn relay_device_io<S: AsyncRead + AsyncWrite + Unpin>(
    mut ws: tokio_tungstenite::WebSocketStream<S>,
    der: &[u8],
) -> anyhow::Result<(impl AsyncRead + AsyncWrite + Unpin + use<S>, tokio::sync::oneshot::Receiver<u16>)> {
    use tokio_tungstenite::tungstenite::Message as Frame;
    ws.send(Frame::Binary(Bytes::copy_from_slice(der))).await?;
    let (tx, rx) = tokio::sync::oneshot::channel();
    let mut close = Some(tx);
    let socket = ws
        .map(move |item| {
            Ok(match item? {
                Frame::Binary(data) => Message::Binary(data),
                Frame::Close(Some(frame)) => {
                    if let Some(tx) = close.take() {
                        let _ = tx.send(frame.code.into());
                    }
                    Message::Close(None)
                }
                _ => return Err(tokio_tungstenite::tungstenite::Error::ConnectionClosed),
            })
        })
        .with(|message| {
            std::future::ready(match message {
                Message::Binary(data) => Ok(Frame::Binary(data)),
                _ => Err(tokio_tungstenite::tungstenite::Error::ConnectionClosed),
            })
        });
    Ok((BinaryIo { socket, pending: Bytes::new() }, rx))
}

async fn run(socket: &mut impl Socket, identity: &ServerIdentity, target: Endpoint) -> anyhow::Result<()> {
    // Remote registration precedes scanning the QR. The caller bounds that wait by expiry.
    let preface = async {
        loop {
            match socket.next().await {
                Some(Ok(Message::Binary(der))) => return Ok(der),
                Some(Ok(Message::Ping(_) | Message::Pong(_))) => continue,
                _ => anyhow::bail!("expected certificate"),
            }
        }
    };
    let der = if matches!(target, Endpoint::Pair(_, Some(_))) {
        preface.await?
    } else {
        timeout(HANDSHAKE, preface).await??
    };
    let (tls, verified) = timeout(HANDSHAKE, async {
        anyhow::ensure!((1..=MAX_DER).contains(&der.len()), "invalid certificate length");
        let expected = CertificateDer::from(der.to_vec());
        let config = identity.pairing_config(expected.clone())?;
        let tls = TlsAcceptor::from(config).accept(BinaryIo { socket, pending: Bytes::new() }).await?;
        let verified = peer::verify_completed(tls.get_ref().1, &expected)?;
        Ok::<_, anyhow::Error>((tls, verified))
    })
    .await??;
    match target {
        Endpoint::Pair(store, expected) => {
            pair::serve(tls, &store, verified.fingerprint(), identity, expected).await
        }
        Endpoint::Session(root, expected) => {
            activation::serve(tls, verified, identity, &root, expected).await
        }
    }
}

// No forwarding tasks or channels: backpressure and cancellation propagate
// directly to TLS. WebSocket boundaries need not match TLS records.
struct BinaryIo<S> {
    socket: S,
    pending: Bytes,
}
fn failed<E>(_: E) -> io::Error {
    io::ErrorKind::ConnectionAborted.into()
}
impl<S: Socket> AsyncRead for BinaryIo<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        if self.pending.is_empty() && buf.remaining() != 0 {
            match ready!(Pin::new(&mut self.socket).poll_next(cx)) {
                Some(Ok(Message::Binary(bytes))) if !bytes.is_empty() => self.pending = bytes,
                Some(Ok(Message::Ping(_) | Message::Pong(_))) => {
                    cx.waker().wake_by_ref();
                    return Poll::Pending;
                }
                None | Some(Ok(Message::Close(_))) => return Poll::Ready(Ok(())),
                _ => return Poll::Ready(Err(io::ErrorKind::InvalidData.into())),
            }
        }
        let n = self.pending.len().min(buf.remaining());
        buf.put_slice(&self.pending.split_to(n));
        Poll::Ready(Ok(()))
    }
}
impl<S: Socket> AsyncWrite for BinaryIo<S> {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, bytes: &[u8]) -> Poll<io::Result<usize>> {
        let mut ws = Pin::new(&mut self.socket);
        ready!(ws.as_mut().poll_ready(cx)).map_err(failed)?;
        let n = bytes.len().min(MAX_MESSAGE);
        if n != 0 {
            ws.start_send(Message::Binary(Bytes::copy_from_slice(&bytes[..n]))).map_err(failed)?;
        }
        Poll::Ready(Ok(n))
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.socket).poll_flush(cx).map_err(failed)
    }
    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        // Flush close_notify before the handler closes the WebSocket.
        self.poll_flush(cx)
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::{db::Db, store::now};
    use anyhow::Result;
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    use futures::StreamExt;
    use rustls::{
        ClientConfig, ClientConnection, RootCertStore, ServerConfig,
        pki_types::PrivatePkcs8KeyDer,
        sign::{CertifiedKey, SingleCertAndKey},
    };
    use sha2::{Digest, Sha256};
    use std::io::{Read, Write};
    use tokio::net::TcpListener;
    use tokio_tungstenite::{
        connect_async,
        tungstenite::{Error, Message as Frame},
    };
    use uuid::Uuid;

    async fn listen(router: Router) -> Result<String> {
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let url = format!("ws://{}{PATH}", listener.local_addr()?);
        tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        Ok(url)
    }

    #[tokio::test]
    async fn disabled_query_and_invalid_prefaces_are_terminal() -> Result<()> {
        let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let off = listen(endpoint(None, Endpoint::Pair(Arc::new(store.clone()), None))).await?;
        let url = listen(endpoint(
            Some(Arc::new(crate::connect::test_identity()?)),
            Endpoint::Pair(Arc::new(store), None),
        ))
        .await?;
        for (target, status) in [(off, 404), (format!("{url}?x"), 400)] {
            assert!(matches!(connect_async(target).await, Err(Error::Http(r)) if r.status() == status));
        }
        for frame in [
            Frame::text("invalid"),
            Frame::binary(vec![]),
            Frame::binary(vec![1; MAX_DER + 1]),
            Frame::binary(vec![1, 2]),
        ] {
            let (mut socket, _) = connect_async(&url).await?;
            socket.send(frame).await?;
            assert!(matches!(
                timeout(Duration::from_secs(2), socket.next()).await?,
                Some(Ok(Frame::Close(None)))
            ));
        }
        Ok(())
    }

    use unum_proto::connect::ConnectPairResponse as Response;

    struct Fixture {
        store: Store,
        actor: Uuid,
        invite: crate::store::connect::IssuedInvite,
        server_id: Uuid,
        leaf: CertificateDer<'static>,
        url: String,
        device: rcgen::CertifiedKey<rcgen::KeyPair>,
        _dir: Option<tempfile::TempDir>,
    }

    pub(crate) async fn miniflare_device(
        port: u16,
        store: Store,
        actor: Uuid,
        qr: unum_proto::connect::ConnectInvite,
        leaf: CertificateDer<'static>,
    ) -> Result<()> {
        assert!(qr.remote && !qr.push && qr.direct_url.is_none());
        assert_eq!(qr.relay_url.as_deref(), Some("https://relay.invalid"));
        assert!(qr.fingerprint == URL_SAFE_NO_PAD.encode(Sha256::digest(&leaf)));
        let url = format!("ws://127.0.0.1:{port}/v1/pair/{}/{}/device", qr.server_id, qr.invite_id);
        let f = Fixture {
            store,
            actor,
            url,
            server_id: qr.server_id,
            leaf,
            invite: crate::store::connect::IssuedInvite {
                id: qr.invite_id,
                secret: qr.secret,
                expires_at: qr.expires_at as u64,
            },
            device: rcgen::generate_simple_self_signed(vec!["device.invalid".into()])?,
            _dir: None,
        };
        let reply = f.exchange(Case::Approve).await?;
        assert!(matches!(
            serde_json::from_str::<Response>(&reply),
            Ok(Response::Paired { remote: Some(_), push: None, relay_origin: Some(origin), .. }) if origin == "https://relay.invalid"
        ));
        assert_eq!(f.store.sessions().await.len(), 2);
        assert!(f.store.connect_invite(actor, f.invite.id).await?.is_none());
        assert!(matches!(connect_async(&f.url).await, Err(Error::Http(r)) if r.status() == 409));
        Ok(())
    }

    impl ServerIdentity {
        pub(crate) fn with_test_push_key(mut self) -> Result<Self> {
            use crate::store::connect::delivery::DeliveryProtector;
            self.protection = Some(Arc::new(DeliveryProtector::new(&rand::random())?));
            Ok(self)
        }
    }

    pub(crate) async fn miniflare_remote_push_device(
        port: u16,
        store: Store,
        actor: Uuid,
        qr: unum_proto::connect::ConnectInvite,
        leaf: CertificateDer<'static>,
        identity: ServerIdentity,
        (mut commands, mut lines): (
            tokio::process::ChildStdin,
            tokio::io::Lines<tokio::io::BufReader<tokio::process::ChildStdout>>,
        ),
    ) -> Result<()> {
        use crate::connect::{push, relay};
        use tokio::io::AsyncWriteExt;

        assert!(qr.remote && qr.push && qr.direct_url.is_none());
        assert!(qr.fingerprint == URL_SAFE_NO_PAD.encode(Sha256::digest(&leaf)));
        let f = Fixture {
            store,
            actor,
            url: format!("ws://127.0.0.1:{port}/v1/pair/{}/{}/device", qr.server_id, qr.invite_id),
            server_id: qr.server_id,
            leaf,
            invite: crate::store::connect::IssuedInvite {
                id: qr.invite_id,
                secret: qr.secret,
                expires_at: qr.expires_at as u64,
            },
            device: rcgen::generate_simple_self_signed(vec!["device.invalid".into()])?,
            _dir: None,
        };
        let reply = f
            .exchange_checked(Case::Approve, async {
                commands.write_all(b"claimed\n").await?;
                anyhow::ensure!(lines.next_line().await?.as_deref() == Some("empty"));
                Ok(())
            })
            .await?;
        let Ok(Response::Paired { session_id, remote: Some(remote), push: Some(push), .. }) =
            serde_json::from_str::<Response>(&reply)
        else {
            anyhow::bail!("missing dual handoff");
        };
        assert!(remote.device_id != push.device_id && remote.refresh != push.refresh);
        assert_eq!(f.store.sessions().await.len(), 2);
        assert!(f.store.connect_invite(actor, f.invite.id).await?.is_none());
        let approved = format!("approved {} {} {}\n", f.server_id, remote.device_id, push.device_id);
        commands.write_all(approved.as_bytes()).await?;
        anyhow::ensure!(lines.next_line().await?.as_deref() == Some("granted"));

        let http =
            reqwest::Client::builder().no_proxy().redirect(reqwest::redirect::Policy::none()).build()?;
        for (device, scope, own, other) in [
            (remote.device_id, "relay", &remote.refresh, &push.refresh),
            (push.device_id, "push", &push.refresh, &remote.refresh),
        ] {
            let url = format!("http://127.0.0.1:{port}/v1/refresh/{}/{device}/{scope}", f.server_id);
            assert_eq!(http.post(&url).bearer_auth(other).send().await?.status(), StatusCode::UNAUTHORIZED);
            assert_eq!(http.post(&url).bearer_auth(own).send().await?.status(), StatusCode::CREATED);
        }
        // Withdraw both permissions without logging out the paired session.
        assert!(f.store.set_connect_permissions(actor, session_id, false, false).await?);
        assert_eq!(f.store.sessions().await.len(), 2);
        assert!(matches!(relay::enroll::revoke_pending(&identity, &f.store).await, Ok(1)));
        assert!(matches!(push::enroll::revoke_pending(&identity, &f.store).await, Ok(1)));
        commands.write_all(b"revoked\n").await?;
        anyhow::ensure!(lines.next_line().await?.as_deref() == Some("removed"));
        Ok(())
    }

    enum Case {
        WrongKey,
        InvalidPoll,
        Approve,
        Replay,
    }

    impl Fixture {
        async fn new() -> Result<Self> {
            Self::with_relay(false).await
        }

        async fn with_relay(remote: bool) -> Result<Self> {
            let dir = tempfile::tempdir()?;
            let store =
                Store::new(Db::connect(&unum_test_db::for_path(&dir.path().join("ws.db")).await?).await?);
            let actor = store.create_session("desktop", None).await?.0.id;
            let invite = store.issue_connect_invite(actor, now() + 300, false, remote).await?.unwrap();
            let server_id = Uuid::new_v4();
            let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
            let server = rcgen::generate_simple_self_signed(vec!["connect.invalid".into()])?;
            let leaf = server.cert.der().clone();
            let tls = ServerConfig::builder_with_provider(provider.clone())
                .with_protocol_versions(&[&rustls::version::TLS13])?
                .with_no_client_auth()
                .with_single_cert(
                    vec![leaf.clone()],
                    PrivatePkcs8KeyDer::from(server.signing_key.serialize_der()).into(),
                )?;
            let mut identity = ServerIdentity {
                server_id,
                fingerprint: URL_SAFE_NO_PAD.encode(Sha256::digest(&leaf)),
                tls: Arc::new(tls),
                direct_url: None,
                relay_url: None,
                protection: None,
                relay: None,
                registration: None,
            };
            let url = if remote {
                // Relay sees binary frames only. Both sides are outbound clients.
                let listener = TcpListener::bind("127.0.0.1:0").await?;
                let address = listener.local_addr()?;
                identity.mock_relay(address, &format!("{:064x}", rand::random::<u128>()))?;
                let (tx, mut rx) = tokio::sync::mpsc::channel(1);
                let router = Router::new()
                    .route("/v1/servers/{server}/devices",axum::routing::post(||async {
                        (StatusCode::CREATED,axum::Json(serde_json::json!({"deviceId":Uuid::new_v4(),"refreshBearer":hex::encode(rand::random::<[u8;32]>())})))
                    }))
                    .route("/v1/servers/{server}/devices/{device}/grants/relay",axum::routing::put(||async {StatusCode::NO_CONTENT}))
                    .route(
                        "/v1/servers/{server}/pairings/{id}",
                        axum::routing::post(|| async { StatusCode::CREATED }),
                    )
                    .route(
                        "/v1/pair/{server}/{id}/{role}",
                        get(move |ws: WebSocketUpgrade| async move {
                            ws.on_upgrade(move |socket| async move {
                                let _ = tx.send(socket).await;
                            })
                        }),
                    );
                tokio::spawn(async move {
                    let _ = axum::serve(listener, router).await;
                });
                assert!(identity.start_remote(&store, invite.id, invite.expires_at, false).await);
                let mut server = timeout(HANDSHAKE, rx.recv()).await?.unwrap();
                tokio::spawn(async move {
                    let mut device = rx.recv().await.unwrap();
                    loop {
                        tokio::select! {
                            frame = server.recv() => match frame {
                                Some(Ok(Message::Binary(b))) => if device.send(Message::Binary(b)).await.is_err(){break},
                                _ => break,
                            },
                            frame = device.recv() => match frame {
                                Some(Ok(Message::Binary(b))) => if server.send(Message::Binary(b)).await.is_err(){break},
                                _ => break,
                            },
                        }
                    }
                    let _ = device.close().await;
                });
                format!("ws://{address}/v1/pair/{server_id}/{}/device", invite.id)
            } else {
                listen(endpoint(Some(Arc::new(identity)), Endpoint::Pair(Arc::new(store.clone()), None)))
                    .await?
            };
            let device = rcgen::generate_simple_self_signed(vec!["device.invalid".into()])?;
            Ok(Self { store, actor, invite, server_id, leaf, url, device, _dir: Some(dir) })
        }

        fn fingerprint(&self) -> String {
            URL_SAFE_NO_PAD.encode(Sha256::digest(self.device.cert.der()))
        }

        // Each attempt opens a fresh WebSocket and full mTLS handshake.
        async fn exchange(&self, case: Case) -> Result<String> {
            self.exchange_checked(case, async { Ok(()) }).await
        }

        async fn exchange_checked(
            &self,
            case: Case,
            before_approval: impl std::future::Future<Output = Result<()>>,
        ) -> Result<String> {
            tokio::pin!(before_approval);
            let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
            let der = self.device.cert.der();
            let wrong;
            let signer = if matches!(case, Case::WrongKey) {
                wrong = rcgen::KeyPair::generate()?;
                &wrong
            } else {
                &self.device.signing_key
            };
            let mut roots = RootCertStore::empty();
            roots.add(self.leaf.clone())?;
            let key = provider
                .key_provider
                .load_private_key(PrivatePkcs8KeyDer::from(signer.serialize_der()).into())?;
            let resolver = SingleCertAndKey::from(CertifiedKey::new(vec![der.clone()], key));
            let config = ClientConfig::builder_with_provider(provider.clone())
                .with_protocol_versions(&[&rustls::version::TLS13])?
                .with_root_certificates(roots)
                .with_client_cert_resolver(Arc::new(resolver));
            let mut client = ClientConnection::new(Arc::new(config), "connect.invalid".try_into()?)?;
            let (mut socket, _) = connect_async(&self.url).await?;
            socket.send(Frame::binary(der.to_vec())).await?;
            let claim = serde_json::json!({"type":"claim","server_id":self.server_id,
                "invite_id":self.invite.id,"secret":self.invite.secret,"name":"phone"});
            writeln!(client.writer(), "{claim}")?;
            if matches!(case, Case::WrongKey | Case::InvalidPoll) {
                writeln!(client.writer(), "{{}}")?;
            }
            let mut reply = String::new();
            let mut awaiting_claim = matches!(case, Case::Approve);
            timeout(Duration::from_secs(4), async {
                loop {
                    let mut flight = Vec::new();
                    while client.wants_write() {
                        client.write_tls(&mut flight)?;
                    }
                    for chunk in flight.chunks(257) {
                        socket.send(Frame::binary(chunk.to_vec())).await?;
                    }
                    match socket.next().await.transpose()? {
                        Some(Frame::Binary(bytes)) => {
                            let mut input = bytes.as_ref();
                            while !input.is_empty() {
                                assert!(client.read_tls(&mut input)? > 0);
                                let state = match client.process_new_packets() {
                                    Err(rustls::Error::AlertReceived(
                                        rustls::AlertDescription::DecryptError,
                                    )) if matches!(case, Case::WrongKey) => break,
                                    result => result?,
                                };
                                client
                                    .reader()
                                    .take(state.plaintext_bytes_to_read() as u64)
                                    .read_to_string(&mut reply)?;
                            }

                            if awaiting_claim && reply.contains('\n') {
                                assert!(matches!(
                                    serde_json::from_str::<Response>(&reply),
                                    Ok(Response::Claimed {})
                                ));
                                assert_eq!(self.store.sessions().await.len(), 1);
                                before_approval.as_mut().await?;
                                assert!(
                                    self.store
                                        .approve_connect_invite(
                                            self.actor,
                                            self.invite.id,
                                            &self.fingerprint()
                                        )
                                        .await?
                                );
                                reply.clear();
                                awaiting_claim = false;
                                client.writer().write_all(b"{\"type\":\"poll\"}\n")?;
                            }
                        }
                        Some(Frame::Close(None)) => break,
                        Some(Frame::Close(Some(c)))
                            if c.code
                                == tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode::Normal
                                && self._dir.is_none() =>
                        {
                            break;
                        }
                        _ => anyhow::bail!("unexpected frame"),
                    }
                }
                Ok::<_, anyhow::Error>(())
            })
            .await??;
            anyhow::ensure!(!awaiting_claim, "missing claim acknowledgement");
            Ok(reply)
        }
    }

    #[tokio::test]
    async fn remote_loopback_mtls_claim_approval_and_poll() -> Result<()> {
        let f = Fixture::with_relay(true).await?;
        let reply = f.exchange(Case::Approve).await?;
        assert!(matches!(
            serde_json::from_str::<Response>(&reply),
            Ok(Response::Paired { remote: Some(_), push: None, relay_origin: Some(origin), .. }) if origin == "https://relay.invalid"
        ));
        assert!(f.store.connect_invite(f.actor, f.invite.id).await?.is_none());
        Ok(())
    }

    #[tokio::test]
    async fn only_proven_key_can_claim_and_claim_is_not_approval() -> Result<()> {
        let f = Fixture::new().await?;
        assert!(f.exchange(Case::WrongKey).await?.is_empty());
        assert!(f.store.connect_invite(f.actor, f.invite.id).await?.unwrap().fingerprint.is_none());
        assert_eq!(f.store.sessions().await.len(), 1);
        let reply = f.exchange(Case::InvalidPoll).await?;
        assert!(reply == "{\"type\":\"claimed\"}\n{\"type\":\"error\"}\n");
        let stored = f.store.connect_invite(f.actor, f.invite.id).await?.unwrap();
        assert!(stored.fingerprint == Some(f.fingerprint()));
        assert_eq!(f.store.sessions().await.len(), 1);
        Ok(())
    }

    #[tokio::test]
    async fn loopback_mtls_approval_poll_replay_and_revocation() -> Result<()> {
        let f = Fixture::new().await?;
        let reply = f.exchange(Case::Approve).await?;
        let Ok(Response::Paired { session_id, token, .. }) = serde_json::from_str(&reply) else {
            anyhow::bail!("expected one paired response");
        };
        assert!(f.store.resolve(&token).await?.is_some_and(|s| s.id == session_id));
        assert!(f.store.connect_device(session_id, &f.fingerprint()).await?.is_some());
        assert_eq!(f.store.sessions().await.len(), 2);

        let replay = f.exchange(Case::Replay).await?;
        assert!(matches!(serde_json::from_str::<Response>(&replay), Ok(Response::Error {})));
        assert_eq!(f.store.sessions().await.len(), 2);
        assert!(f.store.resolve(&token).await?.is_some_and(|s| s.id == session_id));
        assert!(f.store.revoke_connect_device(f.actor, session_id).await?);
        assert!(f.store.resolve(&token).await?.is_none());
        assert!(f.store.connect_device(session_id, &f.fingerprint()).await?.is_none());
        assert_eq!(f.store.sessions().await.len(), 1);
        Ok(())
    }
}
