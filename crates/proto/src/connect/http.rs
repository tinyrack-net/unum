//! Channel request metadata. A URL and user-supplied headers are never forwarded.
use serde::{Deserialize, Serialize};

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ReadRequest {
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub range: Option<String>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ReadResponse {
    pub status: u16,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub content_type: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub content_length: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub content_range: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub accept_ranges: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn notifications_are_closed_and_require_explicit_consent() {
        use serde_json::{from_value, json, to_value};
        let body = json!({"provider":"fcm","token":"synthetic","public_key":"example","previous":null,"consent":"push-v2"});
        for good in [
            json!({"notifications":"get"}),
            json!({"notifications":"delete"}),
            json!({"notifications":"put","body":body}),
        ] {
            let parsed = from_value::<ChannelRequest>(good.clone()).unwrap();
            assert_eq!(to_value(parsed).unwrap(), good);
            for key in [
                "owner_id",
                "account_id",
                "session_id",
                "device_id",
                "path",
                "headers",
                "method",
                "authorization",
            ] {
                let mut bad = good.clone();
                bad[key] = "x".into();
                assert!(from_value::<ChannelRequest>(bad).is_err());
                let mut inner = body.clone();
                inner[key] = "x".into();
                assert!(from_value::<ChannelRequest>(json!({"notifications":"put","body":inner})).is_err());
            }
        }
        for (key, value) in [("provider", json!({"fcm":null})), ("consent", json!({"push-v2":null}))] {
            let mut bad = body.clone();
            bad[key] = value;
            assert!(from_value::<NotificationPut>(bad).is_err());
        }
        for key in ["provider", "token", "consent", "previous", "public_key"] {
            let mut bad = body.clone();
            bad.as_object_mut().unwrap().remove(key);
            assert!(from_value::<NotificationPut>(bad).is_err());
        }
        for bad in [
            r#"{"notifications":"get","body":null}"#,
            r#"{"notifications":"delete","notifications":"get"}"#,
            r#"{"notifications":"put","body":["fcm","x","y",null,"push-v2"]}"#,
            r#"{"notifications":"put","body":{"provider":"fcm","token":"x","public_key":"y","previous":null,"consent":"push-v1"}}"#,
        ] {
            assert!(serde_json::from_str::<ChannelRequest>(bad).is_err());
        }
    }

    #[test]
    fn attachment_open_is_closed() {
        let id = "00000000-0000-0000-0000-000000000001";
        for good in [serde_json::json!({"upload":"a", "length":0}), serde_json::json!({"discard":id})] {
            let parsed = serde_json::from_value::<ChannelRequest>(good.clone()).unwrap();
            assert_eq!(serde_json::to_value(parsed).unwrap(), good);
            for key in
                ["path", "socket", "url", "method", "headers", "token", "authorization", "owner_id", "range"]
            {
                let mut bad = good.clone();
                bad[key] = "unexpected".into();
                assert!(serde_json::from_value::<ChannelRequest>(bad).is_err());
            }
        }
        for bad in [
            r#"{"upload":"a","length":1,"length":2}"#,
            r#"{"upload":"a","length":1.0}"#,
            r#"{"upload":"a","length":-1}"#,
            r#"{"upload":"a"}"#,
            r#"{"discard":"bad"}"#,
            r#"{"discard":"00000000000000000000000000000000"}"#,
            r#"{"upload":"a","length":1,"discard":"00000000-0000-0000-0000-000000000001"}"#,
        ] {
            assert!(serde_json::from_str::<ChannelRequest>(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn no_custom_headers_method_or_identity() {
        for field in ["headers", "method", "authorization", "owner_id", "token"] {
            let mut request = serde_json::json!({"path": "/api/me"});
            request[field] = "unexpected".into();
            assert!(serde_json::from_value::<ReadRequest>(request).is_err());
        }
        let good = ReadRequest { path: "/api/me".into(), range: None };
        assert_eq!(serde_json::to_string(&good).unwrap(), r#"{"path":"/api/me"}"#);
    }
}

#[derive(Deserialize, Serialize)]
#[serde(untagged, deny_unknown_fields)]
pub enum ChannelRequest {
    Read(ReadRequest),
    Notifications(NotificationRequest),
    Socket(SocketRequest),
    /// One empty Binary credit per Data frame, including the initial credit.
    /// Send an empty Finish instead of Data when length bytes have arrived.
    Upload {
        upload: String,
        length: usize,
    },
    /// No client frames follow this Open.
    Discard {
        #[serde(deserialize_with = "discard_id")]
        discard: uuid::Uuid,
    },
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct SocketRequest {
    pub socket: String,
}

fn discard_id<'de, D: serde::Deserializer<'de>>(de: D) -> Result<uuid::Uuid, D::Error> {
    let id = String::deserialize(de)?;
    if id.len() != 36 {
        return Err(serde::de::Error::custom("expected hyphenated attachment id"));
    }
    id.parse().map_err(serde::de::Error::custom)
}

/// A closed operation, not an HTTP forwarding primitive. Empty struct variants
/// deliberately reject extra fields, including a body on reads and deletes.
#[derive(Deserialize, Serialize)]
#[serde(tag = "notifications", rename_all = "lowercase", deny_unknown_fields)]
pub enum NotificationRequest {
    Get {},
    Delete {},
    Put {
        #[serde(deserialize_with = "notification_object")]
        body: NotificationPut,
    },
}

fn notification_object<'de, D: serde::Deserializer<'de>>(d: D) -> Result<NotificationPut, D::Error> {
    // Struct deserialization also accepts positional sequences; require a JSON map.
    struct Object;
    impl<'de> serde::de::Visitor<'de> for Object {
        type Value = NotificationPut;
        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("notification object")
        }
        fn visit_map<A: serde::de::MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
            NotificationPut::deserialize(serde::de::value::MapAccessDeserializer::new(map))
        }
    }
    d.deserialize_map(Object)
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct NotificationPut {
    #[serde(deserialize_with = "string_variant")]
    pub provider: NotificationProvider,
    pub token: String,
    pub public_key: String,
    #[serde(deserialize_with = "previous_id")]
    pub previous: Option<uuid::Uuid>,
    #[serde(deserialize_with = "string_variant")]
    pub consent: NotificationConsent,
}

// JSON unit enums can also accept {"variant":null}; only strings express consent.
fn string_variant<'de, D: serde::Deserializer<'de>, T: Deserialize<'de>>(d: D) -> Result<T, D::Error> {
    T::deserialize(serde::de::value::StringDeserializer::new(String::deserialize(d)?))
}

fn previous_id<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<uuid::Uuid>, D::Error> {
    Option::<String>::deserialize(d)?
        .map(|id| {
            if id.len() != 36 {
                return Err(serde::de::Error::custom("expected hyphenated device id"));
            }
            id.parse().map_err(|_| serde::de::Error::custom("invalid device id"))
        })
        .transpose()
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum NotificationProvider {
    Fcm,
    Apns,
}

#[derive(Deserialize, Serialize)]
pub enum NotificationConsent {
    #[serde(rename = "push-v2")]
    PushV2,
}

#[derive(Serialize)]
pub struct NotificationUnavailable {
    pub available: bool,
    pub reason: NotificationReason,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum NotificationReason {
    DisabledByAdmin,
    Unsupported,
}

#[derive(Serialize)]
pub struct NotificationStatus {
    pub available: bool,
    pub pending: bool,
    pub server_id: uuid::Uuid,
    pub account_id: uuid::Uuid,
    pub session_id: uuid::Uuid,
    pub device_id: Option<uuid::Uuid>,
    pub expires_at: Option<u64>,
}

#[derive(Serialize)]
pub struct NotificationRegistration {
    pub device_id: uuid::Uuid,
    pub expires_at: u64,
    pub wrapped_key: String,
}
