//! Browser sessions.
//!
//! * env-hub starts and stops stateless Chromium containers (it is the only
//!   component with the Docker socket): `POST /browsers`, `DELETE
//!   /browsers/{id}`.
//! * browser-hub drives them over CDP and masks secrets in everything it
//!   returns. core calls browser-hub; the agent never talks CDP.
//! * Sign-in state (cookies and local storage per site) is sealed in the
//!   vault between sessions. A browser container holds nothing worth keeping.
//! * browser-hub is trusted like the browser itself: it handles live
//!   sessions and the values it types into sign-in forms. It has its own
//!   vault token that only reaches `/browser/*`.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use uuid::Uuid;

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

/// `POST /browsers` (env-hub) response.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BrowserContainer {
    pub id: Uuid,
    /// CDP HTTP endpoint on the internal browser network, e.g.
    /// `http://agent-browser-<id>:9222`.
    pub cdp_url: String,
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
    /// Current value of a field. Masked (`••••`) for password fields and
    /// fields the vault filled.
    #[serde(default)]
    pub value: Option<String>,
}

/// What browser-hub returns after every action.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PageView {
    pub url: String,
    pub title: String,
    /// Visible text, trimmed, with secrets masked.
    pub text: String,
    pub elements: Vec<Element>,
    /// The page shows a login form (a password field).
    pub login_form: bool,
    /// After `login`: the fields filled from the vault, in order
    /// (`username`, `password`, `otp`), one entry per form step.
    #[serde(default)]
    pub filled: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub verification_key: Option<[u8; 32]>,
}

/// `POST /sessions` (browser-hub) response: a fresh browser.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionInfo {
    pub id: Uuid,
}

/// `POST /sessions/{id}/act` (browser-hub).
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

/// `POST /sessions/{id}/login` (browser-hub): fill the page's sign-in form
/// from a vault secret and submit it, through multi-step forms.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LoginRequest {
    pub secret: Uuid,
    /// Sealed to the pending browser-only key. Never a cleartext code.
    #[serde(default)]
    pub sealed_code: Option<Vec<u8>>,
}

/// `GET /sessions/{id}/login_form` (browser-hub): what core needs to pick or
/// ask for a credential.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LoginForm {
    pub origin: String,
    pub present: bool,
    pub needs_code: bool,
}

/// `POST /browser/fill` (vault, browser token only): the values to type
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

/// `GET /browser/state?site=` / `PUT /browser/state` (vault, browser token
/// only): sign-in state of one site (registrable domain).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SiteState {
    pub site: String,
    pub state: BrowserState,
}
