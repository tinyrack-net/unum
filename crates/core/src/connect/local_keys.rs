//! Local default SQLite only. Caller checks opt-in, deployment mode and
//! absence of explicit keys. The app data root and its ancestors are trusted.
//! One directory is the first-use marker: never repair a partial installation.
use super::identity::IdentityProtector;
use crate::store::connect::delivery::DeliveryProtector;
use anyhow::{Result, anyhow, ensure};
use rand::{RngCore, rngs::OsRng};
use sha2::{Digest, Sha256};
use sqlx::AnyPool;
use std::{
    fs::{self, File, Metadata},
    io::{ErrorKind, Read, Write},
    path::Path,
};
use zeroize::Zeroizing;

const DIRECTORY: &str = "connect-keys";
const BUNDLE: &str = "keys.v1";
const DOMAIN: &[u8] = b"unum/connect/local-keys/v1";
type Bytes = Zeroizing<Vec<u8>>;
type Keys = (IdentityProtector, DeliveryProtector);

pub(super) async fn load(pool: &AnyPool, dir: &Path, vault: &Path) -> Result<Keys> {
    provision(pool, dir, vault)
        .await
        .map_err(|_| anyhow!("local Connect keys unavailable; restore original database and keys"))
}

async fn provision(pool: &AnyPool, dir: &Path, vault: &Path) -> Result<Keys> {
    let mut tx = pool.begin().await?;
    ensure!(tx.backend_name() == "SQLite");
    // As in identity::prepare, serialize the filesystem decision with all
    // Connect writers, including another process racing the first startup.
    sqlx::query("UPDATE connect_identity SET state='fresh' WHERE slot=1 AND state='fresh'")
        .execute(&mut *tx)
        .await?;
    let fresh = sqlx::query(
        "SELECT 1 FROM connect_identity i CROSS JOIN connect_registration r
        WHERE i.slot=1 AND i.state='fresh' AND length(i.sealed)=0
        AND r.slot=1 AND r.generation='' AND length(r.sealed)=0
        AND NOT EXISTS (SELECT 1 FROM connect_devices)
        AND NOT EXISTS (SELECT 1 FROM connect_invites)
        AND NOT EXISTS (SELECT 1 FROM connect_delivery_targets)
        AND NOT EXISTS (SELECT 1 FROM connect_deliveries)
        AND NOT EXISTS (SELECT 1 FROM connect_remote_targets)
        AND NOT EXISTS (SELECT 1 FROM connect_remotes)",
    )
    .fetch_optional(&mut *tx)
    .await?
    .is_some();
    if !fresh {
        ensure!(sqlx::query("SELECT 1 FROM connect_identity i CROSS JOIN connect_registration r
            WHERE i.slot=1 AND i.state='ready' AND length(i.sealed) BETWEEN 30 AND 8192 AND r.slot=1
            AND ((r.generation='' AND length(r.sealed)=0) OR (length(r.generation)=36 AND length(r.sealed)=60))")
            .fetch_optional(&mut *tx).await?.is_some());
    }
    // Synchronous and bounded: cancellation cannot release the writer lock
    // while a detached filesystem worker is still publishing a bundle.
    let keys = open_or_create(dir, vault, fresh)?;
    tx.commit().await?;
    Ok(keys)
}

fn plain(m: &Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        use windows_sys::Win32::Storage::FileSystem::FILE_ATTRIBUTE_REPARSE_POINT;
        m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT == 0
    }
    #[cfg(unix)]
    {
        !m.is_symlink()
    }
}

#[cfg(unix)]
fn owned(m: &Metadata) -> bool {
    use std::os::unix::fs::MetadataExt;
    unsafe extern "C" {
        fn geteuid() -> u32;
    }
    // SAFETY: POSIX geteuid has no arguments or preconditions.
    m.uid() == unsafe { geteuid() }
}

fn directory(m: &Metadata, private: bool) -> Result<()> {
    ensure!(plain(m) && m.is_dir());
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        ensure!(owned(m) && m.mode() & 0o022 == 0);
        if private {
            ensure!(m.mode() & 0o7777 == 0o700);
        }
    }
    #[cfg(windows)]
    let _ = private;
    Ok(())
}

// Resolve the longest existing prefix, including when Vault has not yet
// created its directory. Never open Vault contents. Reserve the entire tree.
fn separate(vault: &Path, root: &Path) -> Result<()> {
    let absolute = std::path::absolute(vault)?;
    let mut base = absolute.as_path();
    let mut missing = Vec::new();
    loop {
        match fs::symlink_metadata(base) {
            Ok(m) => {
                ensure!(plain(&m));
                break;
            }
            Err(e) if e.kind() == ErrorKind::NotFound => {
                missing.push(base.file_name().ok_or_else(|| anyhow!("invalid path"))?);
                base = base.parent().ok_or(e)?;
            }
            Err(e) => return Err(e.into()),
        }
    }
    let mut resolved = base.canonicalize()?;
    for part in missing.into_iter().rev() {
        resolved.push(part);
    }
    ensure!(!resolved.starts_with(root));
    // Case-insensitive volumes and alternate filenames can defeat lexical
    // comparison. Check existing ancestors by directory identity as well.
    if root.try_exists()? {
        for ancestor in base.ancestors() {
            if ancestor.is_dir() {
                ensure!(!same_file::is_same_file(ancestor, root)?);
            }
        }
    }
    #[cfg(windows)]
    {
        let a = resolved.to_string_lossy().to_lowercase();
        let b = root.to_string_lossy().to_lowercase();
        ensure!(!Path::new(&a).starts_with(&b));
    }
    Ok(())
}

fn open_or_create(dir: &Path, vault: &Path, fresh: bool) -> Result<Keys> {
    directory(&dir.symlink_metadata()?, false)?;
    let dir = dir.canonicalize()?;
    let root = dir.join(DIRECTORY);
    match root.symlink_metadata() {
        Ok(m) => {
            directory(&m, true)?;
            separate(vault, &root)?;
        }
        Err(e) if fresh && e.kind() == ErrorKind::NotFound => {
            separate(vault, &root)?;
            let builder = fs::DirBuilder::new();
            #[cfg(unix)]
            {
                use std::os::unix::fs::DirBuilderExt;
                let mut builder = builder;
                builder.mode(0o700).create(&root)?;
            }
            #[cfg(windows)]
            builder.create(&root)?;
            directory(&root.symlink_metadata()?, true)?;
            separate(vault, &root)?;
            publish(&root)?;
        }
        Err(e) => return Err(e.into()),
    }
    let path = root.join(BUNDLE);
    let before = path.symlink_metadata()?;
    ensure!(before.is_file() && plain(&before));
    let mut opts = File::options();
    opts.read(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        use windows_sys::Win32::Storage::FileSystem::FILE_FLAG_OPEN_REPARSE_POINT;
        opts.custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
    }
    let mut file = opts.open(&path)?;
    let m = file.metadata()?;
    ensure!(m.is_file() && plain(&m) && (1..=4096).contains(&m.len()));
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        ensure!(owned(&m) && m.mode() & 0o7777 == 0o600 && m.nlink() == 1);
        ensure!((m.dev(), m.ino()) == (before.dev(), before.ino()));
    }
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawHandle;
        use windows_sys::Win32::Storage::FileSystem::{
            BY_HANDLE_FILE_INFORMATION, GetFileInformationByHandle,
        };
        let mut info = BY_HANDLE_FILE_INFORMATION::default();
        // SAFETY: live file handle and writable output for this synchronous call.
        ensure!(unsafe { GetFileInformationByHandle(file.as_raw_handle(), &mut info) } != 0);
        ensure!(info.nNumberOfLinks == 1);
    }
    let mut bytes = Zeroizing::new(vec![0; m.len() as usize]);
    file.read_exact(&mut bytes)?;
    ensure!(file.metadata()?.len() == m.len());
    #[cfg(windows)]
    let bytes = dpapi(bytes, false)?;
    // The checksum detects accidental Unix corruption, not malicious edits
    // by the (trusted) owner. DPAPI additionally authenticates on Windows.
    ensure!(bytes.len() == 96 && checksum(&bytes[..64]).as_slice() == &bytes[64..]);
    let identity: &[u8; 32] = bytes[..32].try_into()?;
    let push: &[u8; 32] = bytes[32..64].try_into()?;
    ensure!(identity != push && *identity != [0; 32] && *push != [0; 32]);
    Ok((IdentityProtector::new(identity)?, DeliveryProtector::new(push)?))
}

fn checksum(keys: &[u8]) -> [u8; 32] {
    Sha256::new().chain_update(DOMAIN).chain_update(keys).finalize().into()
}

fn publish(root: &Path) -> Result<()> {
    let mut bytes: Bytes = Zeroizing::new(vec![0; 96]);
    OsRng.try_fill_bytes(&mut bytes[..64])?;
    let digest = checksum(&bytes[..64]);
    bytes[64..].copy_from_slice(&digest);
    #[cfg(windows)]
    let bytes = dpapi(bytes, true)?;
    let pending = root.join("pending");
    let mut opts = File::options();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut file = opts.open(&pending)?;
    file.write_all(&bytes)?;
    file.sync_all()?;
    drop(file);
    // Atomic no-replace. Remove only our own staging link. Any interruption
    // leaving two links or an empty directory fails closed on next startup.
    fs::hard_link(&pending, root.join(BUNDLE))?;
    fs::remove_file(pending)?;
    #[cfg(unix)]
    {
        File::open(root)?.sync_all()?;
        File::open(root.parent().unwrap())?.sync_all()?;
    }
    Ok(())
}

#[cfg(windows)]
fn dpapi(mut bytes: Bytes, protect: bool) -> Result<Bytes> {
    use std::ptr::{null, null_mut};
    use windows_sys::Win32::{
        Foundation::LocalFree,
        Security::Cryptography::{
            CRYPT_INTEGER_BLOB, CRYPTPROTECT_UI_FORBIDDEN, CryptProtectData, CryptUnprotectData,
        },
    };
    use zeroize::Zeroize;
    let input = CRYPT_INTEGER_BLOB { cbData: bytes.len().try_into()?, pbData: bytes.as_mut_ptr() };
    let mut output = CRYPT_INTEGER_BLOB::default();
    // SAFETY: bounded live input, valid output pointer, optional arguments
    // omitted. No LOCAL_MACHINE flag: bind to the current user and forbid UI.
    let ok = unsafe {
        if protect {
            CryptProtectData(&input, null(), null(), null(), null(), CRYPTPROTECT_UI_FORBIDDEN, &mut output)
        } else {
            CryptUnprotectData(
                &input,
                null_mut(),
                null(),
                null(),
                null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )
        }
    };
    ensure!(ok != 0 && !output.pbData.is_null());
    // SAFETY: on success DPAPI transfers an allocated buffer of cbData bytes.
    // Copy to a wiping owner, wipe the OS buffer, and release it exactly once.
    unsafe {
        let data = std::slice::from_raw_parts_mut(output.pbData, output.cbData as usize);
        let result = Zeroizing::new(data.to_vec());
        data.zeroize();
        LocalFree(output.pbData.cast());
        Ok(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{connect::identity::prepare, db::Db};

    #[tokio::test]
    async fn serialized_first_use_restart_and_loss() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let dir = tmp.path();
        let vault = dir.join("vault/master.key");
        let url = unum_proto::sqlite::url(&dir.join("core.db"));
        let a = Db::connect(&url).await?;
        let b = Db::connect(&url).await?;
        let ((first, _), (second, _)) =
            tokio::try_join!(load(&a.pool, dir, &vault), load(&b.pool, dir, &vault))?;
        let server = prepare(&a.pool, Some(&first), false).await?.unwrap().server_id;
        assert_eq!(prepare(&b.pool, Some(&second), false).await?.unwrap().server_id, server);
        let (restored, _) = load(&a.pool, dir, &vault).await?;
        assert_eq!(prepare(&a.pool, Some(&restored), false).await?.unwrap().server_id, server);
        fs::rename(dir.join(DIRECTORY), dir.join("lost"))?;
        assert!(load(&a.pool, dir, &vault).await.is_err());
        assert!(!dir.join(DIRECTORY).exists());
        assert!(!vault.exists());
        Ok(())
    }

    #[tokio::test]
    async fn registration_or_history_blocks_provisioning() -> Result<()> {
        for sql in [
            "UPDATE connect_registration SET generation='00000000-0000-0000-0000-000000000000',sealed=zeroblob(60)",
            "INSERT INTO connect_remote_targets(server_id,device_id,owner_id) VALUES ('s','d','o')",
            "UPDATE connect_identity SET state='legacy'",
            "DELETE FROM connect_identity",
        ] {
            let tmp = tempfile::tempdir()?;
            let dir = tmp.path();
            let db = Db::connect("sqlite::memory:").await?;
            sqlx::query(sql).execute(&db.pool).await?;
            assert!(load(&db.pool, dir, &dir.join("vault")).await.is_err());
            assert!(!dir.join(DIRECTORY).exists());
        }
        Ok(())
    }

    #[test]
    fn no_replacement_redirection_or_partial_recovery() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let dir = tmp.path();
        let root = dir.join(DIRECTORY);
        let path = root.join(BUNDLE);
        let vault = dir.join("vault");
        assert!(open_or_create(dir, &path, true).is_err());
        assert!(!root.exists());
        open_or_create(dir, &vault, true)?;
        let original = Zeroizing::new(fs::read(&path)?);
        #[cfg(windows)]
        {
            let clear = dpapi(original.clone(), false)?;
            assert_eq!(clear.len(), 96);
            assert!(!original.windows(32).any(|v| v == &clear[..32] || v == &clear[32..64]));
        }
        assert!(open_or_create(dir, &path, true).is_err());
        assert!(publish(&root).is_err());
        assert!(*original == fs::read(&path)?);
        let alias = dir.join("alias");
        fs::hard_link(&path, &alias)?;
        assert!(open_or_create(dir, &vault, true).is_err());
        fs::rename(&path, dir.join("lost"))?;
        assert!(open_or_create(dir, &vault, true).is_err());
        assert!(!path.exists());
        fs::write(&path, b"corrupt")?;
        assert!(open_or_create(dir, &vault, true).is_err());
        assert_eq!(fs::read(path)?, b"corrupt");
        Ok(())
    }

    #[cfg(unix)]
    #[test]
    fn private_modes_and_no_symlinks() -> Result<()> {
        use std::os::unix::fs::{PermissionsExt, symlink};
        let tmp = tempfile::tempdir()?;
        let dir = tmp.path();
        let vault = dir.join("vault");
        let root = dir.join(DIRECTORY);
        let path = root.join(BUNDLE);
        open_or_create(dir, &vault, true)?;
        assert_eq!(root.metadata()?.permissions().mode() & 0o777, 0o700);
        assert_eq!(path.metadata()?.permissions().mode() & 0o777, 0o600);
        fs::set_permissions(&path, fs::Permissions::from_mode(0o640))?;
        assert!(open_or_create(dir, &vault, true).is_err());
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600))?;
        fs::rename(&path, &vault)?;
        symlink(&vault, &path)?;
        assert!(open_or_create(dir, &dir.join("other"), true).is_err());
        Ok(())
    }
}
