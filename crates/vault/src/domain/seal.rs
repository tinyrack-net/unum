//! Sealed storage: AES-256-GCM with a random 96-bit nonce per value.
//!
//! The master key never leaves this process. The secret's id and kind are
//! bound as associated data, so a ciphertext copied onto another row fails to
//! open instead of decrypting as that row's secret.

use aes_gcm::{
    Aes256Gcm, Key, Nonce,
    aead::{Aead, KeyInit, Payload},
};
use anyhow::{Context, Result, anyhow, bail};
use rand::RngCore;
use zeroize::{Zeroize, Zeroizing};

pub const KEY_LEN: usize = 32;
const NONCE_LEN: usize = 12;
/// Sealed format version, the first byte of every sealed value.
const VERSION: u8 = 1;

pub struct Sealer {
    cipher: Aes256Gcm,
}

impl Sealer {
    pub fn new(mut key: [u8; KEY_LEN]) -> Self {
        let cipher = Aes256Gcm::new(&Key::<Aes256Gcm>::from(key));
        key.zeroize();
        Self { cipher }
    }

    /// Loads the master key file, creating it (mode 0600) when missing.
    pub fn from_key_file(path: &std::path::Path, create: bool) -> Result<Self> {
        let key = match std::fs::read(path) {
            Ok(bytes) => {
                let bytes = Zeroizing::new(bytes);
                if bytes.len() != KEY_LEN {
                    bail!("{} must hold exactly {KEY_LEN} bytes", path.display());
                }
                let mut key = [0u8; KEY_LEN];
                key.copy_from_slice(&bytes);
                key
            }
            Err(e) if create && e.kind() == std::io::ErrorKind::NotFound => {
                let mut key = [0u8; KEY_LEN];
                rand::rngs::OsRng.fill_bytes(&mut key);
                if let Some(dir) = path.parent() {
                    std::fs::create_dir_all(dir)?;
                }
                write_private(path, &key).with_context(|| format!("create {}", path.display()))?;
                key
            }
            Err(e) => return Err(e).with_context(|| format!("read {}", path.display())),
        };
        Ok(Self::new(key))
    }

    pub fn seal(&self, plaintext: &[u8], aad: &[u8]) -> Result<Vec<u8>> {
        let mut nonce = [0u8; NONCE_LEN];
        rand::rngs::OsRng.fill_bytes(&mut nonce);
        let ct = self
            .cipher
            .encrypt(&Nonce::from(nonce), Payload { msg: plaintext, aad })
            .map_err(|_| anyhow!("seal failed"))?;
        let mut out = Vec::with_capacity(1 + NONCE_LEN + ct.len());
        out.push(VERSION);
        out.extend_from_slice(&nonce);
        out.extend_from_slice(&ct);
        Ok(out)
    }

    pub fn open(&self, sealed: &[u8], aad: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
        if sealed.len() < 1 + NONCE_LEN || sealed[0] != VERSION {
            bail!("unknown sealed format");
        }
        let (nonce, ct) = sealed[1..].split_at(NONCE_LEN);
        let nonce: [u8; NONCE_LEN] = nonce.try_into().expect("split at NONCE_LEN");
        let pt = self
            .cipher
            .decrypt(&Nonce::from(nonce), Payload { msg: ct, aad })
            .map_err(|_| anyhow!("secret could not be opened"))?;
        Ok(Zeroizing::new(pt))
    }
}

#[cfg(unix)]
fn write_private(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::{io::Write, os::unix::fs::OpenOptionsExt};
    let mut f = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(path)?;
    f.write_all(bytes)
}

#[cfg(not(unix))]
fn write_private(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    std::fs::OpenOptions::new().write(true).create_new(true).open(path)?.write_all(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn missing_external_key_is_never_generated() {
        let path = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        assert!(Sealer::from_key_file(&path, false).is_err());
        assert!(!path.exists());
    }

    fn sealer() -> Sealer {
        Sealer::new([7u8; KEY_LEN])
    }

    #[test]
    fn round_trips() {
        let s = sealer();
        let sealed = s.seal(b"hunter2", b"id-1").unwrap();
        assert_eq!(&*s.open(&sealed, b"id-1").unwrap(), b"hunter2");
    }

    #[test]
    fn ciphertext_never_contains_plaintext() {
        let sealed = sealer().seal(b"hunter2hunter2", b"id").unwrap();
        assert!(!sealed.windows(7).any(|w| w == b"hunter2"));
    }

    #[test]
    fn each_seal_uses_a_fresh_nonce() {
        let s = sealer();
        assert_ne!(s.seal(b"x", b"a").unwrap(), s.seal(b"x", b"a").unwrap());
    }

    #[test]
    fn moving_a_ciphertext_to_another_id_fails() {
        let s = sealer();
        let sealed = s.seal(b"secret", b"id-1").unwrap();
        assert!(s.open(&sealed, b"id-2").is_err());
    }

    #[test]
    fn tampering_fails() {
        let s = sealer();
        let mut sealed = s.seal(b"secret", b"id").unwrap();
        let last = sealed.len() - 1;
        sealed[last] ^= 1;
        assert!(s.open(&sealed, b"id").is_err());
    }

    #[test]
    fn another_key_cannot_open() {
        let sealed = sealer().seal(b"secret", b"id").unwrap();
        assert!(Sealer::new([8u8; KEY_LEN]).open(&sealed, b"id").is_err());
    }
}
