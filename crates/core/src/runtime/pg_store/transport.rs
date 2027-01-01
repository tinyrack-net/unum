//! Private peer sockets and certificate-verified server connections.
use super::*;
use base64::{Engine, engine::general_purpose::STANDARD};
use ring::{digest, hmac, pbkdf2};
use sqlx::postgres::PgSslMode;
use std::{net::IpAddr, num::NonZeroU32, sync::Arc};
#[derive(Clone)]
enum Endpoint {
    Peer(std::path::PathBuf),
    Tls { key: Arc<hmac::Key>, host: String, addr: Option<IpAddr>, ca: std::path::PathBuf },
}
#[derive(Clone)]
pub(super) struct Config {
    endpoint: Endpoint,
    pub(super) port: u16,
    pub(super) database: String,
}
static ACTIVE: std::sync::OnceLock<Config> = std::sync::OnceLock::new();
impl Config {
    #[cfg(all(test, unix))]
    pub(super) fn tls_lab(port: u16, host: &str, ca: std::path::PathBuf, key: &[u8; 32]) -> Self {
        Self {
            endpoint: Endpoint::Tls {
                key: Arc::new(hmac::Key::new(hmac::HMAC_SHA256, key)),
                host: host.into(),
                addr: Some(std::net::Ipv4Addr::LOCALHOST.into()),
                ca,
            },
            port,
            database: "lab".into(),
        }
    }
    pub(super) fn configure(url: &str, key_file: Option<&std::path::Path>) -> Result<()> {
        let parsed = url
            .parse::<sqlx::postgres::PgConnectOptions>()
            .map_err(|_| anyhow::anyhow!("invalid Core endpoint"))?;
        ensure!(parsed.get_username() == "core", "expected restricted core login");
        let port = parsed.get_port();
        let database = parsed.get_database().context("missing database")?.to_owned();
        let endpoint = if let Some(path) = parsed.get_socket() {
            ensure!(path.is_absolute() && key_file.is_none(), "invalid peer socket configuration");
            Endpoint::Peer(path.clone())
        } else {
            let url = reqwest::Url::parse(url).map_err(|_| anyhow::anyhow!("invalid database URL"))?;
            ensure!(
                matches!(parsed.get_ssl_mode(), PgSslMode::VerifyFull)
                    && url.query_pairs().any(|(k, v)| k == "sslmode" && v == "verify-full"),
                "network Core database requires sslmode=verify-full"
            );
            let mut addr = None;
            let mut ca = None;
            for (k, v) in url.query_pairs() {
                match k.as_ref() {
                    "sslrootcert" => {
                        ensure!(ca.is_none(), "duplicate root certificate");
                        ca = Some(std::path::PathBuf::from(v.as_ref()));
                    }
                    "hostaddr" => {
                        ensure!(addr.is_none(), "duplicate host address");
                        addr = Some(v.parse::<IpAddr>().context("invalid address")?);
                    }
                    "host" | "port" | "user" | "password" | "options" => {
                        anyhow::bail!("unexpected PostgreSQL connection override")
                    }
                    _ => {}
                }
            }
            let ca = ca.context("Core requires sslrootcert")?;
            ensure!(ca.is_absolute() && ca.is_file(), "invalid root certificate path");
            let file = key_file.context("network capsules require a dedicated key file")?;
            ensure!(
                file.is_absolute() && file.metadata()?.len() == 32,
                "expected dedicated 32-byte capsule key file"
            );
            let mut raw = zeroize::Zeroizing::new([0u8; 32]);
            use std::io::Read;
            std::fs::File::open(file)?.read_exact(raw.as_mut())?;
            Endpoint::Tls {
                key: Arc::new(hmac::Key::new(hmac::HMAC_SHA256, raw.as_ref())),
                host: parsed.get_host().into(),
                addr,
                ca,
            }
        };
        ensure!(ACTIVE.set(Self { endpoint, port, database }).is_ok(), "capsule endpoint already configured");
        Ok(())
    }
    pub(super) fn load() -> Result<Self> {
        ACTIVE.get().cloned().ok_or_else(|| fault("SQL_UNAVAILABLE").into())
    }
    pub(super) fn addr(&self) -> String {
        match self.endpoint {
            Endpoint::Peer(_) => String::new(),
            Endpoint::Tls { addr, .. } => addr.map_or_else(|| "tls".into(), |v| v.to_string()),
        }
    }
    fn password(key: &hmac::Key, role: &str) -> String {
        hex::encode(hmac::sign(key, format!("unum/capsule/pg/v1/{role}").as_bytes()).as_ref())
    }
    pub(super) fn options(&self, role: &str) -> PgConnectOptions {
        let base = PgConnectOptions::new_without_pgpass()
            .port(self.port)
            .database(&self.database)
            .username(role)
            .statement_cache_capacity(0)
            .ssl_mode(PgSslMode::Disable);
        match &self.endpoint {
            Endpoint::Tls { key, host, addr, ca } => {
                let base = if let Some(ip) = addr { base.hostaddr(*ip) } else { base };
                base.host(host)
                    .ssl_mode(PgSslMode::VerifyFull)
                    .ssl_root_cert(ca)
                    .password(&Self::password(key, role))
            }
            Endpoint::Peer(path) => base.socket(path).password(""),
        }
    }
    pub(super) async fn issue(
        &self,
        conn: &mut sqlx::AnyConnection,
        store: &str,
        names: &[String; 3],
    ) -> Result<()> {
        match &self.endpoint {
            Endpoint::Peer(_) => {
                sqlx::query("SELECT unum_broker.issue($1::text::uuid)").bind(store).execute(conn).await?;
            }
            Endpoint::Tls { key, .. } => {
                let key = key.clone();
                let names = names.clone();
                let [r, w, m] = tokio::task::spawn_blocking(move || {
                    names.map(|role| verifier(&Self::password(&key, &role)))
                })
                .await?;
                sqlx::query("SELECT unum_broker.issue_scram($1::text::uuid,$2,$3,$4)")
                    .bind(store)
                    .bind(r)
                    .bind(w)
                    .bind(m)
                    .execute(conn)
                    .await
                    .map_err(|_| fault("SQL_UNAVAILABLE"))?;
            }
        }
        Ok(())
    }
}
// PostgreSQL SCRAM-SHA-256 format. Passwords are ASCII hex.
fn verifier(password: &str) -> String {
    let salt = rand::random::<[u8; 16]>();
    let mut salted = [0u8; 32];
    let rounds = NonZeroU32::new(4096).unwrap();
    pbkdf2::derive(pbkdf2::PBKDF2_HMAC_SHA256, rounds, &salt, password.as_bytes(), &mut salted);
    let key = hmac::Key::new(hmac::HMAC_SHA256, &salted);
    let stored = digest::digest(&digest::SHA256, hmac::sign(&key, b"Client Key").as_ref());
    let server = hmac::sign(&key, b"Server Key");
    format!(
        "SCRAM-SHA-256${rounds}:{}${}:{}",
        STANDARD.encode(salt),
        STANDARD.encode(stored.as_ref()),
        STANDARD.encode(server.as_ref())
    )
}
