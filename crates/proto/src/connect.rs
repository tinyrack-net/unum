//! Connect invitation payload. QR framing and URL policy belong to core.

pub mod http;
pub mod stream;

use std::fmt;

use serde::de::Error as _;
use serde::ser::Error as _;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use uuid::{Uuid, Variant, Version};

#[derive(Clone, PartialEq, Eq)]
pub struct ConnectInvite {
    pub v: u8,
    pub server_id: Uuid,
    pub server_name: Option<String>,
    pub invite_id: Uuid,
    /// 32 random bytes, encoded as unpadded base64url.
    pub secret: String,
    /// SHA-256 of the DER server leaf certificate, encoded as unpadded base64url.
    pub fingerprint: String,
    /// Unix seconds.
    pub expires_at: i64,
    pub direct_url: Option<String>,
    pub relay_url: Option<String>,
    pub remote: bool,
    pub push: bool,
}

impl fmt::Debug for ConnectInvite {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ConnectInvite")
            .field("v", &self.v)
            .field("secret", &"[REDACTED]")
            .finish_non_exhaustive()
    }
}

// Keep the derived codec private so both directions go through validation
// and serde diagnostics cannot echo untrusted strings or field names.
#[derive(Serialize, Deserialize)]
#[serde(remote = "ConnectInvite", deny_unknown_fields)]
struct WireInvite {
    v: u8,
    server_id: Uuid,
    #[serde(default, skip_serializing_if = "Option::is_none", deserialize_with = "read_server_name")]
    server_name: Option<String>,
    invite_id: Uuid,
    secret: String,
    fingerprint: String,
    expires_at: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    direct_url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    relay_url: Option<String>,
    remote: bool,
    push: bool,
}

fn is_base64url_32(value: &str) -> bool {
    // 256 bits occupy 43 sextets; the last two bits must be zero.
    let bytes = value.as_bytes();
    bytes.len() == 43
        && bytes[..42].iter().all(|b| b.is_ascii_alphanumeric() || matches!(*b, b'-' | b'_'))
        && b"AEIMQUYcgkosw048".contains(&bytes[42])
}

/// Validate the raw label before trimming so boundary controls cannot disappear.
fn label(value: &str, limit: usize) -> Option<&str> {
    if value.chars().any(|c| {
        c.is_control()
            || matches!(c,
        '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
    }) {
        return None;
    }
    let trimmed = value.trim();
    (!trimmed.is_empty() && trimmed.chars().count() <= limit).then_some(trimmed)
}

pub fn connect_device_name(value: &str) -> Option<&str> {
    label(value, 80)
}

pub fn connect_server_name(value: &str) -> Option<&str> {
    label(value, 64)
}

fn read_server_name<'de, D: Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    String::deserialize(d).map(Some)
}

impl ConnectInvite {
    fn validate(&self) -> Result<(), &'static str> {
        if self.server_name.as_deref().is_some_and(|name| connect_server_name(name) != Some(name)) {
            return Err("invalid server name");
        }
        for id in [self.server_id, self.invite_id] {
            if id.get_variant() != Variant::RFC4122 || id.get_version() != Some(Version::Random) {
                return Err("expected UUIDv4 in connect invite");
            }
        }
        if !is_base64url_32(&self.secret) || !is_base64url_32(&self.fingerprint) {
            return Err("expected 32 bytes of unpadded base64url in connect invite");
        }
        Ok(())
    }
}

impl Serialize for ConnectInvite {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        self.validate().map_err(S::Error::custom)?;
        WireInvite::serialize(self, serializer)
            .map_err(|_| S::Error::custom("cannot serialize connect invite"))
    }
}

impl<'de> Deserialize<'de> for ConnectInvite {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let invite =
            WireInvite::deserialize(deserializer).map_err(|_| D::Error::custom("invalid connect invite"))?;
        invite.validate().map_err(D::Error::custom)?;
        Ok(invite)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{from_value, to_value};

    fn sample() -> ConnectInvite {
        ConnectInvite {
            v: 1,
            server_id: Uuid::new_v4(),
            server_name: None,
            invite_id: Uuid::new_v4(),
            secret: format!("{}A", "-_".repeat(21)),
            fingerprint: "A".repeat(43),
            expires_at: 4_000_000_000,
            direct_url: None,
            relay_url: None,
            remote: true,
            push: false,
        }
    }

    #[test]
    fn device_patch_requires_one_explicit_operation() {
        for bad in [
            r#"{}"#,
            r#"[]"#,
            r#""push""#,
            r#"{"name":null}"#,
            r#"{"name":"a","name":"b"}"#,
            r#"{"push":true}"#,
            r#"{"remote":true}"#,
            r#"{"push":null}"#,
            r#"{"remote":0}"#,
            r#"{"remote":false,"push":false}"#,
            r#"{"name":"x","extra":0}"#,
            r#"{"name":"x","push":false}"#,
            r#"{"unknown":false}"#,
        ] {
            assert!(serde_json::from_str::<PatchConnectDevice>(bad).is_err(), "{bad}");
        }
        for ok in [r#"{"name":"phone"}"#, r#"{"push":false}"#, r#"{"remote":false}"#] {
            assert!(serde_json::from_str::<PatchConnectDevice>(ok).is_ok());
        }
    }

    #[test]
    fn safe_optional_display_labels() {
        let mut invite = sample();
        let mut legacy = to_value(&invite).unwrap();
        assert!(legacy.get("server_name").is_none());
        legacy["server_name"] = serde_json::Value::Null;
        assert!(from_value::<ConnectInvite>(legacy).is_err());
        for bad in ["", " ", "a\n", "\tb", "a\u{85}", "a\u{2028}", "\u{202e}a", "a\u{2066}"] {
            assert!(connect_device_name(bad).is_none());
            invite.server_name = Some(bad.into());
            assert!(to_value(&invite).is_err());
        }
        assert_eq!(connect_device_name("  phone  "), Some("phone"));
        assert!(connect_device_name(&"a".repeat(81)).is_none());
        assert!(connect_device_name(&"\u{1f4f1}".repeat(80)).is_some());
        invite.server_name = Some("\u{1f4f1}".repeat(64));
        let wire = to_value(&invite).unwrap();
        assert_eq!(from_value::<ConnectInvite>(wire).unwrap(), invite);
        invite.server_name = Some("x".repeat(65));
        assert!(to_value(&invite).is_err());
        let old = serde_json::json!({"push":true,"remote":false});
        let grant: IssueConnectInvite = from_value(old.clone()).unwrap();
        assert!(!grant.include_server_name);
        assert_eq!(to_value(grant).unwrap(), old);
    }

    #[test]
    fn roundtrip_omits_each_absent_url() {
        for direct in [false, true] {
            for relay in [false, true] {
                let mut invite = sample();
                invite.direct_url = direct.then(|| "https://direct.invalid".into());
                invite.relay_url = relay.then(|| "https://relay.invalid".into());
                let wire = to_value(&invite).unwrap();
                assert_eq!(wire.get("direct_url").is_some(), direct);
                assert_eq!(wire.get("relay_url").is_some(), relay);
                assert_eq!(from_value::<ConnectInvite>(wire).unwrap(), invite);
            }
        }
    }

    #[test]
    fn rejects_invalid_ids_and_encodings() {
        let mut invite = sample();
        for key in ["server_id", "invite_id"] {
            let mut wire = to_value(&invite).unwrap();
            wire[key] = Uuid::nil().to_string().into();
            assert!(from_value::<ConnectInvite>(wire).is_err());
        }
        for key in ["secret", "fingerprint"] {
            for bad in ["A".repeat(42), "B".repeat(43), "+".repeat(43), "A".repeat(43) + "="] {
                let mut wire = to_value(&invite).unwrap();
                wire[key] = bad.into();
                assert!(from_value::<ConnectInvite>(wire).is_err());
            }
        }
        invite.secret.push('=');
        let err = to_value(&invite).unwrap_err();
        assert!(!err.to_string().contains(&invite.secret));
    }

    #[test]
    fn debug_and_unknown_field_errors_do_not_echo_secrets() {
        let invite = sample();
        assert!(!format!("{invite:?}").contains(&invite.secret));
        let mut wire = to_value(&invite).unwrap();
        wire[invite.secret.as_str()] = true.into();
        let err = from_value::<ConnectInvite>(wire).unwrap_err();
        assert!(!format!("{err} {err:?}").contains(&invite.secret));
    }
}

/// A registered device. Its ID is the backing session ID, not a bearer token.
#[derive(Clone, Serialize, Deserialize)]
pub struct ConnectDeviceView {
    pub id: Uuid,
    pub name: String,
    pub fingerprint: String,
    pub push: bool,
    pub remote: bool,
    pub current: bool,
    /// Unix seconds; absent on older servers.
    pub created_at: Option<u64>,
    pub last_seen: Option<u64>,
    pub platform: Option<String>,
}

/// Externally tagged: exactly one operation, including on duplicate JSON keys.
#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PatchConnectDevice {
    Name(String),
    Push(#[serde(deserialize_with = "withdraw_only")] ()),
    Remote(#[serde(deserialize_with = "withdraw_only")] ()),
}

fn withdraw_only<'de, D: Deserializer<'de>>(d: D) -> Result<(), D::Error> {
    if bool::deserialize(d)? {
        return Err(D::Error::custom("device consent required"));
    }
    Ok(())
}

/// Approver-only view. The fingerprint is the claiming device's, not the server's.
#[derive(Clone, Serialize, Deserialize)]
pub struct ConnectInviteStatus {
    pub id: Uuid,
    pub expires_at: u64,
    pub push: bool,
    pub remote: bool,
    pub name: Option<String>,
    pub fingerprint: Option<String>,
    pub approved: bool,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ApproveConnectInvite {
    pub fingerprint: String,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct IssueConnectInvite {
    /// Older v1 readers reject unknown QR fields. Only emit the extension on request.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub include_server_name: bool,
    pub push: bool,
    pub remote: bool,
}

/// Creation only: link contains the one-time credential. No Debug or status conversion.
#[derive(Serialize, Deserialize)]
pub struct IssuedConnectInvite {
    pub id: Uuid,
    pub expires_at: u64,
    pub link: String,
}

/// Maximum encoded frame size, including the terminating LF.
pub const CONNECT_PAIR_FRAME_BYTES: usize = 4096;

/// Only inside a verified mTLS stream. The peer identity is never a field.
/// Empty struct variants (not unit variants) enforce deny_unknown_fields.
#[derive(Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum ConnectPairRequest {
    Claim { server_id: Uuid, invite_id: Uuid, secret: String, name: String },
    Poll {},
}

/// Native-only pairing wire. Never mirror handoff credentials into Dart or Debug.
pub struct RemoteHandoff {
    pub device_id: Uuid,
    pub refresh: String,
}

/// Native-only pairing wire. Never mirror handoff credentials into Dart or Debug.
pub struct PushHandoff {
    pub device_id: Uuid,
    pub refresh: String,
    pub key: String,
}

fn valid_handoff(device_id: Uuid, refresh: &str) -> bool {
    device_id.get_variant() == Variant::RFC4122
        && device_id.get_version() == Some(Version::Random)
        && refresh.len() == 64
        && refresh.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

// As with WireInvite, validate both directions and keep serde diagnostics credential-free.
#[derive(Serialize, Deserialize)]
#[serde(remote = "RemoteHandoff", deny_unknown_fields)]
struct WireRemoteHandoff {
    device_id: Uuid,
    refresh: String,
}

#[derive(Serialize, Deserialize)]
#[serde(remote = "PushHandoff", deny_unknown_fields)]
struct WirePushHandoff {
    device_id: Uuid,
    refresh: String,
    key: String,
}

impl RemoteHandoff {
    fn valid(&self) -> bool {
        valid_handoff(self.device_id, &self.refresh)
    }
}

impl PushHandoff {
    fn valid(&self) -> bool {
        valid_handoff(self.device_id, &self.refresh) && is_base64url_32(&self.key)
    }
}

macro_rules! handoff_codec {
    ($handoff:ident, $wire:ident) => {
        impl Serialize for $handoff {
            fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                if !self.valid() {
                    return Err(S::Error::custom("invalid connect handoff"));
                }
                $wire::serialize(self, serializer)
                    .map_err(|_| S::Error::custom("cannot serialize connect handoff"))
            }
        }

        impl<'de> Deserialize<'de> for $handoff {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                let value = $wire::deserialize(deserializer)
                    .map_err(|_| D::Error::custom("invalid connect handoff"))?;
                if !value.valid() {
                    return Err(D::Error::custom("invalid connect handoff"));
                }
                Ok(value)
            }
        }
    };
}

handoff_codec!(RemoteHandoff, WireRemoteHandoff);
handoff_codec!(PushHandoff, WirePushHandoff);

/// Paired is terminal and contains creation-only credentials. No Debug.
#[derive(Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum ConnectPairResponse {
    Claimed {},
    Pending {},
    Paired {
        session_id: Uuid,
        account_id: Uuid,
        token: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        remote: Option<RemoteHandoff>,
        #[serde(skip_serializing_if = "Option::is_none")]
        push: Option<Box<PushHandoff>>,
        /// Authenticated HTTPS origin for native refresh. Not a URL from the outer socket.
        #[serde(skip_serializing_if = "Option::is_none")]
        relay_origin: Option<String>,
        /// The registered direct origin, authenticated by the pinned server.
        #[serde(skip_serializing_if = "Option::is_none")]
        direct_origin: Option<String>,
    },
    Error {},
}

#[cfg(test)]
mod handoff_tests {
    use super::*;
    use serde_json::{from_str, from_value, json, to_string, to_value};

    #[test]
    fn paired_wire_order_and_independent_omission() {
        let id = Uuid::new_v4();
        let refresh = "ab01".repeat(16);
        let key = format!("{}A", "-_".repeat(21));
        for remote in [false, true] {
            for push in [false, true] {
                let mut wire = format!(
                    r#"{{"type":"paired","session_id":"{id}","account_id":"{id}","token":"synthetic""#
                );
                if remote {
                    wire.push_str(&format!(r#","remote":{{"device_id":"{id}","refresh":"{refresh}"}}"#));
                }
                if push {
                    wire.push_str(&format!(
                        r#","push":{{"device_id":"{id}","refresh":"{refresh}","key":"{key}"}}"#
                    ));
                }
                if remote || push {
                    wire.push_str(r#","relay_origin":"https://relay.invalid""#);
                }
                wire.push('}');
                let response: ConnectPairResponse = from_str(&wire).unwrap();
                assert_eq!(to_string(&response).unwrap(), wire);
            }
        }
    }

    #[test]
    fn rejects_malformed_or_extra_handoff_fields() {
        let id = Uuid::new_v4();
        let refresh = "a".repeat(64);
        let key = "A".repeat(43);
        let wire = json!({
            "type": "paired", "session_id": id, "account_id": id, "token": "synthetic",
            "remote": {"device_id": id, "refresh": refresh},
            "push": {"device_id": id, "refresh": refresh, "key": key}
        });
        for kind in ["remote", "push"] {
            for (field, value) in [
                ("device_id", json!(Uuid::nil())),
                ("device_id", json!("00000000-0000-4000-0000-000000000000")),
                ("refresh", json!("a".repeat(63))),
                ("refresh", json!("A".repeat(64))),
                ("refresh", json!("g".repeat(64))),
                (refresh.as_str(), json!(true)),
            ] {
                let mut bad = wire.clone();
                bad[kind][field] = value;
                let err = from_value::<ConnectPairResponse>(bad).err().unwrap();
                assert!(!format!("{err:?}").contains(&refresh));
            }
        }
        for bad_key in ["A".repeat(42), "B".repeat(43), "+".repeat(42) + "A", key + "="] {
            let mut bad = wire.clone();
            bad["push"]["key"] = bad_key.into();
            assert!(from_value::<ConnectPairResponse>(bad).is_err());
        }
        assert!(from_value::<RemoteHandoff>(wire["push"].clone()).is_err());
        assert!(from_value::<PushHandoff>(wire["remote"].clone()).is_err());
        assert!(to_value(RemoteHandoff { device_id: id, refresh: "F".repeat(64) }).is_err());
        assert!(to_value(PushHandoff { device_id: id, refresh, key: "B".repeat(43) }).is_err());
    }
}

/// Content-free notification metadata. Times are Unix seconds, not milliseconds.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ConnectPushEvent {
    #[serde(deserialize_with = "push_version")]
    pub v: u8,
    #[serde(deserialize_with = "push_event_id")]
    pub event_id: Uuid,
    pub server_id: Uuid,
    pub account_id: Uuid,
    pub session_id: Uuid,
    pub conversation_id: Uuid,
    pub revision: u64,
    pub event: crate::client::ActivityNotification,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub elapsed_ms: Option<u64>,
    pub issued_at: u64,
    pub expires_at: u64,
}

fn push_version<'de, D: Deserializer<'de>>(d: D) -> Result<u8, D::Error> {
    match u8::deserialize(d)? {
        1 => Ok(1),
        _ => Err(D::Error::custom("unsupported push version")),
    }
}

fn push_event_id<'de, D: Deserializer<'de>>(d: D) -> Result<Uuid, D::Error> {
    let id = Uuid::deserialize(d)?;
    if id.get_variant() != Variant::RFC4122 || id.get_version() != Some(Version::Random) {
        return Err(D::Error::custom("expected UUIDv4 push event ID"));
    }
    Ok(id)
}

#[test]
fn push_wire_is_closed_and_versioned() {
    use serde_json::{from_value, json, to_value};
    let wire = json!({
        "v": 1, "event_id": Uuid::new_v4(), "server_id": Uuid::new_v4(),
        "account_id": Uuid::new_v4(), "session_id": Uuid::new_v4(),
        "conversation_id": Uuid::new_v4(), "revision": 3, "event": "waiting",
        "issued_at": 1700000000, "expires_at": 1700000060
    });
    let event: ConnectPushEvent = from_value(wire.clone()).unwrap();
    assert_eq!(to_value(event).unwrap(), wire);
    for (field, value) in [
        ("v", json!(2)),
        ("event_id", json!(Uuid::nil())),
        ("event", json!("running")),
        ("title", json!("private")),
    ] {
        let mut bad = wire.clone();
        bad[field] = value;
        assert!(from_value::<ConnectPushEvent>(bad).is_err());
    }
}

/// Native-only mTLS activation v1. Prefix followed by server, account and
/// session UUIDs (16 bytes each in network order), then 64 lowercase hex
/// ASCII bearer bytes. No terminator, client-selected path or peer identity.
pub const CONNECT_ACTIVATION_PREFIX: &[u8; 4] = b"UCA1";
pub const CONNECT_ACTIVATION_BYTES: usize = 4 + 3 * 16 + 64;

/// One TLS-protected reply, then close. No account data crosses the wire.
pub const CONNECT_SESSION_PATH: &str = "/connect/v1/session";
pub const CONNECT_ACTIVATION_REPLY_BYTES: usize = 4;
pub const CONNECT_ACTIVATION_OK: &[u8; CONNECT_ACTIVATION_REPLY_BYTES] = b"UCO1";
pub const CONNECT_ACTIVATION_REJECTED: &[u8; CONNECT_ACTIVATION_REPLY_BYTES] = b"UCR1";
pub const CONNECT_ACTIVATION_UNAVAILABLE: &[u8; CONNECT_ACTIVATION_REPLY_BYTES] = b"UCE1";

/// Deployment status for the administrator's direct, authenticated connection.
/// `enabled` describes consent, not proof that the relay is currently reachable.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ConnectSettingsState {
    Unavailable,
    Disabled,
    Starting,
    Active,
    Failed,
    Managed,
}

/// Deliberately excludes administrator settings and relay metadata.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ConnectCapabilities {
    pub remote_access_enabled: bool,
    pub mobile_notifications_enabled: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ConnectSettings {
    pub state: ConnectSettingsState,
    pub push_supported: bool,
    pub enabled: bool,
    pub remote_access_enabled: bool,
    pub mobile_notifications_enabled: bool,
    pub revision: i64,
    pub origin: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_origin: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SetupExternalServices {
    pub origin: String,
    pub policy: i64,
    pub remote_access_enabled: bool,
    pub mobile_notifications_enabled: bool,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ChangeConnectOrigin {
    pub revision: i64,
    pub origin: String,
    pub policy: i64,
}

/// The server compares the echoed origin against its own saved configuration.
/// This field is never a target for network requests.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct UpdateConnectSettings {
    pub enabled: bool,
    pub remote_access_enabled: bool,
    pub mobile_notifications_enabled: bool,
    pub revision: i64,
    pub origin: String,
    pub policy: i64,
}

#[cfg(test)]
mod settings_tests {
    use super::*;
    use serde_json::{from_value, json, to_value};

    #[test]
    fn administrator_status_has_only_public_fields() {
        use ConnectSettingsState::*;
        for (state, name) in [
            (Unavailable, "unavailable"),
            (Disabled, "disabled"),
            (Starting, "starting"),
            (Active, "active"),
            (Failed, "failed"),
            (Managed, "managed"),
        ] {
            let data = ConnectSettings {
                state,
                push_supported: false,
                remote_access_enabled: false,
                mobile_notifications_enabled: false,
                enabled: false,
                revision: 7,
                origin: None,
                default_origin: None,
            };
            assert_eq!(
                to_value(data).unwrap(),
                json!({"state":name,"enabled":false,"remote_access_enabled":false,"mobile_notifications_enabled":false,"push_supported":false,"revision":7,"origin":null})
            );
        }
    }

    #[test]
    fn consent_is_explicit_versioned_and_bound_to_an_origin() {
        let data = json!({"enabled":true,"remote_access_enabled":true,"mobile_notifications_enabled":false,"revision":0,"origin":"https://relay.invalid","policy":1});
        let request = from_value::<UpdateConnectSettings>(data.clone()).unwrap();
        assert_eq!(to_value(request).unwrap(), data);
        for key in [
            "origin",
            "enabled",
            "policy",
            "revision",
            "remote_access_enabled",
            "mobile_notifications_enabled",
        ] {
            let mut bad = data.clone();
            bad.as_object_mut().unwrap().remove(key);
            assert!(from_value::<UpdateConnectSettings>(bad).is_err());
        }
        for key in ["role", "owner", "state", "token", "relay_url", "push_only"] {
            let mut bad = data.clone();
            bad[key] = json!("unexpected");
            assert!(from_value::<UpdateConnectSettings>(bad).is_err());
        }
    }
}
