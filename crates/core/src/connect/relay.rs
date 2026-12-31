//! Explicit manual or verified automatic central registration. The management bearer never enters the invitation.
use super::{ServerIdentity, transport};
use crate::store::{Store, now};
use anyhow::{Result, anyhow, ensure};
use reqwest::{Client, Method, StatusCode, header::*, redirect::Policy};
use std::{collections::HashMap, path::Path, sync::Mutex, time::Duration};
use tokio::{sync::oneshot, time::timeout};
use tokio_tungstenite::{
    WebSocketStream,
    tungstenite::{
        handshake::{client::generate_key, derive_accept_key},
        protocol::{Role, WebSocketConfig},
    },
};
use uuid::Uuid;

pub(super) mod enroll;
pub(super) mod push;
mod session;

const LIMIT: Duration = Duration::from_secs(10);

pub(super) struct Relay {
    client: Client,
    origin: String,
    auth: HeaderValue,
    tasks: Mutex<Option<tokio::task::JoinSet<()>>>,
    waiting: Mutex<HashMap<Uuid, (bool, oneshot::Sender<()>)>>,
}

impl Relay {
    // Pairing and its enrollment may outlive the HTTP request or socket, never
    // the generation. Close admission before draining (including child races).
    pub(super) fn spawn(&self, task: impl Future<Output = ()> + Send + 'static) -> bool {
        let mut guard = self.tasks.lock().unwrap();
        let Some(tasks) = guard.as_mut() else { return false };
        while tasks.try_join_next().is_some() {}
        tasks.spawn(task);
        true
    }

    // Only the remote pairing task set is drained. The shared HTTP client and
    // verified registration continue serving notification subscriptions.
    pub(super) fn cancel_push_pairings(&self) {
        self.waiting.lock().unwrap().retain(|_, (push, _)| !*push);
    }

    pub(super) fn resume_pairing(&self) {
        self.tasks.lock().unwrap().get_or_insert_with(Default::default);
    }

    pub(super) async fn shutdown(&self) {
        let tasks = self.tasks.lock().unwrap().take();
        if let Some(mut tasks) = tasks {
            tasks.shutdown().await;
        }
        self.waiting.lock().unwrap().clear();
    }

    pub(super) fn load(origin: &str, file: &Path) -> Result<Self> {
        let invalid = || anyhow!("invalid Connect management configuration");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            ensure!(
                file.metadata().map_err(|_| invalid())?.permissions().mode() & 0o077 == 0,
                "Connect management file must be private"
            );
        }
        // On Windows the operator supplies an ACL-protected secret file.
        use std::io::Read;
        let mut data = String::new();
        std::fs::File::open(file)
            .and_then(|f| f.take(67).read_to_string(&mut data))
            .map_err(|_| invalid())?;
        let token = data.strip_suffix("\r\n").or_else(|| data.strip_suffix('\n')).unwrap_or(&data);
        ensure!(
            token.len() == 64 && token.bytes().all(|b| b.is_ascii_hexdigit()),
            "invalid Connect management configuration"
        );
        Self::configured(origin, token)
    }

    pub(super) fn configured(origin: &str, token: &str) -> Result<Self> {
        let invalid = || anyhow!("invalid Connect management configuration");
        let bearer = zeroize::Zeroizing::new(format!("Bearer {token}"));
        let mut auth = HeaderValue::from_str(&bearer).map_err(|_| invalid())?;
        auth.set_sensitive(true);
        let client = Client::builder()
            .http1_only()
            .no_proxy()
            .redirect(Policy::none())
            .retry(reqwest::retry::never())
            .build()
            .map_err(|_| invalid())?;
        Ok(Self {
            client,
            auth,
            origin: origin.trim_end_matches('/').to_owned(),
            waiting: Mutex::default(),
            tasks: Mutex::new(Some(Default::default())),
        })
    }

    pub(super) fn broker_request(
        &self,
        method: Method,
        server: Uuid,
        device: Uuid,
    ) -> reqwest::RequestBuilder {
        let action = if method == Method::POST { "send" } else { "registration" };
        self.client
            .request(method, format!("{}/v2/push/{server}/{device}/{action}", self.origin))
            .header(AUTHORIZATION, self.auth.clone())
            .header(CACHE_CONTROL, "no-store")
            .timeout(LIMIT)
    }

    pub(super) fn registration_request(&self, method: Method, server: Uuid) -> reqwest::RequestBuilder {
        self.client
            .request(method, format!("{}/v1/registrations/{server}", self.origin))
            .header(AUTHORIZATION, self.auth.clone())
            .header(CACHE_CONTROL, "no-store")
            .timeout(LIMIT)
    }

    fn management(&self, method: Method, server: Uuid, id: Uuid) -> reqwest::RequestBuilder {
        self.client
            .request(method, format!("{}/v1/servers/{server}/pairings/{id}", self.origin))
            .header(AUTHORIZATION, self.auth.clone())
    }
}

impl ServerIdentity {
    pub(crate) async fn cancel_remote(&self, id: Uuid) -> bool {
        if self.push_only() {
            return false;
        }
        let Some(relay) = self.active_relay() else { return false };
        relay.waiting.lock().unwrap().remove(&id);
        matches!(timeout(LIMIT,relay.management(Method::DELETE,self.server_id,id).send()).await, Ok(Ok(response)) if response.status()==StatusCode::NO_CONTENT)
    }

    pub(crate) async fn start_remote(&self, store: &Store, id: Uuid, expires: u64, push: bool) -> bool {
        if self.push_only() || (push && !self.registration_allows_push()) {
            return false;
        }
        let Some(relay) = self.active_relay() else { return false };
        let server = self.server_id;
        let setup = async {
            let response = relay.management(Method::POST, server, id).send().await.ok()?;
            if response.status() != StatusCode::CREATED {
                return None;
            }
            // Perform the HTTP/1.1 upgrade on the same verified HTTPS client. No
            // redirects, forwarded credentials or raw handshake debug logging.
            let key = generate_key();
            let response = relay
                .client
                .get(format!("{}/v1/pair/{server}/{id}/server", relay.origin))
                .header(AUTHORIZATION, relay.auth.clone())
                .header(CONNECTION, "Upgrade")
                .header(UPGRADE, "websocket")
                .header(SEC_WEBSOCKET_VERSION, "13")
                .header(SEC_WEBSOCKET_KEY, &key)
                .send()
                .await
                .ok()?;
            let headers = response.headers();
            if response.status() != StatusCode::SWITCHING_PROTOCOLS
                || !headers.get(UPGRADE)?.as_bytes().eq_ignore_ascii_case(b"websocket")
                || !headers.get(CONNECTION)?.as_bytes().eq_ignore_ascii_case(b"upgrade")
                || headers.get(SEC_WEBSOCKET_ACCEPT)?.as_bytes()
                    != derive_accept_key(key.as_bytes()).as_bytes()
                || headers.contains_key(SEC_WEBSOCKET_EXTENSIONS)
                || headers.contains_key(SEC_WEBSOCKET_PROTOCOL)
            {
                return None;
            }
            let stream = response.upgrade().await.ok()?;
            let max = transport::MAX_MESSAGE;
            let config = WebSocketConfig::default()
                .write_buffer_size(0)
                .max_write_buffer_size(max * 2)
                .max_message_size(Some(max))
                .max_frame_size(Some(max));
            Some(WebSocketStream::from_raw_socket(stream, Role::Client, Some(config)).await)
        };
        let Ok(Some(socket)) = timeout(LIMIT, setup).await else { return false };
        let (stop, stopped) = oneshot::channel();
        relay.waiting.lock().unwrap().insert(id, (push, stop));
        let identity = self.clone();
        let store = store.clone();
        relay.spawn(async move {
            tokio::select! {
                _=stopped=>(),
                _=tokio::time::sleep(Duration::from_secs(expires.saturating_sub(now())))=>(),
                _=transport::outbound(socket,&identity,&store,id)=>(),
            }
            identity.active_relay().unwrap().waiting.lock().unwrap().remove(&id);
        })
    }
}

#[cfg(test)]
impl ServerIdentity {
    // Unlike the file-loading fixture, never persist the ephemeral management secret.
    pub(crate) fn loopback_relay_transport(&mut self, port: u16, token: &str) -> Result<()> {
        self.relay = Some(Relay::configured(&format!("http://127.0.0.1:{port}"), token)?.into());
        Ok(())
    }

    pub(crate) fn mock_relay(&mut self, address: std::net::SocketAddr, token: &str) -> Result<()> {
        use std::io::Write;
        ensure!(address.ip().is_loopback());
        let mut file = tempfile::NamedTempFile::new()?;
        writeln!(file, "{token}")?;
        self.relay = Some(std::sync::Arc::new(Relay::load(&format!("http://{address}"), file.path())?));
        self.relay_url = Some("https://relay.invalid".into());
        Ok(())
    }
}

#[cfg(test)]
impl ServerIdentity {
    pub(crate) async fn miniflare(port: u16) -> Result<(Self, rustls::pki_types::CertificateDer<'static>)> {
        let origin = format!("http://127.0.0.1:{port}");
        let client = Client::builder()
            .http1_only()
            .no_proxy()
            .redirect(Policy::none())
            .retry(reqwest::retry::never())
            .connect_timeout(LIMIT)
            .build()?;
        let response = client.post(format!("{origin}/v1/servers")).send().await?;
        ensure!(response.status() == StatusCode::CREATED);
        let data: serde_json::Value = response.json().await?;
        let server_id = Uuid::parse_str(data["serverId"].as_str().unwrap())?;
        let token = data["managementBearer"].as_str().unwrap();
        ensure!(token.len() == 64 && token.bytes().all(|b| b.is_ascii_hexdigit()), "invalid registration");
        let mut auth = HeaderValue::from_str(&format!("Bearer {token}"))?;
        auth.set_sensitive(true);
        let probe = format!("{origin}/v1/servers/{server_id}/pairings/{}", Uuid::new_v4());
        ensure!(client.post(probe).send().await?.status() == StatusCode::UNAUTHORIZED);
        let pair = rcgen::generate_simple_self_signed(vec!["connect.invalid".into()])?;
        let leaf = pair.cert.der().clone();
        let tls = rustls::ServerConfig::builder_with_provider(std::sync::Arc::new(
            rustls::crypto::aws_lc_rs::default_provider(),
        ))
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .with_no_client_auth()
        .with_single_cert(
            vec![leaf.clone()],
            rustls::pki_types::PrivatePkcs8KeyDer::from(pair.signing_key.serialize_der()).into(),
        )?;
        use base64::Engine;
        use sha2::Digest;
        Ok((
            Self {
                server_id,
                tls: tls.into(),
                direct_url: None,
                fingerprint: base64::engine::general_purpose::URL_SAFE_NO_PAD
                    .encode(sha2::Sha256::digest(&leaf)),
                relay_url: Some("https://relay.invalid".into()),
                protection: None,
                registration: None,
                relay: Some(
                    Relay {
                        client,
                        origin,
                        auth,
                        waiting: Mutex::default(),
                        tasks: Mutex::new(Some(Default::default())),
                    }
                    .into(),
                ),
            },
            leaf,
        ))
    }
}
