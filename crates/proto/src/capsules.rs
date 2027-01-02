//! Authenticated, owner-only Pod contracts. No credentials or grants travel in source.
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// Owner choices for exactly the requests in this capsule source revision.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapsuleAccess {
    /// Opaque compare-and-swap token on the wire, not the source version.
    pub revision: i64,
    /// Older stored policies omit this; reads derive it from the project row.
    #[serde(default)]
    pub source_revision: i64,
    pub tools: BTreeMap<String, String>,
    pub network: BTreeMap<String, String>,
    pub credentials: BTreeMap<String, CapsuleCredentialAccess>,
    pub environments: BTreeMap<String, Option<String>>,
    pub profiles: BTreeMap<String, Option<String>>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapsuleCredentialAccess {
    pub title: String,
    pub kind: String,
    #[serde(default)]
    pub origins: Vec<String>,
    #[serde(default)]
    pub fields: Vec<String>,
    /// Exact destinations approved by the owner for this binding, not manifest hints.
    #[serde(default)]
    pub bound_origins: Vec<String>,
    pub id: Option<uuid::Uuid>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct CapsuleLibraryQuery {
    pub q: Option<String>,
    pub limit: Option<u32>,
    pub cursor: Option<String>,
    pub id: Option<String>,
    pub tools: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct CapsulePage {
    pub items: Vec<CapsuleSummary>,
    pub next_cursor: Option<String>,
}

// Keep the unparameterized endpoint compatible with existing clients.
#[derive(Clone, Debug, Serialize)]
#[serde(untagged)]
pub enum CapsuleLibrary {
    Page(CapsulePage),
    List(Vec<CapsuleSummary>),
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapsulePermission {
    pub revision: i64,
    #[serde(default)]
    pub browser: Option<bool>,
    /// Legacy client field, ignored. Run now covers public Internet access.
    #[serde(default)]
    pub internet: bool,
    #[serde(default)]
    pub personal_data: bool,
    /// Legacy request field. Does not confer permission.
    #[serde(default)]
    pub refresh: Option<bool>,
}

/// Explicit unattended browser behavior, validated when reviewing capsule.json.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct BlockerRule {
    #[serde(rename = "type")]
    pub kind: String,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    pub button: Option<String>,
    pub action: String,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    pub on_resolved: Option<String>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    pub timeout_ms: Option<u32>,
}

// Missing is allowed, explicit null is not.
fn present<'de, D: serde::Deserializer<'de>, T: Deserialize<'de>>(d: D) -> Result<Option<T>, D::Error> {
    T::deserialize(d).map(Some)
}

/// Everything a refresh grant covers, including capsules the tool calls.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RefreshRequest {
    pub tool: String,
    pub calls: Vec<String>,
    pub fetch: Vec<crate::runtime::Grant>,
    /// Null without browser access.
    pub profile: Option<uuid::Uuid>,
    /// The profile's current name, for display. Null if it no longer exists.
    pub profile_name: Option<String>,
    pub origins: Vec<String>,
    #[serde(default)]
    pub blockers: Vec<BlockerRule>,
    pub min_interval_seconds: u32,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RefreshStart {
    pub revision: i64,
    /// Skips the declared interval, never a running refresh.
    #[serde(default)]
    pub force: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RefreshState {
    Idle,
    Running,
    Succeeded,
    Failed,
    LoginRequired,
    NeedsAttention,
    Cancelled,
}

/// Times are Unix milliseconds.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RefreshStatus {
    pub state: RefreshState,
    pub run: Option<String>,
    pub started_at: Option<i64>,
    pub finished_at: Option<i64>,
    /// Survives later failures and source edits.
    pub last_success_at: Option<i64>,
    /// Fixed server text, never page content, arguments or tool errors.
    pub message: Option<String>,
    pub login_url: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapsuleRevisionQuery {
    pub revision: i64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapsuleBrowser {
    pub revision: i64,
    pub html: String,
    pub js: String,
    pub css: String,
    /// Additional client scripts and styles only, relative to public/.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub assets: BTreeMap<String, String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapsuleSummary {
    pub has_view: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub has_history: bool,
    pub tools: Vec<String>,
    pub browser: bool,
    pub has_browser: bool,
    #[serde(default = "allowed")]
    pub run_allowed: bool,
    /// Availability of the mediated public GET channel, not network isolation.
    pub internet: bool,
    #[serde(default)]
    pub personal_data: bool,
    /// Can the current declaration run without an interactive prompt?
    #[serde(default)]
    pub refresh: bool,
    /// What the capsule asks for; null when it declares no valid refresh.
    #[serde(default)]
    pub refresh_request: Option<RefreshRequest>,
    pub id: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<String>,
    pub revision: i64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapsuleSource {
    pub id: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<String>,
    pub revision: i64,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub code: String,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub files: BTreeMap<String, String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapsuleInput {
    pub revision: i64,
    pub fields: BTreeMap<String, String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapsuleView {
    pub revision: i64,
    pub html: String,
}

/// Virtual request only: the outer session, headers and origin never cross this boundary.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapsuleRequest {
    pub method: String,
    pub path: String,
    pub body: Option<String>,
    pub content_type: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapsuleResponse {
    pub status: u16,
    pub body: String,
    pub content_type: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapsuleHttpInput {
    pub revision: i64,
    pub request: CapsuleRequest,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapsuleHttpOutput {
    pub revision: i64,
    pub response: CapsuleResponse,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapsuleRevision {
    pub revision: i64,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum CapsuleManage {
    Metadata {
        revision: i64,
        title: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        description: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        icon: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        color: Option<String>,
    },
    Rename {
        revision: i64,
        title: String,
    },
    Duplicate {
        revision: i64,
        title: Option<String>,
    },
    Delete {
        revision: i64,
    },
    Restore {
        revision: i64,
        source_revision: i64,
    },
}

/// Portable source only. Neither identity nor runtime state is transferable.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(untagged, deny_unknown_fields)]
pub enum CapsuleExport {
    Single {
        format: String,
        title: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        description: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        icon: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        color: Option<String>,
        code: String,
    },
    Project {
        format: String,
        title: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        description: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        icon: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        color: Option<String>,
        files: BTreeMap<String, String>,
    },
}

pub type CapsuleBrowserQuery = CapsuleRevisionQuery;

fn allowed() -> bool {
    true
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapsuleBridgeInput {
    pub revision: i64,
    pub request: CapsuleRequest,
    #[serde(default)]
    pub stream: bool,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct CapsuleBridgeOutput {
    #[serde(flatten)]
    pub output: CapsuleHttpOutput,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stream: Option<uuid::Uuid>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapsuleStreamRequest {
    pub stream: uuid::Uuid,
    pub revision: i64,
    pub part: u64,
    pub cancel: bool,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct CapsuleStreamReply {
    pub done: bool,
    pub chunk: String,
}

#[test]
fn source_revision_only() {
    use serde_json::{from_value, json};
    let request = json!({"revision":4,"request":{"method":"POST","path":"/api/demo"},"stream":true});
    assert!(from_value::<CapsuleBridgeInput>(request.clone()).unwrap().stream);
    let mut stale = request;
    stale["generation"] = json!(1);
    assert!(from_value::<CapsuleBridgeInput>(stale).is_err());
    assert!(from_value::<CapsuleManage>(json!({"op":"delete","revision":4})).is_ok());
    assert!(from_value::<CapsuleManage>(json!({"op":"delete","revision":4,"generation":1})).is_err());
}
