//! Per-run snapshots, host calls and proposed outputs for QuickJS.
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// Replace the editable source set, never grants or the tool manifest.
#[derive(Serialize, Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct PutCapsuleSources {
    pub revision: i64,
    pub source_id: String,
    pub files: BTreeMap<String, String>,
}

#[derive(Serialize, Deserialize, Debug)]
pub enum WorkerMessage {
    Call(Frame),
    Done(Box<Output>),
}
fn get() -> String {
    "GET".into()
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Grant {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub methods: Vec<String>,
    pub url: String,
}

#[derive(Serialize, Deserialize, Debug)]
#[serde(rename_all = "snake_case")]
pub enum Frame {
    Search(serde_json::Value),
    Tool { name: String, arguments: serde_json::Value },
    Fetch(Box<Fetch>),
    Net(serde_json::Value),
    Permissions(serde_json::Value),
    Read { name: String, offset: u64, length: u64 },
}

#[derive(Serialize, Deserialize, Debug, Clone)]
#[serde(deny_unknown_fields)]
pub struct Fetch {
    #[serde(default = "get")]
    pub method: String,
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
    #[serde(default)]
    pub body: Option<String>,
    #[serde(default)]
    pub binary: bool,
    pub url: String,
    /// Alias bindings are host-supplied, never authority from the worker frame.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub credentials: BTreeMap<String, uuid::Uuid>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub secret_headers: BTreeMap<String, serde_json::Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secret_body: Option<serde_json::Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sign: Option<String>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub redirect: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout_ms: Option<u64>,
}

impl Fetch {
    pub fn uses_secrets(&self) -> bool {
        self.sign.is_some()
            || !self.credentials.is_empty()
            || !self.secret_headers.is_empty()
            || self.secret_body.is_some()
    }

    pub fn aliases(&self) -> std::collections::BTreeSet<String> {
        use serde_json::Value;
        let mut found: std::collections::BTreeSet<_> = self.sign.iter().cloned().collect();
        let mut pending: Vec<_> = self.secret_headers.values().chain(self.secret_body.iter()).collect();
        while let Some(value) = pending.pop() {
            match value {
                Value::Object(map) => {
                    if let Some(Value::Object(fields)) = map.get("object").filter(|_| map.len() == 1) {
                        pending.extend(fields.values());
                        continue;
                    }
                    if let (Some(Value::String(alias)), Some(Value::String(_))) =
                        (map.get("ref"), map.get("field"))
                    {
                        found.insert(alias.clone());
                    }
                    pending.extend(map.values());
                }
                Value::Array(items) => pending.extend(items),
                _ => {}
            }
        }
        found
    }
}

#[derive(Serialize, Deserialize, Debug, Default)]
pub struct FetchResult {
    #[serde(default)]
    pub url: String,
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
    #[serde(default)]
    pub status_text: String,
    #[serde(default)]
    pub redirected: bool,
    #[serde(default)]
    pub binary: bool,
    pub status: u16,
    pub body: String,
}

/// Guest API surface only. Never a grant: the parent authorizes each frame.
#[derive(Serialize, Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct Bindings {
    pub search: bool,
    pub call: bool,
    pub document: bool,
    pub read: bool,
    pub write: bool,
    pub fetch: bool,
}

#[derive(Serialize, Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct Execution {
    /// Agent runs use the active manifest; standalone workers and views have their own APIs.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bindings: Option<Bindings>,
    /// Parent-provided Pod or capsule image. Never part of the JS snapshot.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pod_db: Option<String>,
    /// Parent authorization, independent of JS arguments and live host access.
    #[serde(default)]
    pub pod_db_write: bool,
    #[serde(default)]
    pub live: bool,
    pub code: String,
    #[serde(default)]
    pub modules: BTreeMap<String, String>,
    #[serde(default)]
    pub tests: String,
    #[serde(default)]
    pub responses: BTreeMap<String, FetchResult>,
    #[serde(default)]
    pub tool_results: BTreeMap<String, Vec<serde_json::Value>>,
    #[serde(default)]
    pub args: serde_json::Value,
    #[serde(default)]
    pub storage: BTreeMap<String, serde_json::Value>,
    #[serde(default)]
    pub inputs: BTreeMap<String, String>,
}
#[derive(Serialize, Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct TestReport {
    pub name: String,
    pub error: Option<String>,
}
#[derive(Serialize, Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct Output {
    /// Only the worker's native SQLite adapter may supply a changed image.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pod_db: Option<String>,
    pub tests: Vec<TestReport>,
    pub trace: Vec<String>,
    pub error: Option<String>,
    pub log: String,
    pub storage: BTreeMap<String, serde_json::Value>,
    pub result: serde_json::Value,
    pub files: BTreeMap<String, String>,
    #[serde(default)]
    pub binary_files: BTreeMap<String, String>,
}
