//! Opaque credentials, display metadata and private connector requests.
//!
//! The vault holds sealed secrets. Callers receive opaque ids and metadata;
//! plaintext never crosses this API. A secret is only ever opened inside the
//! vault, to fill a browser field or to send a request on the
//! caller's behalf ([`ProxyRequest`]).

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use uuid::Uuid;

/// What a secret is for. Decides where the vault may use it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SecretKind {
    /// Website login: fields such as `username` and `password`.
    Login,
    /// API token or header values for an HTTP service (MCP).
    ApiToken,
    /// OAuth tokens: `access_token`, `refresh_token`, `expires_at`, ...
    OAuth,
    /// Saved browser sign-in state (cookies, local storage) of one site.
    /// Written by browser-hub only; the origin is `https://<site>`.
    BrowserState,
}

/// Metadata of a stored secret. Never contains a secret value.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SecretInfo {
    pub id: Uuid,
    pub kind: SecretKind,
    /// Human name, e.g. "GitHub".
    pub name: String,
    /// Ordered suggestions only. Empty is valid and does not deny use.
    #[serde(default)]
    pub origins: Vec<String>,
    /// Field names stored (not their values), e.g. `["username", "password"]`.
    pub fields: Vec<String>,
    pub created_at: u64,
    pub updated_at: u64,
    pub last_used_at: Option<u64>,
}

/// Optimistic edit precondition. Legacy PUT and DELETE may omit it.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SecretEdit {
    pub expected_updated_at: Option<u64>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RenameSecret {
    pub name: String,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "snake_case", tag = "kind", content = "name")]
pub enum SecretUsage {
    Capsule(String),
    Mcp(String),
    Provider(String),
}

/// `POST /secrets`: store a new secret. `PUT /secrets/{id}` replaces the
/// values of an existing one (same body).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PutSecret {
    pub kind: SecretKind,
    pub name: String,
    /// Ordered suggestions only. Empty is valid and does not deny use.
    #[serde(default)]
    pub origins: Vec<String>,
    /// Field name -> value. Sealed on arrival.
    pub fields: BTreeMap<String, String>,
}

/// The vault sends an HTTP request to the secret's origin
/// with headers built from the secret, and returns the response. The caller
/// never sees the header values.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProxyRequest {
    pub secret: Uuid,
    pub method: String,
    /// Absolute URL; must be on the secret's origin.
    pub url: String,
    /// Plain headers from the caller.
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
    /// Headers whose value comes from the secret: header name -> template
    /// with `{field}` placeholders, e.g. `"Authorization": "Bearer {token}"`.
    #[serde(default)]
    pub secret_headers: BTreeMap<String, String>,
    #[serde(default)]
    pub body: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProxyResponse {
    pub status: u16,
    pub headers: BTreeMap<String, String>,
    pub body: String,
}

/// Begin an authorization code flow. The vault
/// keeps the PKCE verifier; only the URL to open comes back.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OAuthStart {
    pub name: String,
    pub resource: String,
    pub issuer: String,
    pub authorization_endpoint: String,
    pub token_endpoint: String,
    pub client_id: String,
    #[serde(default)]
    pub client_secret: Option<String>,
    pub redirect_uri: String,
    #[serde(default)]
    pub scope: Option<String>,
    #[serde(default)]
    pub iss_required: bool,
    #[serde(default)]
    pub replace: Option<Uuid>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OAuthStarted {
    pub authorize_url: String,
    pub state: String,
}

/// `POST /oauth/finish` (vault): the query of the authorization redirect.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OAuthFinish {
    pub state: String,
    #[serde(default)]
    pub code: Option<String>,
    #[serde(default)]
    pub iss: Option<String>,
    #[serde(default)]
    pub error: Option<String>,
    #[serde(default)]
    pub error_description: Option<String>,
}
