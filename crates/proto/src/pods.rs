//! Authenticated, owner-only Pod contracts. No credentials or grants travel in source.
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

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
    pub items: Vec<PodSummary>,
    pub next_cursor: Option<String>,
}

// Keep the unparameterized endpoint compatible with existing clients.
#[derive(Clone, Debug, Serialize)]
#[serde(untagged)]
pub enum CapsuleLibrary {
    Page(CapsulePage),
    List(Vec<PodSummary>),
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PodPermission {
    pub revision: i64,
    #[serde(default)]
    pub browser: Option<bool>,
    #[serde(default)]
    pub internet: bool,
    #[serde(default)]
    pub personal_data: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PodRevisionQuery {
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
    /// Additional client scripts and styles only, relative to public/.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub assets: BTreeMap<String, String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PodSummary {
    pub has_view: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub has_history: bool,
    pub tools: Vec<String>,
    pub generation: i64,
    pub browser: bool,
    pub has_browser: bool,
    pub internet: bool,
    #[serde(default)]
    pub personal_data: bool,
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
pub struct PodSource {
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

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PodRevision {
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
pub enum PodManage {
    Metadata {
        revision: i64,
        generation: i64,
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
        generation: i64,
        title: String,
    },
    Duplicate {
        revision: i64,
        generation: i64,
        title: Option<String>,
    },
    Delete {
        revision: i64,
        generation: i64,
    },
    Restore {
        revision: i64,
        generation: i64,
        source_revision: i64,
    },
}

/// Portable source only. Neither identity nor runtime state is transferable.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(untagged, deny_unknown_fields)]
pub enum PodExport {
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

pub type PodBrowserQuery = PodRevisionQuery;
