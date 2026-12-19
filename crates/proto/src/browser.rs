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
    /// The page shows a sign-in field (a password field, or a field the
    /// page itself marks as a username).
    pub login_form: bool,
    /// After `login`: the fields filled from the vault (`username`,
    /// `password`).
    #[serde(default)]
    pub filled: Vec<String>,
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

/// Fill the current step of the page's sign-in form from a vault secret and
/// submit it. One call per page: the agent reads the next page and decides.
/// Fields are found from the page's structure; the agent can name them
/// when the page does not mark them.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct LoginRequest {
    pub secret: Uuid,
    #[serde(default)]
    pub fields: LoginFields,
}

/// Element numbers of the sign-in fields, from the latest page view.
#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct LoginFields {
    #[serde(default)]
    pub username: Option<u32>,
    #[serde(default)]
    pub password: Option<u32>,
}

/// What core needs to pick or ask for a credential.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LoginForm {
    pub origin: String,
    /// A username or password field was found.
    pub present: bool,
}

/// A one-time code requested for one field of the current page. The private
/// key stays in browser-hub; the user's app seals the code to `public_key`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CodeChallenge {
    pub origin: String,
    pub public_key: [u8; 32],
}

/// Types the sealed code into the challenged field.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnterCode {
    pub sealed_code: Vec<u8>,
    #[serde(default)]
    pub submit: bool,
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
