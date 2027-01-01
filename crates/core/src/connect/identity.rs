//! Deployment-wide provisioning. Run exclusively before any Connect writer.
use anyhow::{Result, anyhow, ensure};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use rand::{RngCore, rngs::OsRng};
use rcgen::{CertificateParams, ExtendedKeyUsagePurpose, KeyPair, KeyUsagePurpose};
use ring::aead::{AES_256_GCM, Aad, LessSafeKey, Nonce, UnboundKey};
use rustls::{
    ServerConfig,
    pki_types::{CertificateDer, PrivatePkcs8KeyDer},
    sign::{CertifiedKey, SingleCertAndKey},
};
use sha2::{Digest, Sha256};
use sqlx::AnyPool;
use std::sync::Arc;
use uuid::Uuid;
use zeroize::Zeroizing;

pub(crate) struct Prepared {
    pub(crate) server_id: Uuid,
    pub(crate) fingerprint: String,
    pub(crate) tls: Arc<ServerConfig>,
    #[cfg(test)]
    pub(super) leaf: CertificateDer<'static>,
}

/// Inject an independently provisioned, stable random Connect identity key.
/// The provider must enforce separation from Vault, Push and management keys.
pub(crate) struct IdentityProtector(LessSafeKey);

fn invalid() -> anyhow::Error {
    anyhow!("Connect identity unavailable; restore original database and dedicated key")
}

const DOMAIN: &[u8] = b"unum/connect/server-identity/v1";
const VERSION: u8 = 1;

impl IdentityProtector {
    // Registration uses independent fresh nonces and a separate domain.
    pub(super) fn registration_cipher(&self) -> &LessSafeKey {
        &self.0
    }

    pub(crate) fn new(dedicated: &[u8; 32]) -> Result<Self> {
        let key = UnboundKey::new(&AES_256_GCM, dedicated).map_err(|_| invalid())?;
        Ok(Self(LessSafeKey::new(key)))
    }

    // version | nonce | AES-GCM(uuid | u16be leaf length | DER leaf | PKCS#8) | tag
    fn generate(&self) -> Result<Vec<u8>> {
        let mut params = CertificateParams::new(vec!["connect.invalid".into()])?;
        params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
        params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
        let pair = Zeroizing::new(KeyPair::generate()?);
        let cert = params.self_signed(&*pair)?;
        let leaf = cert.der().as_ref();
        let mut nonce = [0; 12];
        OsRng.try_fill_bytes(&mut nonce).map_err(|_| invalid())?;
        let mut bytes =
            Zeroizing::new(Vec::with_capacity(13 + 18 + leaf.len() + pair.serialized_der().len() + 16));
        bytes.push(VERSION);
        bytes.extend_from_slice(&nonce);
        bytes.extend_from_slice(Uuid::new_v4().as_bytes());
        bytes.extend_from_slice(&u16::try_from(leaf.len())?.to_be_bytes());
        bytes.extend_from_slice(leaf);
        bytes.extend_from_slice(pair.serialized_der());
        let tag = self
            .0
            .seal_in_place_separate_tag(
                Nonce::assume_unique_for_key(nonce),
                Aad::from(DOMAIN),
                &mut bytes[13..],
            )
            .map_err(|_| invalid())?;
        bytes.extend_from_slice(tag.as_ref());
        Ok(std::mem::take(&mut *bytes))
    }

    pub(super) fn restore(&self, sealed: Vec<u8>) -> Result<Prepared> {
        ensure!((30..=8192).contains(&sealed.len()) && sealed[0] == VERSION, invalid());
        let mut bytes = Zeroizing::new(sealed);
        let nonce = Nonce::try_assume_unique_for_key(&bytes[1..13]).map_err(|_| invalid())?;
        let plain =
            self.0.open_in_place(nonce, Aad::from(DOMAIN), &mut bytes[13..]).map_err(|_| invalid())?;
        ensure!(plain.len() >= 18, invalid());
        let server_id = Uuid::from_slice(&plain[..16]).map_err(|_| invalid())?;
        ensure!(
            server_id.get_version_num() == 4 && server_id.get_variant() == uuid::Variant::RFC4122,
            invalid()
        );
        let len = u16::from_be_bytes([plain[16], plain[17]]) as usize;
        let (leaf, key) = plain[18..].split_at_checked(len).ok_or_else(invalid)?;
        let fingerprint = URL_SAFE_NO_PAD.encode(Sha256::digest(leaf));
        let key = PrivatePkcs8KeyDer::from(key);
        let signer =
            rustls::crypto::aws_lc_rs::sign::any_supported_type(&key.into()).map_err(|_| invalid())?;
        let certified = CertifiedKey::new(vec![CertificateDer::from(leaf.to_vec())], signer);
        certified.keys_match().map_err(|_| invalid())?;
        let tls =
            ServerConfig::builder_with_provider(Arc::new(rustls::crypto::aws_lc_rs::default_provider()))
                .with_protocol_versions(&[&rustls::version::TLS13])?
                .with_no_client_auth()
                .with_cert_resolver(Arc::new(SingleCertAndKey::from(certified)));
        Ok(Prepared {
            server_id,
            fingerprint,
            tls: Arc::new(tls),
            #[cfg(test)]
            leaf: CertificateDer::from(leaf.to_vec()),
        })
    }
}

/// Check before opening any manual credential, then atomically recheck after
/// validation. A concurrent auto initializer can win, but never be overwritten.
pub(super) async fn check_manual(pool: &AnyPool) -> Result<()> {
    sqlx::query(
        "SELECT slot FROM connect_identity WHERE slot=1 AND state IN ('fresh','legacy') AND length(sealed)=0",
    )
    .fetch_one(pool)
    .await?;
    Ok(())
}

pub(super) async fn record_manual(pool: &AnyPool) -> Result<()> {
    let result = sqlx::query("UPDATE connect_identity SET state='legacy' WHERE slot=1 AND state IN ('fresh','legacy') AND length(sealed)=0")
        .execute(pool).await?;
    ensure!(result.rows_affected() == 1, invalid());
    Ok(())
}

/// An explicit address change may retire the identity but must retain the original
/// protection keys. Only revoked, push-blocked device records may survive it.
async fn fresh_key_policy(conn: &mut sqlx::AnyConnection) -> Result<bool> {
    let restore: i64 = sqlx::query_scalar(
        "SELECT s.restore_keys FROM connect_settings s CROSS JOIN connect_registration r
        WHERE s.slot=1 AND r.slot=1 AND r.origin_revision=s.origin_revision
        AND (s.restore_keys=0 OR (s.custom_origin=1 AND s.origin_revision>0))
        AND r.generation='' AND length(r.sealed)=0
        AND NOT EXISTS (SELECT 1 FROM connect_devices
            WHERE s.restore_keys<>1 OR push<>0 OR remote<>0 OR push_blocked<>1)
        AND NOT EXISTS (SELECT 1 FROM push_targets)
        AND NOT EXISTS (SELECT 1 FROM push_subscriptions)
        AND NOT EXISTS (SELECT 1 FROM connect_invites)
        AND NOT EXISTS (SELECT 1 FROM connect_delivery_targets)
        AND NOT EXISTS (SELECT 1 FROM connect_deliveries)
        AND NOT EXISTS (SELECT 1 FROM connect_remote_targets)
        AND NOT EXISTS (SELECT 1 FROM connect_remotes)",
    )
    .fetch_optional(conn)
    .await?
    .ok_or_else(invalid)?;
    Ok(restore == 0)
}

/// Hold the Core writer lock across provisioning. Neither a missing singleton nor a
/// legacy or damaged installation is evidence of first use.
pub(super) async fn allow_key_creation(conn: &mut sqlx::AnyConnection) -> Result<bool> {
    sqlx::query("UPDATE connect_identity SET state='fresh' WHERE slot=1 AND state='fresh'")
        .execute(&mut *conn)
        .await?;
    let state: String = sqlx::query_scalar(
        "SELECT i.state FROM connect_identity i CROSS JOIN connect_registration r
        CROSS JOIN connect_settings s WHERE s.slot=1 AND i.slot=1 AND r.slot=1
        AND i.origin_revision=s.origin_revision AND r.origin_revision=s.origin_revision AND ((i.state='fresh' AND length(i.sealed)=0)
        OR (i.state='ready' AND length(i.sealed) BETWEEN 30 AND 8192
            AND ((r.generation='' AND length(r.sealed)=0) OR (length(r.generation)=36 AND length(r.sealed)=60))))",
    ).fetch_optional(&mut *conn).await?.ok_or_else(invalid)?;
    if state == "fresh" { fresh_key_policy(conn).await } else { Ok(false) }
}

/// `None` leaves disabled and manual modes untouched. Reject even partial
/// manual settings; the caller must also rule out unrecorded manual history.
pub(crate) async fn prepare(
    pool: &AnyPool,
    opt_in: Option<&IdentityProtector>,
    any_manual_setting: bool,
) -> Result<Option<Prepared>> {
    let Some(protector) = opt_in else { return Ok(None) };
    ensure!(!any_manual_setting, "manual and automatic Connect identities conflict");
    let mut tx = pool.begin().await?;
    // First statement obtains SQLite's writer lock or locks the fresh row on
    // PostgreSQL. A racing initializer reads the committed winner instead.
    sqlx::query("UPDATE connect_identity SET state='fresh' WHERE slot=1 AND state='fresh'")
        .execute(&mut *tx)
        .await?;
    let identity = prepare_locked(&mut tx, protector).await?;
    tx.commit().await?;
    Ok(Some(identity))
}

/// Keep the consent check, key selection and identity publication in one Core transaction.
pub(super) async fn prepare_locked(
    conn: &mut sqlx::AnyConnection,
    protector: &IdentityProtector,
) -> Result<Prepared> {
    let (state, sealed): (String, Vec<u8>) =
        sqlx::query_as("SELECT state,sealed FROM connect_identity WHERE slot=1")
            .fetch_one(&mut *conn)
            .await?;
    let identity = match state.as_str() {
        "ready" => {
            let restored = protector.restore(sealed)?;
            let conflict = sqlx::query(
                "SELECT 1 WHERE EXISTS (SELECT 1 FROM connect_delivery_targets WHERE server_id <> $1)
                OR EXISTS (SELECT 1 FROM connect_remote_targets WHERE server_id <> $1)
                OR EXISTS (SELECT 1 FROM push_targets WHERE server_id <> $1)",
            )
            .bind(restored.server_id.to_string())
            .fetch_optional(&mut *conn)
            .await?;
            ensure!(conflict.is_none(), "Connect targets reference a different server identity");
            restored
        }
        "fresh" if sealed.is_empty() => {
            fresh_key_policy(conn).await?;
            let sealed = protector.generate()?;
            let identity = protector.restore(sealed.clone())?;
            let written = sqlx::query(
                "UPDATE connect_identity SET state='ready', sealed=$1 WHERE slot=1 AND state='fresh'",
            )
            .bind(sealed)
            .execute(&mut *conn)
            .await?;
            ensure!(written.rows_affected() == 1, invalid());
            identity
        }
        _ => return Err(invalid()),
    };
    Ok(identity)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::Db;

    async fn blob(pool: &AnyPool) -> Result<Vec<u8>> {
        Ok(sqlx::query_scalar("SELECT sealed FROM connect_identity").fetch_one(pool).await?)
    }

    #[tokio::test]
    async fn concurrent_first_use_then_restart() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let url = unum_proto::sqlite::url(&dir.path().join("identity.db"));
        let a = Db::connect(&url).await?;
        let b = Db::connect(&url).await?;
        let key = IdentityProtector::new(&[7; 32])?;
        let (first, second) =
            tokio::try_join!(prepare(&a.pool, Some(&key), false), prepare(&b.pool, Some(&key), false))?;
        let first = first.unwrap();
        let second = second.unwrap();
        assert_eq!(first.server_id.get_version_num(), 4);
        assert_eq!(first.server_id, second.server_id);
        assert_eq!(first.fingerprint, second.fingerprint);
        let sealed = blob(&a.pool).await?;
        assert!(!sealed.windows(16).any(|w| w == first.server_id.as_bytes()));
        a.pool.close().await;
        b.pool.close().await;
        let db = Db::connect(&url).await?;
        let restored = prepare(&db.pool, Some(&IdentityProtector::new(&[7; 32])?), false).await?.unwrap();
        assert_eq!(first.server_id, restored.server_id);
        assert_eq!(first.fingerprint, restored.fingerprint);
        sqlx::query("INSERT INTO connect_delivery_targets(server_id,device_id,owner_id) VALUES ($1,'d','o')")
            .bind(first.server_id.to_string())
            .execute(&db.pool)
            .await?;
        prepare(&db.pool, Some(&key), false).await?;
        sqlx::query(
            "INSERT INTO connect_remote_targets(server_id,device_id,owner_id) VALUES ('other','d','o')",
        )
        .execute(&db.pool)
        .await?;
        assert!(prepare(&db.pool, Some(&key), false).await.is_err());
        assert_eq!(sealed, blob(&db.pool).await?);
        db.pool.close().await;
        Ok(())
    }

    #[tokio::test]
    async fn wrong_key_corruption_and_deletion_never_reissue() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let pool = &db.pool;
        let key = IdentityProtector::new(&[5; 32])?;
        prepare(pool, Some(&key), false).await?;
        let original = blob(pool).await?;
        assert!(prepare(pool, Some(&IdentityProtector::new(&[9; 32])?), false).await.is_err());
        assert_eq!(blob(pool).await?, original);
        for i in [0, 1, 13, original.len() - 1] {
            let mut corrupted = original.clone();
            corrupted[i] ^= 1;
            sqlx::query("UPDATE connect_identity SET sealed=$1")
                .bind(corrupted.clone())
                .execute(pool)
                .await?;
            assert!(prepare(pool, Some(&key), false).await.is_err());
            assert_eq!(blob(pool).await?, corrupted);
        }
        sqlx::query("DELETE FROM connect_identity").execute(pool).await?;
        assert!(prepare(pool, Some(&key), false).await.is_err());
        assert!(blob(pool).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn refuse_manual_and_prior_bindings() -> Result<()> {
        let key = IdentityProtector::new(&[8; 32])?;
        for legacy in [true, false] {
            let db = Db::connect_until("sqlite::memory:", 56).await?;
            if !legacy {
                db.migrate().await?;
            }
            sqlx::query(
                "INSERT INTO connect_remote_targets(server_id,device_id,owner_id) VALUES ('s','d','o')",
            )
            .execute(&db.pool)
            .await?;
            if legacy {
                db.migrate().await?;
                sqlx::query("DELETE FROM connect_remote_targets").execute(&db.pool).await?;
            }
            assert!(prepare(&db.pool, None, true).await?.is_none());
            assert!(prepare(&db.pool, Some(&key), false).await.is_err());
            assert!(blob(&db.pool).await?.is_empty());
        }
        let db = Db::connect("sqlite::memory:").await?;
        assert!(prepare(&db.pool, Some(&key), true).await.is_err());
        assert!(blob(&db.pool).await?.is_empty());
        Ok(())
    }

    #[test]
    fn only_tls13_accepts_client_hello() -> Result<()> {
        use rustls::{ClientConfig, ClientConnection, RootCertStore, ServerConnection, version};
        let key = IdentityProtector::new(&[3; 32])?;
        let identity = key.restore(key.generate()?)?;
        for version in [&version::TLS12, &version::TLS13] {
            let client =
                ClientConfig::builder_with_provider(Arc::new(rustls::crypto::aws_lc_rs::default_provider()))
                    .with_protocol_versions(&[version])?
                    .with_root_certificates(RootCertStore::empty())
                    .with_no_client_auth();
            let mut client = ClientConnection::new(Arc::new(client), "connect.invalid".try_into()?)?;
            let mut hello = Vec::new();
            client.write_tls(&mut hello)?;
            let mut server = ServerConnection::new(identity.tls.clone())?;
            server.read_tls(&mut hello.as_slice())?;
            let result = server.process_new_packets();
            if version == &version::TLS13 {
                result?;
                assert_eq!(server.protocol_version(), Some(rustls::ProtocolVersion::TLSv1_3));
            } else {
                assert!(result.is_err());
            }
        }
        Ok(())
    }

    #[tokio::test]
    async fn failed_write_rolls_back_and_reset_is_rejected() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let key = IdentityProtector::new(&[2; 32])?;
        sqlx::query("CREATE TRIGGER reject_write BEFORE UPDATE ON connect_identity WHEN NEW.state='ready' BEGIN SELECT RAISE(ABORT,'test'); END").execute(&db.pool).await?;
        assert!(prepare(&db.pool, Some(&key), false).await.is_err());
        assert!(blob(&db.pool).await?.is_empty());
        sqlx::query("DROP TRIGGER reject_write").execute(&db.pool).await?;
        prepare(&db.pool, Some(&key), false).await?;
        assert!(
            sqlx::query("UPDATE connect_identity SET state='fresh',sealed=X''")
                .execute(&db.pool)
                .await
                .is_err()
        );
        Ok(())
    }
}
