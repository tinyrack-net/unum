//! One socket table per runtime invocation. Only handles cross the worker boundary.
use crate::{SecretKind, Vault, store::Opened, tls_origin};
use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde::Deserialize;
use serde_json::Value;
use std::{
    collections::HashMap,
    net::{IpAddr, Ipv4Addr},
    sync::Arc,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader},
    net::{TcpStream, lookup_host},
};
use tokio_rustls::{
    TlsConnector,
    client::TlsStream,
    rustls::{self, RootCertStore, pki_types::ServerName},
};
use uuid::Uuid;
use zeroize::Zeroizing;

#[derive(Default)]
pub struct Sockets {
    next: u64,
    open: HashMap<u64, Socket>,
    #[cfg(test)]
    fixture: Option<(std::net::SocketAddr, RootCertStore)>,
}

enum Socket {
    Plain(BufReader<TcpStream>, String, u16),
    Tls(BufReader<Box<TlsStream<TcpStream>>>, String),
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase", deny_unknown_fields)]
enum Request {
    Connect { hostname: String, port: u16, tls: bool },
    Read { id: u64, n: Option<usize> },
    ReadExactly { id: u64, n: usize },
    ReadLine { id: u64, n: Option<usize> },
    Write { id: u64, data: Data },
    StartTls { id: u64 },
    Close { id: u64 },
}

#[derive(Deserialize)]
#[serde(untagged, deny_unknown_fields)]
enum Data {
    Text(String),
    Parts(Vec<Data>),
    Binary { binary: String },
    Base64 { base64: Box<Data> },
    Hex { hex: Box<Data> },
    Field { credential: Uuid, field: String },
}

// Bound expansion (including nested encodings) against the IPC frame before
// opening any secrets. Charge a fixed field envelope, never its actual length.
const FRAME: usize = 16 * 1024 * 1024;
const FIELD: usize = 64 * 1024;
impl Data {
    fn check(&self, ids: &mut Vec<Uuid>) -> Result<usize> {
        let size = match self {
            Self::Text(s) => s.len(),
            Self::Parts(parts) => {
                let mut size = 0;
                for p in parts {
                    size += p.check(ids)?;
                    ensure!(size <= FRAME, "write too large");
                }
                size
            }
            Self::Binary { binary } => STANDARD.decode(binary)?.len(),
            Self::Base64 { base64 } => base64.check(ids)?.div_ceil(3) * 4,
            Self::Hex { hex } => hex.check(ids)? * 2,
            Self::Field { credential, .. } => {
                if !ids.contains(credential) {
                    ids.push(*credential);
                }
                FIELD
            }
        };
        ensure!(size <= FRAME, "write too large");
        Ok(size)
    }

    fn render(&self, fields: &HashMap<Uuid, Opened>, out: &mut Vec<u8>) -> Result<()> {
        match self {
            Self::Text(s) => out.extend(s.as_bytes()),
            Self::Parts(parts) => {
                for p in parts {
                    p.render(fields, out)?;
                }
            }
            Self::Binary { binary } => STANDARD.decode_vec(binary, out)?,
            Self::Base64 { base64: inner } | Self::Hex { hex: inner } => {
                let mut bytes = Zeroizing::new(Vec::new());
                inner.render(fields, &mut bytes)?;
                let encoded = Zeroizing::new(if matches!(self, Self::Hex { .. }) {
                    hex::encode(&*bytes)
                } else {
                    STANDARD.encode(&*bytes)
                });
                out.extend(encoded.as_bytes());
            }
            Self::Field { credential, field } => {
                let value = fields[credential]
                    .fields
                    .get(field)
                    .filter(|v| v.len() <= FIELD)
                    .context("credential unavailable")?;
                out.extend(value.as_bytes());
            }
        }
        Ok(())
    }
}

impl Request {
    fn parse(args: &Value) -> Result<(Self, Vec<Uuid>)> {
        let request = Self::deserialize(args)?;
        let mut ids = Vec::new();
        match &request {
            Self::Connect { hostname, port, .. } => {
                tls_origin(hostname, *port)?;
            }
            Self::Write { data, .. } => {
                data.check(&mut ids)?;
            }
            Self::Read { n: Some(n), .. }
            | Self::ReadExactly { n, .. }
            | Self::ReadLine { n: Some(n), .. } => {
                ensure!((1..=2 * 1024 * 1024).contains(n), "invalid read size");
            }
            _ => {}
        }
        Ok((request, ids))
    }
}

impl Sockets {
    /// Host-side endpoint, never a destination supplied by a write request.
    pub fn endpoint(&self, id: u64) -> Result<String> {
        match self.open.get(&id).context("socket closed")? {
            Socket::Tls(_, origin) => Ok(origin.clone()),
            Socket::Plain(_, host, port) => Ok(tls_origin(host, *port)?.replacen("tls:", "tcp:", 1)),
        }
    }

    /// Use the execution parser for authorization, including nested encodings.
    pub fn credentials(args: &Value) -> Result<Vec<Uuid>> {
        Ok(Request::parse(args)?.1)
    }

    async fn connect(&self, host: &str, port: u16) -> Result<TcpStream> {
        #[cfg(test)]
        if let Some((addr, _)) = &self.fixture {
            return Ok(TcpStream::connect(addr).await?);
        }
        let addr = lookup_host((host, port))
            .await?
            .find(|a| matches!(a.ip(), IpAddr::V4(ip) if public(ip)))
            .context("network destination unavailable")?;
        Ok(TcpStream::connect(addr).await?)
    }

    async fn upgrade(&self, stream: TcpStream, host: String, port: u16) -> Result<Socket> {
        let origin = tls_origin(&host, port)?;
        let roots = RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
        #[cfg(test)]
        let roots = self.fixture.as_ref().map_or(roots, |(_, r)| r.clone());
        let config = rustls::ClientConfig::builder_with_provider(Arc::new(
            rustls::crypto::aws_lc_rs::default_provider(),
        ))
        .with_safe_default_protocol_versions()?
        .with_root_certificates(roots)
        .with_no_client_auth();
        let stream =
            TlsConnector::from(Arc::new(config)).connect(ServerName::try_from(host)?, stream).await?;
        Ok(Socket::Tls(BufReader::new(Box::new(stream)), origin))
    }

    /// Capsule host supplies the destination checked against the owner-approved
    /// binding. Never accept that destination from the script frame itself.
    pub async fn call_authorized(&mut self, vault: &Vault, args: Value, approved: &str) -> Result<Value> {
        let (req, ids) = Request::parse(&args)?;
        let id = match req {
            Request::Connect { hostname, port, tls } => {
                let stream = self.connect(&hostname, port).await?;
                let socket = if tls {
                    self.upgrade(stream, hostname, port).await?
                } else {
                    Socket::Plain(BufReader::new(stream), hostname, port)
                };
                self.next += 1;
                self.open.insert(self.next, socket);
                return Ok(self.next.into());
            }
            Request::StartTls { id } => {
                // Fail closed on cancellation, stray plaintext or handshake failure.
                let Some(Socket::Plain(reader, host, port)) = self.open.remove(&id) else {
                    bail!("expected plaintext socket")
                };
                ensure!(reader.buffer().is_empty(), "unread plaintext before STARTTLS");
                let socket = self.upgrade(reader.into_inner(), host, port).await?;
                self.open.insert(id, socket);
                return Ok(Value::Null);
            }
            Request::Close { id } => {
                match self.open.remove(&id).context("socket closed")? {
                    Socket::Plain(mut s, ..) => s.shutdown().await?,
                    Socket::Tls(mut s, _) => s.shutdown().await?,
                }
                return Ok(Value::Null);
            }
            Request::Read { id, .. }
            | Request::ReadExactly { id, .. }
            | Request::ReadLine { id, .. }
            | Request::Write { id, .. } => id,
        };
        let socket = self.open.get_mut(&id).context("socket closed")?;
        let mut fields = HashMap::new();
        for key in ids {
            let Socket::Tls(_, origin) = socket else { bail!("credentials require TLS") };
            let secret = vault
                .0
                .store
                .open(key)
                .await?
                .filter(|s| approved == origin && matches!(s.kind, SecretKind::Login | SecretKind::ApiToken))
                .context("credential unavailable")?;
            vault.0.store.record_use(key, "net", origin).await?;
            fields.insert(key, secret);
        }
        match socket {
            Socket::Plain(s, ..) => exchange(s, req, fields).await,
            Socket::Tls(s, _) => exchange(s, req, fields).await,
        }
    }
}

async fn exchange<S: AsyncRead + AsyncWrite + Unpin>(
    s: &mut BufReader<S>,
    req: Request,
    fields: HashMap<Uuid, Opened>,
) -> Result<Value> {
    match req {
        Request::Write { data, .. } => {
            let mut bytes = Zeroizing::new(Vec::new());
            data.render(&fields, &mut bytes)?;
            s.write_all(&bytes).await?;
            s.flush().await?;
            Ok(Value::Null)
        }
        Request::ReadLine { n, .. } => {
            let limit = n.unwrap_or(64 * 1024);
            let mut line = Vec::new();
            if s.take(limit as u64 + 1).read_until(b'\n', &mut line).await? == 0 {
                return Ok(Value::Null);
            }
            ensure!(line.len() <= limit, "line too long");
            if line.last() == Some(&b'\n') {
                line.pop();
                if line.last() == Some(&b'\r') {
                    line.pop();
                }
            }
            Ok(std::str::from_utf8(&line)?.into())
        }
        Request::Read { n, .. } => {
            let mut bytes = vec![0; n.unwrap_or(64 * 1024)];
            let count = s.read(&mut bytes).await?;
            if count == 0 {
                return Ok(Value::Null);
            }
            Ok(STANDARD.encode(&bytes[..count]).into())
        }
        Request::ReadExactly { n, .. } => {
            if s.fill_buf().await?.is_empty() {
                return Ok(Value::Null);
            }
            let mut bytes = vec![0; n];
            s.read_exact(&mut bytes).await?;
            Ok(STANDARD.encode(bytes).into())
        }
        _ => unreachable!(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{App, Sealer, Store};
    use serde_json::json;
    use tokio::net::TcpListener;
    use tokio_rustls::TlsAcceptor;

    async fn vault() -> Result<Vault> {
        Ok(Vault(Arc::new(App {
            store: Store::connect(&unum_test_db::fresh().await?, Sealer::new([3; 32])).await?,
            http: Default::default(),
            llm: Default::default(),
            flows: Default::default(),
            providers: Default::default(),
            refreshing: Default::default(),
            profiles: Default::default(),
        })))
    }

    async fn fixture() -> Result<(Sockets, TcpListener, TlsAcceptor)> {
        let listener = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 0)).await?;
        let pair = rcgen::generate_simple_self_signed(vec!["mail.example".into()])?;
        let mut roots = RootCertStore::empty();
        roots.add(pair.cert.der().clone())?;
        let config = rustls::ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::aws_lc_rs::default_provider(),
        ))
        .with_safe_default_protocol_versions()?
        .with_no_client_auth()
        .with_single_cert(
            vec![pair.cert.into()],
            rustls::pki_types::PrivatePkcs8KeyDer::from(pair.signing_key.serialize_der()).into(),
        )?;
        let table = Sockets { fixture: Some((listener.local_addr()?, roots)), ..Default::default() };
        Ok((table, listener, TlsAcceptor::from(Arc::new(config))))
    }

    #[tokio::test]
    async fn tls_and_starttls() -> Result<()> {
        let v = vault().await?;
        let fields = [("password".into(), "fixture".into())].into();
        let key =
            v.0.store
                .create(SecretKind::Login, "test", Some("tls://mail.example:1234"), &[], &fields)
                .await?
                .id;
        let write = json!({"op":"write","id":1,"data":["a",{"binary":"/w=="},{"base64":[{"credential":key,"field":"password"}]},{"hex":{"credential":key,"field":"password"}}]});
        assert_eq!(Sockets::credentials(&write)?, [key]);
        for direct in [true, false] {
            let (mut table, listener, acceptor) = fixture().await?;
            let server = tokio::spawn(async move {
                let (mut tcp, _) = listener.accept().await?;
                if !direct {
                    let mut command = [0; 8];
                    tcp.read_exact(&mut command).await?;
                    assert_eq!(&command, b"STARTTLS");
                    tcp.write_all(b"ready\r\n").await?;
                }
                let mut tls = acceptor.accept(tcp).await?;
                let expected = b"a\xffZml4dHVyZQ==66697874757265";
                let mut bytes = vec![0; expected.len()];
                tls.read_exact(&mut bytes).await?;
                assert_eq!(bytes, expected);
                tls.write_all(b"ok\n\x00\x01\xff").await?;
                tls.shutdown().await
            });
            assert_eq!(
                table
                    .call_authorized(
                        &v,
                        json!({"op":"connect","hostname":"Mail.Example","port":1234,"tls":direct}),
                        "tls://mail.example:1234"
                    )
                    .await?,
                1
            );
            if !direct {
                assert!(table.call_authorized(&v, write.clone(), "tls://mail.example:1234").await.is_err());
                table
                    .call_authorized(
                        &v,
                        json!({"op":"write","id":1,"data":"STARTTLS"}),
                        "tls://mail.example:1234",
                    )
                    .await?;
                assert_eq!(
                    table
                        .call_authorized(&v, json!({"op":"readLine","id":1}), "tls://mail.example:1234")
                        .await?,
                    "ready"
                );
                table.call_authorized(&v, json!({"op":"startTls","id":1}), "tls://mail.example:1234").await?;
            }
            let oauth = v.0.store.create(SecretKind::OAuth, "invalid", None, &[], &fields).await?.id;
            assert!(
                table
                    .call_authorized(
                        &v,
                        json!({"op":"write","id":1,"data":[{"credential":oauth,"field":"password"}]}),
                        "tls://mail.example:1234"
                    )
                    .await
                    .is_err()
            );
            assert!(table.call_authorized(&v, write.clone(), "tls://other.example:1234").await.is_err());
            let generic = v.0.store.create(SecretKind::Login, "generic", None, &[], &fields).await?.id;
            let authorized = json!({"op":"write","id":1,"data":["a",{"binary":"/w=="},{"base64":[{"credential":generic,"field":"password"}]},{"hex":{"credential":generic,"field":"password"}}]});
            assert_eq!(table.call_authorized(&v, authorized, "tls://mail.example:1234").await?, Value::Null);
            assert_eq!(
                table.call_authorized(&v, json!({"op":"readLine","id":1}), "tls://mail.example:1234").await?,
                "ok"
            );
            assert_eq!(
                table
                    .call_authorized(&v, json!({"op":"readExactly","id":1,"n":2}), "tls://mail.example:1234")
                    .await?,
                "AAE="
            );
            assert_eq!(
                table.call_authorized(&v, json!({"op":"read","id":1}), "tls://mail.example:1234").await?,
                "/w=="
            );
            assert_eq!(
                table.call_authorized(&v, json!({"op":"readLine","id":1}), "tls://mail.example:1234").await?,
                Value::Null
            );
            table.call_authorized(&v, json!({"op":"close","id":1}), "tls://mail.example:1234").await?;
            assert!(table.call_authorized(&v, write.clone(), "tls://mail.example:1234").await.is_err());
            server.await??;
        }
        Ok(())
    }

    #[tokio::test]
    async fn starttls_fails_closed() -> Result<()> {
        let v = vault().await?;
        let (mut table, listener, acceptor) = fixture().await?;
        table
            .call_authorized(
                &v,
                json!({"op":"connect","hostname":"wrong.example","port":1234,"tls":false}),
                "tls://mail.example:1234",
            )
            .await?;
        let (tcp, _) = listener.accept().await?;
        let server = tokio::spawn(async move { acceptor.accept(tcp).await });
        assert!(
            table
                .call_authorized(&v, json!({"op":"startTls","id":1}), "tls://mail.example:1234")
                .await
                .is_err()
        );
        assert!(table.open.is_empty());
        assert!(server.await?.is_err());
        table
            .call_authorized(
                &v,
                json!({"op":"connect","hostname":"mail.example","port":1234,"tls":false}),
                "tls://mail.example:1234",
            )
            .await?;
        let (mut tcp, _) = listener.accept().await?;
        tcp.write_all(b"plaintext").await?;
        let Some(Socket::Plain(reader, ..)) = table.open.get_mut(&2) else { panic!() };
        reader.fill_buf().await?;
        assert!(
            table
                .call_authorized(&v, json!({"op":"startTls","id":2}), "tls://mail.example:1234")
                .await
                .is_err()
        );
        assert!(table.open.is_empty());
        Ok(())
    }

    #[test]
    fn rejects_ambiguous_data_and_oversized_frames() {
        for data in [
            json!({"binary":"!"}),
            json!({"hex":"x","base64":"y"}),
            json!({"credential":Uuid::nil(),"field":"x","binary":""}),
        ] {
            assert!(Sockets::credentials(&json!({"op":"write","id":1,"data":data})).is_err());
        }
        let mut data = json!({"credential":Uuid::nil(),"field":"x"});
        for _ in 0..9 {
            data = json!({"hex":data});
        }
        assert!(Sockets::credentials(&json!({"op":"write","id":1,"data":data})).is_err());
        assert!(Sockets::credentials(&json!({"op":"read","id":1,"n":usize::MAX})).is_err());
    }
}

fn public(ip: Ipv4Addr) -> bool {
    !matches!(
        ip.octets(),
        [0 | 10 | 127 | 224..=255, ..]
            | [100, 64..=127, ..]
            | [169, 254, ..]
            | [172, 16..=31, ..]
            | [192, 0 | 168, ..]
            | [192, 88, 99, _]
            | [198, 18 | 19, ..]
            | [198, 51, 100, _]
            | [203, 0, 113, _]
    )
}
#[test]
fn blocks_non_public_targets() {
    for addr in
        ["127.0.0.1", "10.0.0.1", "169.254.169.254", "100.64.1.1", "192.168.0.1", "172.31.0.1", "224.0.0.1"]
    {
        assert!(!public(addr.parse().unwrap()));
    }
}
