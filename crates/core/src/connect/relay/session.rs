//! One outbound M3 rendezvous. Registry owns issuance; activation owns peer
//! authentication, binary traffic and revocation after handoff.
use super::{LIMIT, Relay, ServerIdentity, Store, now, transport};
use futures::StreamExt;
use reqwest::{StatusCode, Upgraded, header::*};
use serde::Deserialize;
use sqlx::AnyPool;
use std::time::Duration;
use tokio::time::timeout;
use tokio_tungstenite::{
    WebSocketStream,
    tungstenite::{
        Message,
        handshake::{client::generate_key, derive_accept_key},
        protocol::{Role, WebSocketConfig},
    },
};
use uuid::Uuid;

type Socket = WebSocketStream<Upgraded>;

struct Target<'a> {
    pool: &'a AnyPool,
    owner: Uuid,
    server: Uuid,
    session: Uuid,
    device: Uuid,
}

impl ServerIdentity {
    /// Use an owner-scoped store and locally selected IDs, never peer input.
    /// The caller must bind activation to this same owner/session. Drop the
    /// future to cancel; a new call performs fresh checks and acquisition.
    pub(crate) async fn relay_session_once(
        &self,
        store: &Store,
        session: Uuid,
        device: Uuid,
        ready_wait: Duration,
    ) -> Option<Socket> {
        if self.push_only() {
            return None;
        }
        let target =
            Target { pool: &store.db.pool, owner: store.db.owner, server: self.server_id, session, device };
        target.once(self.active_relay()?, ready_wait).await
    }
}

impl Target<'_> {
    // A pending deletion is not a binding. Never load sealed push material.
    async fn authorized(&self) -> Option<()> {
        sqlx::query(
            "SELECT 1 FROM active_connect_remotes
            WHERE owner_id=$1 AND server_id=$2 AND session_id=$3 AND device_id=$4",
        )
        .bind(self.owner.to_string())
        .bind(self.server.to_string())
        .bind(self.session.to_string())
        .bind(self.device.to_string())
        .fetch_optional(self.pool)
        .await
        .ok()
        .flatten()
        .map(|_| ())
    }

    async fn once(&self, relay: &Relay, ready_wait: Duration) -> Option<Socket> {
        if self.session.is_nil() || self.server.is_nil() || self.device.is_nil() || ready_wait.is_zero() {
            return None;
        }
        let mut socket = timeout(LIMIT, async {
            self.authorized().await?;
            let credential = self.acquire(relay).await?;
            self.authorized().await?;
            self.upgrade(relay, credential).await
        })
        .await
        .ok()??;
        // TTL applies at admission, not while waiting for the device.
        match timeout(ready_wait, socket.next()).await.ok()??.ok()? {
            Message::Text(text) if text == "ready" => (),
            _ => return None,
        }
        timeout(LIMIT, self.authorized()).await.ok()??;
        Some(socket)
    }

    async fn acquire(&self, relay: &Relay) -> Option<Credential> {
        let mut response = relay
            .client
            .post(format!(
                "{}/v1/servers/{}/devices/{}/grants/relay/credentials/server",
                relay.origin, self.server, self.device
            ))
            .header(AUTHORIZATION, relay.auth.clone())
            .send()
            .await
            .ok()?;
        if response.status() != StatusCode::CREATED {
            return None;
        }
        let mut data = Vec::new();
        while let Some(chunk) = response.chunk().await.ok()? {
            if data.len() + chunk.len() > 1024 {
                return None;
            }
            data.extend_from_slice(&chunk);
        }
        let c: Credential = serde_json::from_slice(&data).ok()?;
        let id = Uuid::parse_str(&c.credential_id).ok()?;
        if id.get_version() != Some(uuid::Version::Random)
            || id.get_variant() != uuid::Variant::RFC4122
            || id.to_string() != c.credential_id
            || c.expires_at > now() + 120
            || c.bearer.len() != 64
            || !c.bearer.bytes().all(|b| b.is_ascii_hexdigit())
            || relay.auth.as_bytes().get(7..) == Some(c.bearer.as_bytes())
        {
            return None;
        }
        Some(c)
    }

    async fn upgrade(&self, relay: &Relay, c: Credential) -> Option<Socket> {
        if c.expires_at <= now() {
            return None;
        }
        let mut auth = HeaderValue::from_str(&format!("Bearer {}", c.bearer)).ok()?;
        auth.set_sensitive(true);
        let key = generate_key();
        // Relay's canonical HTTPS origin and HTTP/1-only, no-redirect,
        // no-retry client keep both requests on the configured authority.
        let response = relay
            .client
            .get(format!("{}/v1/relay/{}/{}/server", relay.origin, self.server, self.device))
            .header(AUTHORIZATION, auth)
            .header(CONNECTION, "Upgrade")
            .header(UPGRADE, "websocket")
            .header(SEC_WEBSOCKET_VERSION, "13")
            .header(SEC_WEBSOCKET_KEY, &key)
            .send()
            .await
            .ok()?;
        let headers = response.headers();
        let single = |name: HeaderName| {
            let mut values = headers.get_all(name).iter();
            let first = values.next()?;
            values.next().is_none().then_some(first.as_bytes())
        };
        if response.status() != StatusCode::SWITCHING_PROTOCOLS
            || !single(UPGRADE)?.eq_ignore_ascii_case(b"websocket")
            || !single(CONNECTION)?.eq_ignore_ascii_case(b"upgrade")
            || single(SEC_WEBSOCKET_ACCEPT)? != derive_accept_key(key.as_bytes()).as_bytes()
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
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Credential {
    credential_id: String,
    bearer: String,
    expires_at: u64,
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::{
        io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
        net::{TcpListener, TcpStream},
    };

    async fn fixture(store: &Store) -> Target<'_> {
        let session = store.create_session("remote only", None).await.unwrap().0.id;
        let fp = "A".repeat(43);
        assert!(store.register_connect_device(session, &fp, false, true).await.unwrap());
        let server = Uuid::new_v4();
        let device = Uuid::new_v4();
        assert!(store.save_connect_remote(session, &fp, server, device).await.unwrap());
        Target { pool: &store.db.pool, owner: store.db.owner, server, session, device }
    }
    async fn request(listener: &TcpListener, path: String, token: &str) -> (TcpStream, String) {
        let mut stream = BufReader::new(listener.accept().await.unwrap().0);
        let mut line = String::new();
        stream.read_line(&mut line).await.unwrap();
        assert!(line == format!("{path} HTTP/1.1\r\n"));
        let mut key = String::new();
        let mut auth = 0;
        loop {
            line.clear();
            assert!(stream.read_line(&mut line).await.unwrap() > 0);
            if line == "\r\n" {
                break;
            }
            let (name, value) = line.trim().split_once(": ").unwrap();
            match name.to_ascii_lowercase().as_str() {
                "authorization" => {
                    assert!(value == format!("Bearer {token}"));
                    auth += 1;
                }
                "sec-websocket-key" => key = value.into(),
                "sec-websocket-protocol" => panic!("unexpected subprotocol"),
                _ => (),
            }
        }
        assert_eq!(auth, 1);
        (stream.into_inner(), key)
    }
    async fn run(case: &str, limit: Duration) {
        let dir = tempfile::tempdir().unwrap();
        let url = unum_test_db::for_path(&dir.path().join("relay.db")).await.unwrap();
        let store = Store::new(crate::db::Db::connect(&url).await.unwrap());
        let pool = store.db.pool.clone();
        let t = fixture(&store).await;
        // Measure the network contract, not unrelated migration contention.
        timeout(limit, exercise(case, pool, t)).await.unwrap_or_else(|_| panic!("{case}"));
    }
    async fn exercise(case: &str, pool: AnyPool, t: Target<'_>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let management = "a".repeat(64);
        let relay = Relay::configured(&origin, &management).unwrap();
        let Target { server, device, .. } = t;
        if case == "binding" {
            for bad in [
                Target { owner: Uuid::new_v4(), ..t },
                Target { session: Uuid::new_v4(), ..t },
                Target { device: Uuid::new_v4(), ..t },
                Target { server: Uuid::new_v4(), ..t },
            ] {
                assert!(bad.once(&relay, LIMIT).await.is_none());
            }
            sqlx::query("UPDATE connect_devices SET remote=0").execute(&pool).await.unwrap();
            assert!(t.once(&relay, LIMIT).await.is_none());
        } else {
            let mock = async {
                let (mut post, _) = request(
                    &listener,
                    format!("POST /v1/servers/{server}/devices/{device}/grants/relay/credentials/server"),
                    &management,
                )
                .await;
                let redirect = format!(
                    "HTTP/1.1 307 Temporary Redirect\r\nLocation: {origin}/unexpected\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                );
                if case == "post_redirect" {
                    post.write_all(redirect.as_bytes()).await.unwrap();
                    return;
                }
                let token = "b".repeat(64);
                let data=serde_json::json!({"bearer":token,"credentialId":Uuid::new_v4(),"expiresAt":if case=="expired" {now()} else {now()+120}}).to_string();
                post.write_all(
                    format!(
                        "HTTP/1.1 201 Created\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{data}",
                        data.len()
                    )
                    .as_bytes(),
                )
                .await
                .unwrap();
                if case == "expired" {
                    return;
                }
                let (mut ws, key) =
                    request(&listener, format!("GET /v1/relay/{server}/{device}/server"), &token).await;
                if case == "get_redirect" {
                    ws.write_all(redirect.as_bytes()).await.unwrap();
                    return;
                }
                assert!(!key.is_empty());
                let accept =
                    if case == "bad_accept" { String::new() } else { derive_accept_key(key.as_bytes()) };
                let mut reply=format!("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: {accept}\r\n\r\n").into_bytes();
                if case == "revoked" {
                    sqlx::query("DELETE FROM sessions").execute(&pool).await.unwrap();
                }
                reply.extend_from_slice(match case {
                    "binary" => &b"\x82\x05ready"[..],
                    "wrong" => b"\x81\x05READY",
                    _ => b"\x81\x05ready\x82\x02ok",
                });
                ws.write_all(&reply).await.unwrap();
            };
            let (socket, ()) = tokio::join!(t.once(&relay, LIMIT), mock);
            if case == "success" {
                assert!(
                    matches!(socket.unwrap().next().await,Some(Ok(Message::Binary(data))) if data.as_ref()==b"ok")
                );
            } else {
                assert!(socket.is_none(), "{case}");
            }
        }
        assert!(timeout(Duration::from_millis(10), listener.accept()).await.is_err());
    }
    #[tokio::test]
    async fn loopback_handoff() {
        run("success", LIMIT).await;
    }
    #[tokio::test]
    async fn loopback_denials() {
        for case in [
            "binding",
            "expired",
            "post_redirect",
            "get_redirect",
            "bad_accept",
            "wrong",
            "binary",
            "revoked",
        ] {
            run(case, Duration::from_secs(3)).await;
        }
    }
}
