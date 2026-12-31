//! Browser sessions.
//!
//! * browser-hub drives disposable Chromium contexts over CDP and masks secrets in everything it
//!   returns. core calls browser-hub; the agent never talks CDP.
//! * Sign-in state (cookies and local storage per site) is sealed in the
//!   vault between sessions. A browser container holds nothing worth keeping.
//! * browser-hub is trusted like the browser itself: it handles live
//!   sessions and the values it types into sign-in forms. It receives a dedicated
//!   browser-only Vault capability.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use uuid::Uuid;

/// A rendered DOM layer, not a JavaScript dialog. Only the active layer
/// can offer actions, using the same references as the page snapshot.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct BrowserBlocker {
    pub id: Uuid,
    pub kind: String,
    pub message: String,
    pub actions: Vec<BlockerAction>,
    pub blocking: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct BlockerAction {
    pub r#ref: u32,
    pub label: String,
}

/// Safe identity of a single modal instance. Never put the message, default
/// value, prompt input or URL path in this type. A new opening gets a new ID.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BrowserDialog {
    pub id: Uuid,
    pub kind: String,
    pub origin: String,
}

/// Only browser-hub and the controlling app decrypt the viewer channel.
#[derive(Serialize, Deserialize)]
pub struct ViewerPacket {
    pub public_key: [u8; 32],
    pub ciphertext: String,
}

#[derive(Serialize, Deserialize)]
pub struct Handoff {
    pub origin: String,
    pub public_key: [u8; 32],
}

#[derive(Serialize, Deserialize)]
pub struct ViewerReply {
    pub ciphertext: String,
    pub returned: bool,
}

#[derive(Serialize, Deserialize)]
pub struct ViewerCommand {
    pub seq: u64,
    pub origin: String,
    #[serde(flatten)]
    pub action: ViewerAction,
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ViewerAction {
    Frame,
    Click { x: f64, y: f64 },
    Scroll { dy: f64 },
    Text { text: String },
    Key { key: String },
    Return,
}

#[derive(Serialize, Deserialize)]
pub struct ViewerFrame {
    pub seq: u64,
    pub origin: String,
    pub jpeg: String,
    pub focus_input: bool,
    pub width: u32,
    pub height: u32,
}

/// Direct control over one WebSocket. The first binary message is the client's
/// public key followed by a sealed [`StreamCommand`]; later ones are sealed
/// commands. Coordinates are fractions of the page viewport.
#[derive(Debug, Serialize, Deserialize)]
pub struct StreamCommand {
    pub seq: u64,
    /// Site the user was looking at. Input for another site is dropped.
    pub origin: String,
    #[serde(flatten)]
    pub input: StreamInput,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PointerPhase {
    Move,
    Down,
    Up,
    Cancel,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PointerButton {
    None,
    Left,
    Middle,
    Right,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum StreamInput {
    /// Only the authenticated owner of a standalone disposable tab.
    ServiceWorkers {
        enabled: bool,
    },
    /// Answer one link suggestion in the current encrypted owner session.
    Popup {
        id: Uuid,
        open: bool,
    },
    /// Sealed owner channel only. Text is allowed only for an accepted prompt.
    Dialog {
        id: Uuid,
        accept: bool,
        text: Option<String>,
    },
    /// First on the read-only socket after the hub sends its ephemeral public key.
    Watch,
    /// First on a control socket; also sent when the panel changes size.
    Resize {
        width: u32,
        height: u32,
        scale: f64,
        touch: bool,
    },
    /// One displayed frame. Bounds how many frames are in flight.
    Ack,
    Pointer {
        phase: PointerPhase,
        x: f64,
        y: f64,
        button: PointerButton,
        clicks: u8,
        modifiers: u8,
    },
    Touch {
        phase: PointerPhase,
        points: Vec<(f64, f64)>,
    },
    Wheel {
        x: f64,
        y: f64,
        dx: f64,
        dy: f64,
        modifiers: u8,
    },
    /// A named key or a shortcut. Typed characters use `Text`.
    Key {
        key: String,
        modifiers: u8,
    },
    /// Unfinished IME text, replaced by the next `Compose` or `Text`.
    Compose {
        text: String,
    },
    Text {
        text: String,
    },
    Back,
    Forward,
    Reload,
    Navigate {
        url: String,
    },
    Return,
}

/// Sealed server message: a big-endian u32 header length, this header as JSON,
/// then the JPEG bytes of a frame.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum StreamEvent {
    ServiceWorkers {
        seq: u64,
        enabled: bool,
    },
    /// Only the destination origin is disclosed. None clears the suggestion.
    Popup {
        seq: u64,
        id: Option<Uuid>,
        origin: String,
    },
    /// Only to the controlling viewer. A null dialog clears the previous one.
    Dialog {
        seq: u64,
        dialog: Option<BrowserDialog>,
        message: String,
    },
    /// No address or browser error text in the reply.
    NavigationFailed {
        seq: u64,
    },
    /// Clear the observer's last frame. No JPEG follows.
    Protected {
        seq: u64,
    },
    Frame {
        seq: u64,
        width: u32,
        height: u32,
        sharp: bool,
    },
    Page {
        seq: u64,
        origin: String,
        editable: bool,
        multiline: bool,
        private: bool,
        cursor: String,
        /// Top and bottom of the focused field, to keep it above a phone keyboard.
        field: Option<(f64, f64)>,
    },
    /// The page still holds private input, so control was not returned.
    ReturnRefused {
        seq: u64,
    },
}

/// Saved sign-in state of one site (sealed in the vault as a secret of kind
/// `browser_state`).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct BrowserState {
    /// CDP `Network.Cookie` objects.
    #[serde(default)]
    pub cookies: Vec<serde_json::Value>,
    /// origin -> (key -> value).
    #[serde(default)]
    pub local_storage: BTreeMap<String, BTreeMap<String, String>>,
}

/// An element the agent can act on, from a page snapshot.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Element {
    /// Reference for click/type, valid until the page changes.
    pub r#ref: u32,
    pub role: String,
    pub name: String,
    /// Labels of the selected options of a native select. Never the value of
    /// any other field.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub selected: Vec<String>,
}

/// What browser-hub returns after every action.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PageView {
    pub url: String,
    pub title: String,
    /// Visible text, trimmed, with secrets masked.
    pub text: String,
    pub elements: Vec<Element>,
}

/// An action on the current browser session.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum Action {
    Navigate {
        url: String,
    },
    Click {
        r#ref: u32,
    },
    /// Types into a field. Refused on password fields: credentials come from
    /// the vault only.
    Type {
        r#ref: u32,
        text: String,
        #[serde(default)]
        submit: bool,
    },
    Press {
        key: String,
    },
    /// Chooses an option of a native select by its label or value.
    Select {
        r#ref: u32,
        value: String,
    },
    Scroll {
        #[serde(default)]
        down: bool,
    },
    Back,
    Snapshot,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Screenshot {
    /// JPEG, base64. Password fields and vault-filled fields are blanked.
    pub jpeg_base64: String,
}

/// Vault field selected by the caller. The browser never guesses a target.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LoginField {
    Username,
    Password,
}

/// A one-time code requested for one field of the current page. The private
/// key stays in browser-hub; the user's app seals the code to `public_key`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CodeChallenge {
    pub origin: String,
    pub public_key: [u8; 32],
}

/// Request the values to type
/// into a sign-in form on `origin`. The vault checks that the secret is a
/// login bound to that origin. Verification codes never come from the vault.
/// Browser-hub never returns or logs these values.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FillRequest {
    pub secret: Uuid,
    pub origin: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FillValues {
    pub username: Option<String>,
    pub password: Option<String>,
}

/// Sign-in state of one site (registrable domain).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SiteState {
    pub site: String,
    pub state: BrowserState,
}

/// Owner settings only. Never include login metadata in agent tab listings.
#[derive(Serialize, Deserialize)]
pub struct ProfileLogin {
    #[serde(default)]
    pub origins: Vec<String>,
    pub id: Uuid,
    pub name: String,
}
/// A browser profile. Only the ID identifies it; name and description are the
/// user's labels and can change at any time.
#[derive(Serialize, Deserialize)]
pub struct ProfileInfo {
    pub id: Uuid,
    pub name: String,
    pub description: String,
    #[serde(default)]
    pub logins: Vec<ProfileLogin>,
}
#[derive(Serialize, Deserialize)]
pub struct ResetProfile {
    pub unlink: bool,
}
#[derive(Serialize, Deserialize)]
pub struct NewProfile {
    pub name: String,
    #[serde(default)]
    pub description: String,
}
#[derive(Serialize, Deserialize)]
pub struct UpdateProfile {
    pub name: String,
    pub description: String,
    /// What the edit started from. Different saved values are a conflict.
    pub previous_name: String,
    pub previous_description: String,
}
#[derive(Serialize, Deserialize)]
pub struct BrowserTab {
    pub id: Uuid,
    pub profile: Uuid,
    pub profile_name: String,
    pub tab: String,
    pub origin: String,
    /// Owner UI only; never a redirect path, fragment or query.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub blocked_origin: Option<String>,
    pub manual: bool,
    pub activity: Vec<String>,
}

#[cfg(test)]
mod dialog_wire_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn control_dialog_is_bound_to_one_instance_and_has_no_prompt_default() {
        let id = Uuid::new_v4();
        let origin = "https://example.test";
        let dialog = BrowserDialog { id, kind: "prompt".into(), origin: origin.into() };
        let identity = json!({"id":id,"kind":"prompt","origin":origin});
        assert_eq!(json!(dialog), identity);
        let opened = StreamEvent::Dialog { seq: 2, dialog: Some(dialog), message: "Question".into() };
        assert_eq!(json!(opened), json!({"type":"dialog","seq":2,"dialog":identity,"message":"Question"}));
        let closed = StreamEvent::Dialog { seq: 3, dialog: None, message: String::new() };
        assert_eq!(json!(closed), json!({"type":"dialog","seq":3,"dialog":null,"message":""}));
        let mut answer =
            json!({"seq":4,"origin":origin,"type":"dialog","id":id,"accept":true,"text":"example"});
        let command: StreamCommand = serde_json::from_value(answer.clone()).unwrap();
        assert_eq!(json!(command), answer);
        for key in ["id", "accept", "seq", "origin"] {
            let value = answer.as_object_mut().unwrap().remove(key).unwrap();
            assert!(serde_json::from_value::<StreamCommand>(answer.clone()).is_err());
            answer[key] = value;
        }
    }
}
