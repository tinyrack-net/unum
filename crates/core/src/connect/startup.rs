//! The sole runtime selection point. No automatic fallback in either direction.
use super::{ServerIdentity, identity, protection, registration::Central, valid_origin};
use crate::store::connect::{delivery::DeliveryProtector, settings::POLICY};
use anyhow::{Result, anyhow, ensure};
use sqlx::AnyPool;
use std::{
    ffi::OsString,
    path::{Path, PathBuf},
    sync::Arc,
};

pub(crate) async fn startup_with_storage(
    pool: &AnyPool,
    get: impl Fn(&str) -> Option<OsString>,
    vault: &Path,
    local_dir: Option<&Path>,
) -> Option<Arc<ServerIdentity>> {
    match configure_with_storage(pool, get, vault, local_dir).await {
        Ok(identity) => identity.map(Arc::new),
        Err(_) => {
            // Errors can carry file paths or database diagnostics. Never log the chain.
            tracing::warn!("Connect disabled: check identity mode, original key and database; no fallback");
            None
        }
    }
}

/// Installation-managed external storage. Never fall back to local or supplied keys.
pub(crate) async fn startup_with_vault(
    pool: &AnyPool,
    vault: &vault::Vault,
    origin: &str,
    remote: bool,
    mobile: bool,
) -> Result<ServerIdentity> {
    ensure!(valid_origin(origin) && (remote || mobile), "invalid Connect consent");
    ensure!(!mobile || super::controller::push_supported(), "unsupported Connect Push");
    let mut tx = pool.begin().await?;
    let allow_create = identity::allow_key_creation(&mut tx).await?;
    sqlx::query(
        "SELECT slot FROM connect_settings WHERE slot=1 AND enabled=1 AND origin=$1
        AND policy=$2 AND remote_access_enabled=$3 AND mobile_notifications_enabled=$4",
    )
    .bind(origin)
    .bind(POLICY)
    .bind(i64::from(remote))
    .bind(i64::from(mobile))
    .fetch_one(&mut *tx)
    .await?;
    let (protector, delivery) = vault
        .with_connect_keys(allow_create, |identity_key, delivery_key| {
            Ok((identity::IdentityProtector::new(identity_key)?, DeliveryProtector::new(delivery_key)?))
        })
        .await?;
    let prepared = identity::prepare_locked(&mut tx, &protector).await?;
    tx.commit().await?;
    Ok(ServerIdentity {
        server_id: prepared.server_id,
        fingerprint: prepared.fingerprint,
        tls: prepared.tls,
        direct_url: None,
        relay_url: Some(origin.trim_end_matches('/').to_owned()),
        registration: Some(Arc::new(Central::new(protector, remote, mobile))),
        relay: None,
        protection: Some(Arc::new(delivery)),
    })
}

fn flag(value: Option<OsString>) -> Result<bool> {
    match value.as_deref() {
        None => Ok(false),
        Some(v) if v == "false" => Ok(false),
        Some(v) if v == "true" => Ok(true),
        _ => anyhow::bail!("invalid Connect flag"),
    }
}

#[cfg(test)]
pub(crate) async fn startup(
    pool: &AnyPool,
    get: impl Fn(&str) -> Option<OsString>,
    vault: &Path,
) -> Option<Arc<ServerIdentity>> {
    startup_with_storage(pool, get, vault, None).await
}

#[cfg(test)]
async fn configure(
    pool: &AnyPool,
    get: impl Fn(&str) -> Option<OsString>,
    vault: &Path,
) -> Result<Option<ServerIdentity>> {
    configure_with_storage(pool, get, vault, None).await
}

async fn configure_with_storage(
    pool: &AnyPool,
    get: impl Fn(&str) -> Option<OsString>,
    vault: &Path,
    local_dir: Option<&Path>,
) -> Result<Option<ServerIdentity>> {
    if !flag(get("CORE_CONNECT_ENABLED"))? {
        return Ok(None);
    }
    let local = flag(get("CORE_CONNECT_LOCAL_KEYS"))?;
    ensure!(!local || get("CORE_FILES_S3_BUCKET").is_none(), "external storage requires supplied keys");
    let automatic = flag(get("CORE_CONNECT_AUTO_IDENTITY"))?;
    let register = flag(get("CORE_CONNECT_REGISTER"))?;
    let push_only = flag(get("CORE_CONNECT_PUSH_ONLY"))?;
    // A key protects data at rest; its presence is not consent to send data.
    let mobile = flag(get("CORE_CONNECT_MOBILE_NOTIFICATIONS"))? || push_only;
    ensure!(
        !push_only || (automatic && register && super::controller::push_supported()),
        "push-only requires configured push provider"
    );
    let key = get("CORE_CONNECT_IDENTITY_KEY_FILE").map(PathBuf::from);
    if !automatic {
        ensure!(!local && !register && key.is_none(), "automatic key configured without opt-in");
        identity::check_manual(pool).await?;
        let mut manual =
            ServerIdentity::load(get, vault)?.ok_or_else(|| anyhow!("missing manual identity"))?;
        if !mobile || !super::controller::push_supported() {
            manual.protection = None;
        }
        identity::record_manual(pool).await?;
        return Ok(Some(manual));
    }
    ensure!(
        ["CORE_CONNECT_SERVER_ID", "CORE_CONNECT_CERT_FILE", "CORE_CONNECT_KEY_FILE"]
            .iter()
            .all(|name| get(name).is_none()),
        "conflicting manual settings"
    );
    let direct_url = get("CORE_CONNECT_DIRECT_URL")
        .map(|v| v.into_string().map_err(|_| anyhow!("invalid direct URL")))
        .transpose()?;
    ensure!(direct_url.as_deref().is_none_or(valid_origin), "invalid direct HTTPS origin");
    let management = get("CORE_CONNECT_MANAGEMENT_TOKEN_FILE").map(PathBuf::from);
    ensure!(management.is_none(), "automatic identities cannot use supplied management tokens");
    let relay = get("CORE_CONNECT_RELAY_URL");
    let relay_url = if register {
        let origin = relay
            .and_then(|v| v.into_string().ok())
            .filter(|s| valid_origin(s))
            .ok_or_else(|| anyhow!("registration requires a fixed HTTPS origin"))?;
        Some(origin.trim_end_matches('/').to_owned())
    } else {
        ensure!(relay.is_none(), "registration requires separate consent");
        None
    };
    ensure!(!push_only || direct_url.is_none(), "push-only is not a pairing endpoint");
    ensure!(direct_url.is_some() || relay_url.is_some(), "automatic identity requires a route");
    let push = get("CORE_CONNECT_PUSH_KEY_FILE").map(PathBuf::from);
    let (protector, protection) = if local {
        ensure!(key.is_none() && push.is_none(), "local key mode excludes supplied keys");
        let dir = local_dir.ok_or_else(|| anyhow!("local keys require default local storage"))?;
        let (identity, delivery) = super::local_keys::load(pool, dir, vault).await?;
        (identity, register.then(|| Arc::new(delivery)))
    } else {
        let path = key.ok_or_else(|| anyhow!("missing dedicated identity key"))?;
        let protector = protection::identity_key(&path, vault, push.as_deref(), management.as_deref())?;
        let protection = if register {
            push.as_deref().and_then(|file| match protection::automatic_push(file, vault, &path) {
                Ok(key) => Some(Arc::new(key)),
                Err(_) => {
                    tracing::warn!("Connect Push disabled: invalid independent protection key");
                    None
                }
            })
        } else {
            None
        };
        (protector, protection)
    };
    ensure!(!push_only || protection.is_some(), "dedicated push protection required");
    let prepared = identity::prepare(pool, Some(&protector), false)
        .await?
        .ok_or_else(|| anyhow!("missing automatic identity"))?;
    Ok(Some(ServerIdentity {
        server_id: prepared.server_id,
        fingerprint: prepared.fingerprint,
        tls: prepared.tls,
        direct_url,
        relay_url,
        registration: register.then(|| {
            Arc::new(Central::new(
                protector,
                !push_only,
                mobile && super::controller::push_supported() && protection.is_some(),
            ))
        }),
        relay: None,
        protection,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::Db;
    use base64::{
        Engine,
        engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
    };
    use sha2::{Digest, Sha256};
    use std::{collections::HashMap, fs, io::Write};
    use uuid::Uuid;

    type Settings = HashMap<&'static str, OsString>;
    const KEY: &str = "CORE_CONNECT_IDENTITY_KEY_FILE";
    const AUTO: &str = "CORE_CONNECT_AUTO_IDENTITY";
    const DIRECT: &str = "CORE_CONNECT_DIRECT_URL";
    const PUSH: &str = "CORE_CONNECT_PUSH_KEY_FILE";
    const MANAGEMENT: &str = "CORE_CONNECT_MANAGEMENT_TOKEN_FILE";

    fn automatic(dir: &Path) -> Result<Settings> {
        let key = dir.join("synthetic");
        let mut opts = fs::File::options();
        opts.create_new(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        opts.open(&key)?.write_all(&[17; 32])?;
        Ok(Settings::from([
            ("CORE_CONNECT_ENABLED", "true".into()),
            (AUTO, "true".into()),
            (KEY, key.into_os_string()),
            (DIRECT, "https://connect.invalid".into()),
        ]))
    }

    fn manual(dir: &Path) -> Result<Settings> {
        let pair = rcgen::generate_simple_self_signed(vec!["connect.invalid".into()])?;
        let pem = |kind: &str, bytes: &[u8]| {
            format!("-----BEGIN {kind}-----\n{}\n-----END {kind}-----\n", STANDARD.encode(bytes))
        };
        let cert = dir.join("server.pem");
        let key = dir.join("key.pem");
        fs::write(&cert, pem("CERTIFICATE", pair.cert.der()))?;
        fs::write(&key, pem("PRIVATE KEY", pair.signing_key.serialized_der()))?;
        Ok(Settings::from([
            ("CORE_CONNECT_ENABLED", "true".into()),
            (DIRECT, "https://connect.invalid".into()),
            ("CORE_CONNECT_SERVER_ID", Uuid::new_v4().to_string().into()),
            ("CORE_CONNECT_CERT_FILE", cert.into_os_string()),
            ("CORE_CONNECT_KEY_FILE", key.into_os_string()),
        ]))
    }

    async fn boot(db: &Db, settings: &Settings, vault: &Path) -> Option<Arc<ServerIdentity>> {
        startup(&db.pool, |k| settings.get(k).cloned(), vault).await
    }

    #[tokio::test]
    async fn external_keys_require_consent_and_survive_a_new_filesystem() -> Result<()> {
        const ORIGIN: &str = "https://central.invalid";
        let dir = tempfile::tempdir()?;
        let db = Db::connect("sqlite::memory:").await?;
        let pool = &db.pool;
        let vault_url = unum_proto::sqlite::url(&dir.path().join("vault.db"));
        let key = dir.path().join("mounted");
        fs::write(&key, [7; 32])?;
        let unused = dir.path().join("unused");
        let open = |url: String| vault::Vault::open(unused.clone(), Some(url), Some(key.clone()));
        let (vault, _) = open(vault_url.clone()).await?;
        assert!(startup_with_vault(pool, &vault, ORIGIN, true, false).await.is_err());
        assert!(vault.with_connect_keys(false, |_, _| Ok(())).await.is_err());
        sqlx::query(
            "UPDATE connect_settings SET enabled=1,remote_access_enabled=1,origin=$1,policy=$2,revision=1",
        )
        .bind(ORIGIN)
        .bind(POLICY)
        .execute(pool)
        .await?;
        assert!(startup_with_vault(pool, &vault, ORIGIN, true, true).await.is_err());
        assert!(vault.with_connect_keys(false, |_, _| Ok(())).await.is_err());
        let first = startup_with_vault(pool, &vault, ORIGIN, true, false).await?;
        assert!(first.protection.is_some() && !first.mobile_enabled());
        assert!(vault.list().await?.is_empty());
        drop(vault);
        let (missing, _) = open("sqlite::memory:".into()).await?;
        assert!(startup_with_vault(pool, &missing, ORIGIN, true, false).await.is_err());
        assert!(missing.with_connect_keys(false, |_, _| Ok(())).await.is_err());
        let other = dir.path().join("fresh");
        let (restored, _) = vault::Vault::open(other.clone(), Some(vault_url), Some(key)).await?;
        let next = startup_with_vault(pool, &restored, ORIGIN, true, false).await?;
        assert_eq!(first.server_id, next.server_id);
        assert_eq!(first.fingerprint, next.fingerprint);
        assert!(!unused.exists() && !other.exists());
        Ok(())
    }

    #[tokio::test]
    async fn local_key_opt_in_is_explicit_and_storage_bound() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let vault = dir.path().join("unused");
        let db = Db::connect("sqlite::memory:").await?;
        let mut settings: Settings = HashMap::from([
            ("CORE_CONNECT_ENABLED", "true".into()),
            (AUTO, "true".into()),
            (DIRECT, "https://direct.invalid".into()),
            ("CORE_CONNECT_LOCAL_KEYS", "true".into()),
        ]);
        assert!(boot(&db, &settings, &vault).await.is_none());
        for setting in [PUSH, KEY, MANAGEMENT] {
            settings.insert(setting, "invalid".into());
            assert!(
                startup_with_storage(&db.pool, |k| settings.get(k).cloned(), &vault, Some(dir.path()))
                    .await
                    .is_none()
            );
            settings.remove(setting);
        }
        assert_eq!(fs::read_dir(dir.path())?.count(), 0);
        let first = configure_with_storage(&db.pool, |k| settings.get(k).cloned(), &vault, Some(dir.path()))
            .await?
            .unwrap();
        assert!(first.registration.is_none() && first.delivery_protector().is_none());
        settings.insert("CORE_CONNECT_REGISTER", "true".into());
        settings.insert("CORE_CONNECT_RELAY_URL", "https://central.invalid".into());
        let next = configure_with_storage(&db.pool, |k| settings.get(k).cloned(), &vault, Some(dir.path()))
            .await?
            .unwrap();
        assert_eq!(first.server_id, next.server_id);
        assert_eq!(first.fingerprint, next.fingerprint);
        assert!(next.registration.is_some() && next.protection.is_some());
        assert!(next.active_relay().is_none());
        assert!(!next.mobile_enabled());
        settings.insert("CORE_CONNECT_MOBILE_NOTIFICATIONS", "true".into());
        let opted_in =
            configure_with_storage(&db.pool, |k| settings.get(k).cloned(), &vault, Some(dir.path()))
                .await?
                .unwrap();
        assert!(opted_in.mobile_enabled() && !opted_in.push_only());
        Ok(())
    }

    #[tokio::test]
    async fn disabled_never_touches_configuration_or_pool() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        db.pool.close().await;
        for value in [None, Some(OsString::from("false"))] {
            let result = configure(
                &db.pool,
                |k| {
                    assert_eq!(k, "CORE_CONNECT_ENABLED");
                    value.clone()
                },
                Path::new("unused"),
            )
            .await?;
            assert!(result.is_none());
        }
        Ok(())
    }

    #[tokio::test]
    async fn direct_restart_mtls_and_failure_isolation() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let settings = automatic(dir.path())?;
        let vault = dir.path().join("unused");
        let url = unum_proto::sqlite::url(&dir.path().join("test.db"));
        let db = Db::connect(&url).await?;
        let first = boot(&db, &settings, &vault).await.unwrap();
        assert!(first.relay.is_none() && first.relay_url.is_none() && first.protection.is_none());
        assert_eq!(first.direct_url.as_deref(), Some("https://connect.invalid"));
        db.pool.close().await;
        let db = Db::connect(&url).await?;
        let next = boot(&db, &settings, &vault).await.unwrap();
        assert_eq!(first.server_id, next.server_id);
        assert_eq!(first.fingerprint, next.fingerprint);
        assert!(boot(&db, &manual(dir.path())?, &vault).await.is_none());
        let protector = identity::IdentityProtector::new(&[17; 32])?;
        let leaf = identity::prepare(&db.pool, Some(&protector), false).await?.unwrap().leaf;
        assert_eq!(first.fingerprint, URL_SAFE_NO_PAD.encode(Sha256::digest(&leaf)));
        let device = rcgen::generate_simple_self_signed(vec!["device.invalid".into()])?;
        let registered = device.cert.der().clone();
        let acceptor = tokio_rustls::TlsAcceptor::from(next.pairing_config(registered.clone())?);
        let mut roots = rustls::RootCertStore::empty();
        roots.add(leaf)?;
        let client = rustls::ClientConfig::builder_with_provider(next.tls.crypto_provider().clone())
            .with_protocol_versions(&[&rustls::version::TLS13])?
            .with_root_certificates(roots)
            .with_client_auth_cert(
                vec![registered.clone()],
                rustls::pki_types::PrivatePkcs8KeyDer::from(device.signing_key.serialize_der()).into(),
            )?;
        let connector = tokio_rustls::TlsConnector::from(Arc::new(client));
        let (a, b) = tokio::io::duplex(32768);
        let (server, _client) =
            tokio::try_join!(acceptor.accept(a), connector.connect("connect.invalid".try_into()?, b))?;
        crate::connect::peer::verify_completed(server.get_ref().1, &registered)?;
        fs::write(&settings[KEY], [8; 32])?;
        assert!(boot(&db, &settings, &vault).await.is_none());
        fs::write(&settings[KEY], [17; 32])?;
        assert_eq!(boot(&db, &settings, &vault).await.unwrap().server_id, first.server_id);
        sqlx::query("UPDATE connect_identity SET sealed=zeroblob(60)").execute(&db.pool).await?;
        assert!(boot(&db, &settings, &vault).await.is_none());
        sqlx::query("SELECT 1 FROM connect_identity WHERE state='ready' AND sealed=zeroblob(60)")
            .fetch_one(&db.pool)
            .await?;
        db.pool.close().await;
        Ok(())
    }

    #[tokio::test]
    async fn manual_history_survives_restart_without_devices() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let settings = manual(dir.path())?;
        let vault = dir.path().join("unused");
        let url = unum_proto::sqlite::url(&dir.path().join("test.db"));
        let db = Db::connect(&url).await?;
        let first = boot(&db, &settings, &vault).await.unwrap();
        db.pool.close().await;
        let db = Db::connect(&url).await?;
        assert!(boot(&db, &automatic(dir.path())?, &vault).await.is_none());
        assert_eq!(boot(&db, &settings, &vault).await.unwrap().fingerprint, first.fingerprint);
        sqlx::query("SELECT 1 FROM connect_identity WHERE state='legacy'").fetch_one(&db.pool).await?;
        db.pool.close().await;
        Ok(())
    }

    #[tokio::test]
    async fn manual_and_auto_cannot_both_win_first_boot() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let vault = dir.path().join("unused");
        let url = unum_proto::sqlite::url(&dir.path().join("race.db"));
        let a = Db::connect(&url).await?;
        let b = Db::connect(&url).await?;
        let auto = automatic(dir.path())?;
        let manual = manual(dir.path())?;
        let alias = dir.path().join("manual-alias");
        fs::hard_link(&manual["CORE_CONNECT_KEY_FILE"], &alias)?;
        assert!(boot(&b, &manual, &alias).await.is_none());
        sqlx::query("SELECT 1 FROM connect_identity WHERE state='fresh'").fetch_one(&b.pool).await?;
        let (generated, supplied) = tokio::join!(boot(&a, &auto, &vault), boot(&b, &manual, &vault));
        assert_ne!(generated.is_some(), supplied.is_some());
        assert_eq!(boot(&a, &auto, &vault).await.is_some(), generated.is_some());
        assert_eq!(boot(&b, &manual, &vault).await.is_some(), supplied.is_some());
        a.pool.close().await;
        b.pool.close().await;
        Ok(())
    }

    #[tokio::test]
    async fn registration_is_separate_explicit_and_direct_is_immediate() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let db = Db::connect("sqlite::memory:").await?;
        let vault = dir.path().join("unused");
        let mut manual = manual(dir.path())?;
        manual.insert("CORE_CONNECT_REGISTER", "true".into());
        assert!(boot(&db, &manual, &vault).await.is_none());
        let mut settings = automatic(dir.path())?;
        let first = boot(&db, &settings, &vault).await.unwrap();
        assert!(first.registration.is_none());
        settings.insert("CORE_CONNECT_REGISTER", "true".into());
        assert!(boot(&db, &settings, &vault).await.is_none());
        for bad in [
            "http://relay.invalid",
            "https://user@relay.invalid",
            "https://relay.invalid/path",
            "https://relay.invalid?other",
        ] {
            settings.insert("CORE_CONNECT_RELAY_URL", bad.into());
            assert!(boot(&db, &settings, &vault).await.is_none());
        }
        settings.insert("CORE_CONNECT_RELAY_URL", "https://relay.invalid/".into());
        let registering = boot(&db, &settings, &vault).await.unwrap();
        assert_eq!(first.server_id, registering.server_id);
        assert_eq!(first.fingerprint, registering.fingerprint);
        assert!(registering.registration.is_some() && registering.relay_origin().is_none());
        assert!(registering.push_relay().is_none() && !registering.registration_allows_push());
        assert!(registering.direct_url.is_some());
        settings.insert(MANAGEMENT, "unused".into());
        assert!(boot(&db, &settings, &vault).await.is_none());
        sqlx::query("SELECT 1 FROM connect_registration WHERE generation='' AND length(sealed)=0")
            .fetch_one(&db.pool)
            .await?;
        Ok(())
    }

    #[tokio::test]
    async fn conflicts_rejected_before_creation() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let settings = automatic(dir.path())?;
        let vault = dir.path().join("unused");
        let db = Db::connect("sqlite::memory:").await?;
        for (name, value) in [
            (AUTO, "false"),
            (AUTO, "invalid"),
            (DIRECT, "http://connect.invalid"),
            ("CORE_CONNECT_SERVER_ID", ""),
            ("CORE_CONNECT_CERT_FILE", ""),
            ("CORE_CONNECT_KEY_FILE", ""),
            ("CORE_CONNECT_RELAY_URL", "https://relay.invalid"),
            (MANAGEMENT, "missing"),
        ] {
            let mut bad = settings.clone();
            bad.insert(name, value.into());
            assert!(boot(&db, &bad, &vault).await.is_none(), "{name}");
        }
        let mut missing = settings.clone();
        missing.remove(KEY);
        assert!(boot(&db, &missing, &vault).await.is_none());
        let path = Path::new(&settings[KEY]);
        assert!(boot(&db, &settings, path).await.is_none());
        for name in [PUSH, MANAGEMENT] {
            let mut bad = settings.clone();
            bad.insert(name, settings[KEY].clone());
            assert!(boot(&db, &bad, &vault).await.is_none());
        }
        let independent = dir.path().join("other");
        fs::write(&independent, [13; 32])?;
        protection::identity_key(path, &independent, None, None)?;
        assert!(protection::identity_key(path, &vault, None, Some(path)).is_err());
        let alias = dir.path().join("alias");
        fs::hard_link(path, &alias)?;
        assert!(boot(&db, &settings, &alias).await.is_none());
        assert!(protection::identity_key(path, &vault, None, Some(&alias)).is_err());
        sqlx::query("SELECT 1 FROM connect_identity WHERE state='fresh'").fetch_one(&db.pool).await?;
        Ok(())
    }
}
