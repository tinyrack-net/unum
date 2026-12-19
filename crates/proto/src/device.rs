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
        tools: Vec<DeviceTool>,
    },
    /// The user turned a capability on or off.
    Tools {
        tools: Vec<DeviceTool>,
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
    Call {
        id: Uuid,
        tool: String,
        arguments: serde_json::Value,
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
    pub tools: Vec<String>,
}

/// Valid capability name: `[a-z][a-z0-9_]{0,39}`.
pub fn valid_tool_name(name: &str) -> bool {
    let mut chars = name.chars();
    matches!(chars.next(), Some('a'..='z'))
        && name.len() <= 40
        && chars.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_')
}
