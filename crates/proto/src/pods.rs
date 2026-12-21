//! Authenticated, owner-only Pod contracts. No credentials or grants travel in source.
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PodPermission {
    pub revision: i64,
    pub capsule_names: bool,
    #[serde(default)]
    pub browser: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PodBrowserQuery {
    pub revision: i64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PodBrowser {
    pub revision: i64,
    pub generation: i64,
    pub html: String,
    pub js: String,
    pub css: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PodSummary {
    pub browser: bool,
    pub has_browser: bool,
    pub capsule_names: bool,
    pub id: String,
    pub title: String,
    pub revision: i64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PodSource {
    pub id: String,
    pub title: String,
    pub revision: i64,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub code: String,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub files: BTreeMap<String, String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PodInput {
    pub revision: i64,
    pub generation: Option<i64>,
    pub fields: BTreeMap<String, String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PodView {
    pub revision: i64,
    pub generation: i64,
    pub html: String,
}

/// Virtual request only: the outer session, headers and origin never cross this boundary.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PodRequest {
    pub method: String,
    pub path: String,
    pub body: Option<String>,
    pub content_type: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PodResponse {
    pub status: u16,
    pub body: String,
    pub content_type: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PodHttpInput {
    pub revision: i64,
    pub generation: Option<i64>,
    pub request: PodRequest,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PodHttpOutput {
    pub revision: i64,
    pub generation: i64,
    pub response: PodResponse,
}
