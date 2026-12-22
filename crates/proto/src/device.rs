//! Device capabilities: short tools a signed-in app handles itself while it
//! runs (e.g. the phone's location).
//!
//! The app keeps one WebSocket on [`DEVICE_PATH`] (session token auth) and
//! announces the tools the user turned on in Settings → This device. The
//! agent sees a device's tools only while that device is online; a tool turned
//! off on the device disappears at once. The device decides what it offers:
//! nothing here can turn a capability on remotely.
//!
//! Long-running work on a computer is an environment (envd), not a device
//! capability.

use serde::{Deserialize, Serialize};
use uuid::Uuid;

pub const DEVICE_PATH: &str = "/devices/ws";

/// A tool offered by a device. The agent sees it as `device_<name>` with an
/// extra `device` argument naming the device.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct DeviceTool {
    /// Lowercase letters, digits and `_`, e.g. `location`.
    pub name: String,
    pub description: String,
    /// JSON schema of the arguments (an object schema).
    #[serde(default = "empty_schema")]
    pub parameters: serde_json::Value,
}

fn empty_schema() -> serde_json::Value {
    serde_json::json!({"type": "object", "properties": {}})
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum DeviceToCore {
    Ping,
    /// First message: what this device is and offers.
    Hello {
        /// `android`, `ios`, `windows`, `linux`, `macos` or `web`.
        platform: String,
        #[serde(default)]
        app_version: String,
        /// Present when this connection accepts update requests from the user.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        update_state: Option<String>,
        tools: Vec<DeviceTool>,
    },
    /// A new status from the device's own updater.
    UpdateState {
        update_state: String,
    },
    /// Display association only; never authorizes access to an environment.
    UpdateHost {
        environment: Option<String>,
    },
    /// The user turned a capability on or off.
    Tools {
        tools: Vec<DeviceTool>,
    },
    /// Independent local opt-in after Hello, never a tool capability.
    CaptureAvailable {
        enabled: bool,
    },
    CaptureRequest {
        id: Uuid,
        packet: String,
    },
    CaptureResult {
        id: Uuid,
        ok: bool,
        jpeg: String,
        info: serde_json::Value,
    },
    /// Answer to [`CoreToDevice::Call`].
    Result {
        id: Uuid,
        ok: bool,
        output: String,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum CoreToDevice {
    Pong,
    /// User request only. The device decides whether and how to update.
    RequestUpdate,
    Call {
        id: Uuid,
        tool: String,
        arguments: serde_json::Value,
    },
    /// One offline view; only public frontend files and test actions.
    CaptureStart {
        id: Uuid,
        bundle: serde_json::Value,
        width: u32,
        height: u32,
        dark: bool,
    },
    CaptureReply {
        id: Uuid,
        reply: String,
    },
    /// The turn was stopped; the device may abandon the call.
    Cancel {
        id: Uuid,
    },
}

/// `GET /api/devices`: devices online now.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OnlineDevice {
    /// Connection id.
    pub id: Uuid,
    /// Signed-in device session.
    pub session: Uuid,
    /// The name the agent uses (the session's device name, made unique).
    pub name: String,
    pub platform: String,
    #[serde(default)]
    pub app_version: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub update_state: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub update_host: Option<String>,
    pub tools: Vec<String>,
}

/// Valid capability name: `[a-z][a-z0-9_]{0,39}`.
pub fn valid_tool_name(name: &str) -> bool {
    let mut chars = name.chars();
    matches!(chars.next(), Some('a'..='z'))
        && name.len() <= 40
        && chars.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_')
}

/// `POST /api/devices/{id}/update`: queued, not necessarily delivered or installed.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeviceUpdateResponse {
    pub ok: bool,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{from_value, json, to_value};

    #[test]
    fn capture_is_separate_from_hello_and_tool_calls() {
        let id = Uuid::nil();
        for frame in [
            json!({"type":"capture_available","enabled":true}),
            json!({"type":"capture_request","id":id,"packet":"[1,\"GET\",\"/api/a\",null,null]"}),
            json!({"type":"capture_result","id":id,"ok":true,"jpeg":"abc","info":{"dark":true}}),
            json!({"type":"capture_result","id":id,"ok":false,"jpeg":"","info":{}}),
        ] {
            assert_eq!(to_value(from_value::<DeviceToCore>(frame.clone()).unwrap()).unwrap(), frame);
        }
        for frame in [
            json!({"type":"capture_start","id":id,"bundle":{"internet":false},"width":390,"height":844,"dark":true}),
            json!({"type":"capture_reply","id":id,"reply":"[200,\"text/plain\",\"ok\"]"}),
            json!({"type":"cancel","id":id}),
        ] {
            assert_eq!(to_value(from_value::<CoreToDevice>(frame.clone()).unwrap()).unwrap(), frame);
        }
    }

    #[test]
    fn device_update_wire_contract() {
        let legacy = json!({"type":"hello", "platform":"web", "tools":[]});
        assert!(matches!(from_value::<DeviceToCore>(legacy).unwrap(),
            DeviceToCore::Hello { app_version, update_state: None, .. } if app_version.is_empty()));
        let hello = json!({"type":"hello", "platform":"linux", "app_version":"1.0", "tools":[], "update_state":"idle"});
        let status = json!({"type":"update_state", "update_state":"checking"});
        for message in [hello, status] {
            assert_eq!(to_value(from_value::<DeviceToCore>(message.clone()).unwrap()).unwrap(), message);
        }
        assert_eq!(to_value(CoreToDevice::RequestUpdate).unwrap(), json!({"type":"request_update"}));
        assert_eq!(to_value(DeviceUpdateResponse { ok: true }).unwrap(), json!({"ok":true}));
    }
}
