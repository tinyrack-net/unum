//! RFC 7516 Compact JWE, restricted to the Connect provider's direct-key profile.
use anyhow::{Result, anyhow, ensure};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD as B64};
use ring::{
    aead,
    rand::{SecureRandom, SystemRandom},
};
use unum_proto::connect::ConnectPushEvent;
use uuid::Uuid;

const HEADER: &[u8] = br#"{"alg":"dir","enc":"A256GCM"}"#;

/// Inject independently provisioned, per-device server-to-device push material only.
/// Session IDs bind the destination; session credentials are never key material.
pub(crate) struct DevicePushKey {
    server_id: Uuid,
    account_id: Uuid,
    session_id: Uuid,
    key: aead::LessSafeKey,
}

impl DevicePushKey {
    pub(crate) fn new(
        server_id: Uuid,
        account_id: Uuid,
        session_id: Uuid,
        push_key: &[u8; 32],
    ) -> Result<Self> {
        let key = aead::UnboundKey::new(&aead::AES_256_GCM, push_key)
            .map_err(|_| anyhow!("invalid device push key"))?;
        Ok(Self { server_id, account_id, session_id, key: aead::LessSafeKey::new(key) })
    }

    pub(crate) fn encrypt(&self, event: &ConnectPushEvent) -> Result<String> {
        ensure!(
            event.server_id == self.server_id
                && event.account_id == self.account_id
                && event.session_id == self.session_id,
            "push destination mismatch"
        );
        ensure!(event.v == 1 && event.issued_at < event.expires_at, "invalid push event");
        let protected = B64.encode(HEADER);
        let mut data = serde_json::to_vec(event)?;
        // A retry retains event_id but must never derive its nonce from that ID.
        let mut iv = [0; aead::NONCE_LEN];
        SystemRandom::new().fill(&mut iv).map_err(|_| anyhow!("push nonce generation failed"))?;
        let tag = self
            .key
            .seal_in_place_separate_tag(
                aead::Nonce::assume_unique_for_key(iv),
                aead::Aad::from(protected.as_bytes()),
                &mut data,
            )
            .map_err(|_| anyhow!("push encryption failed"))?;
        // Direct key management leaves the encrypted-key segment empty.
        Ok(format!("{protected}..{}.{}.{}", B64.encode(iv), B64.encode(data), B64.encode(tag)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use aes_gcm::{
        Aes256Gcm, KeyInit,
        aead::{Aead, Payload},
    };
    use rand::{RngCore, rngs::OsRng};
    use unum_proto::client::ActivityNotification;

    fn event() -> ConnectPushEvent {
        ConnectPushEvent {
            v: 1,
            event_id: Uuid::new_v4(),
            server_id: Uuid::new_v4(),
            account_id: Uuid::new_v4(),
            session_id: Uuid::new_v4(),
            conversation_id: Uuid::new_v4(),
            revision: 42,
            event: ActivityNotification::Completed,
            elapsed_ms: Some(1500),
            issued_at: 1700000000,
            expires_at: 1700000060,
        }
    }

    fn material() -> [u8; 32] {
        let mut bytes = [0; 32];
        OsRng.fill_bytes(&mut bytes);
        bytes
    }

    // Independent RustCrypto receiver. Enforce providers.ts compact() before opening.
    fn receive(key: &[u8; 32], compact: &str) -> Option<ConnectPushEvent> {
        if compact.len() > 4096 {
            return None;
        }
        let [header, "", iv, data, tag]: [&str; 5] =
            compact.split('.').collect::<Vec<_>>().try_into().ok()?
        else {
            return None;
        };
        let h: serde_json::Value = serde_json::from_slice(&B64.decode(header).ok()?).ok()?;
        if h != serde_json::json!({"alg":"dir","enc":"A256GCM"}) {
            return None;
        }
        let iv: [u8; 12] = B64.decode(iv).ok()?.try_into().ok()?;
        let mut sealed = B64.decode(data).ok()?;
        let tag: [u8; 16] = B64.decode(tag).ok()?.try_into().ok()?;
        if sealed.is_empty() {
            return None;
        }
        sealed.extend_from_slice(&tag);
        let plaintext = Aes256Gcm::new_from_slice(key)
            .ok()?
            .decrypt(&iv.into(), Payload { msg: &sealed, aad: header.as_bytes() })
            .ok()?;
        serde_json::from_slice(&plaintext).ok()
    }

    #[test]
    fn compact_interop_and_retry() -> Result<()> {
        let mut e = event();
        let key = material();
        let sender = DevicePushKey::new(e.server_id, e.account_id, e.session_id, &key)?;
        let first = sender.encrypt(&e)?;
        let retry = sender.encrypt(&e)?;
        assert!(first.split('.').nth(2) != retry.split('.').nth(2));
        assert_eq!(receive(&key, &first), Some(e.clone()));
        assert_eq!(receive(&key, &retry), Some(e.clone()));
        e.elapsed_ms = None;
        e.event = ActivityNotification::Waiting;
        assert_eq!(receive(&key, &sender.encrypt(&e)?), Some(e));
        Ok(())
    }

    #[test]
    fn authenticates_header_and_body_and_binds_destination() -> Result<()> {
        let e = event();
        let key = material();
        let sender = DevicePushKey::new(e.server_id, e.account_id, e.session_id, &key)?;
        let compact = sender.encrypt(&e)?;
        assert!(receive(&material(), &compact).is_none());
        let parts: Vec<_> = compact.split('.').collect();
        for i in [0, 2, 3, 4] {
            let mut altered = parts.clone();
            let mut bytes = B64.decode(parts[i])?;
            if i == 0 {
                bytes.push(b' ');
            } else {
                bytes[0] ^= 1;
            }
            let encoded = B64.encode(bytes);
            altered[i] = &encoded;
            assert!(receive(&key, &altered.join(".")).is_none());
        }
        for other in [
            ConnectPushEvent { session_id: Uuid::new_v4(), ..e.clone() },
            ConnectPushEvent { account_id: Uuid::new_v4(), ..e.clone() },
            ConnectPushEvent { server_id: Uuid::new_v4(), ..e },
        ] {
            assert!(sender.encrypt(&other).is_err());
        }
        Ok(())
    }
}
