//! Read-only, independently provisioned raw wrapping key. No local fallback.
use crate::store::connect::delivery::DeliveryProtector;
use anyhow::{Result, anyhow};
use std::{
    fs::File,
    io::{self, Read},
    path::Path,
};

pub(super) fn load(
    path: &Path,
    vault: &Path,
    cert: &Path,
    tls: &Path,
    management: Option<&Path>,
) -> Result<DeliveryProtector> {
    let invalid = || anyhow!("invalid Connect push protection configuration");
    let reserved = [Some(vault), Some(cert), Some(tls), management];
    let key = read_private(path, reserved.into_iter().flatten()).map_err(|_| invalid())?;
    DeliveryProtector::new(&key).map_err(|_| invalid())
}

pub(super) fn automatic_push(path: &Path, vault: &Path, identity: &Path) -> Result<DeliveryProtector> {
    let key = read_private(path, [vault, identity].into_iter())
        .map_err(|_| anyhow!("invalid Connect push protection configuration"))?;
    DeliveryProtector::new(&key)
}

pub(super) fn identity_key(
    path: &Path,
    vault: &Path,
    push: Option<&Path>,
    management: Option<&Path>,
) -> Result<super::identity::IdentityProtector> {
    let reserved = [Some(vault), push, management];
    let key = read_private(path, reserved.into_iter().flatten())
        .map_err(|_| anyhow!("invalid Connect identity protection configuration"))?;
    super::identity::IdentityProtector::new(&key)
}

fn read_private<'a>(
    path: &Path,
    reserved: impl Iterator<Item = &'a Path>,
) -> io::Result<zeroize::Zeroizing<[u8; 32]>> {
    let mut file = open_private(path, reserved)?;
    let mut key = zeroize::Zeroizing::new([0; 32]);
    file.read_exact(&mut *key)?;
    if file.read(&mut [0])? != 0 {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    Ok(key)
}

fn open_private<'a>(path: &Path, reserved: impl Iterator<Item = &'a Path>) -> io::Result<File> {
    let path = path.canonicalize()?;
    if !path.is_file() {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let file = File::open(&path)?;
    let meta = file.metadata()?;
    if !meta.is_file() || meta.len() != 32 {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if meta.mode() & 0o077 != 0 || meta.nlink() != 1 {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
    }
    // As for the relay bearer, Windows deployments must supply a private ACL.
    #[cfg(windows)]
    require_single_link(&file)?;
    check_reserved(&file, reserved)?;
    Ok(file)
}

// Compare file identities, not just path spellings. For reserved paths we
// only need metadata; do not open Vault with data-read access on Windows.
fn check_reserved<'a>(file: &File, reserved: impl Iterator<Item = &'a Path>) -> io::Result<()> {
    #[cfg(windows)]
    let current = same_file::Handle::from_file(file.try_clone()?)?;
    #[cfg(unix)]
    let current = file.metadata()?;
    for other in reserved {
        let other = match other.canonicalize() {
            Ok(p) => p,
            // The local vault may not have been initialized yet.
            Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
            Err(e) => return Err(e),
        };
        #[cfg(windows)]
        let same = {
            use std::os::windows::fs::OpenOptionsExt;
            let metadata = File::options().access_mode(0).open(other)?;
            current == same_file::Handle::from_file(metadata)?
        };
        #[cfg(unix)]
        let same = {
            use std::os::unix::fs::MetadataExt;
            let m = other.metadata()?;
            (m.dev(), m.ino()) == (current.dev(), current.ino())
        };
        if same {
            return Err(io::ErrorKind::InvalidInput.into());
        }
    }
    Ok(())
}

pub(super) fn distinct<'a>(path: &Path, reserved: impl IntoIterator<Item = &'a Path>) -> Result<()> {
    let invalid = || anyhow!("Connect requires dedicated credential files");
    let file = File::open(path).map_err(|_| invalid())?;
    check_reserved(&file, reserved.into_iter()).map_err(|_| invalid())
}

// Stable std does not expose the Windows hard-link count. Reject ambiguous files.
#[cfg(windows)]
fn require_single_link(file: &File) -> io::Result<()> {
    use std::os::windows::io::{AsRawHandle, RawHandle};
    #[repr(C)]
    #[derive(Default)]
    struct FileStandardInfo {
        allocation_size: i64,
        end_of_file: i64,
        number_of_links: u32,
        delete_pending: u8,
        directory: u8,
    }
    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn GetFileInformationByHandleEx(
            handle: RawHandle,
            class: i32,
            info: *mut FileStandardInfo,
            size: u32,
        ) -> i32;
    }
    let mut info = FileStandardInfo::default();
    // SAFETY: class 1 is FileStandardInfo; the live handle and writable C layout
    // buffer of the indicated size remain valid throughout the synchronous call.
    let ok = unsafe {
        GetFileInformationByHandleEx(file.as_raw_handle(), 1, &mut info, size_of::<FileStandardInfo>() as u32)
    };
    if ok == 0 || info.number_of_links != 1 {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, io::Write};

    #[test]
    fn read_only_exact_length_and_redacted_failures() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("private-test-path");
        let unused = dir.path().join("not-initialized");
        let read = || load(&path, &unused, &unused, &unused, None);
        assert!(read().is_err());
        assert!(!path.exists());
        let mut opts = File::options();
        opts.create_new(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        opts.open(&path)?.write_all(&[b'Q'; 31])?;
        for size in [31, 33, 64] {
            fs::write(&path, vec![b'Q'; size])?;
            let err = read().err().unwrap();
            assert_eq!(format!("{err:?}"), "invalid Connect push protection configuration");
        }
        fs::write(&path, [b'Q'; 32])?;
        read()?;
        assert_eq!(fs::read(&path)?, [b'Q'; 32]);
        assert!(load(&path, &path, &unused, &unused, None).is_err());
        assert!(load(&path, &unused, &path, &unused, None).is_err());
        assert!(load(&path, &unused, &unused, &path, None).is_err());
        assert!(load(&path, &unused, &unused, &unused, Some(&path)).is_err());
        let alias = dir.path().join("alias");
        fs::hard_link(&path, &alias)?;
        assert!(load(&path, &alias, &unused, &unused, None).is_err());
        Ok(())
    }

    #[cfg(unix)]
    #[test]
    fn rejects_public_mode() -> Result<()> {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("synthetic");
        fs::write(&path, [7; 32])?;
        fs::set_permissions(&path, fs::Permissions::from_mode(0o640))?;
        assert!(open_private(&path, std::iter::empty()).is_err());
        Ok(())
    }
}
