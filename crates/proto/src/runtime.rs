//! Per-run snapshots, host calls and proposed outputs for QuickJS.
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

pub mod pipe;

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
    Db(serde_json::Value),
    Search(serde_json::Value),
    Tool { name: String, arguments: serde_json::Value },
    Fetch(Box<Fetch>),
    ViewBody { id: u64 },
    Push { id: u64, length: usize },
    Finish { id: u64, cancel: bool },
    FileOpen { name: String },
    FileSave { name: String, id: u64 },
    Body { id: u64, cancel: bool },
    Net(serde_json::Value),
    Permissions(serde_json::Value),
    Read { name: String, offset: u64, length: u64 },
}

impl Frame {
    /// The initiating operation fixes the only acceptable binary route and
    /// allocation budget. Never trust an incoming frame to select its target.
    pub fn binary_reply(&self) -> Option<(u64, usize)> {
        match self {
            Self::Read { length, .. } => Some((0, (*length).min(FILE_READ_BYTES as u64) as usize)),
            Self::Body { id, cancel: false } if *id != 0 => Some((*id, pipe::CHUNK)),
            _ => None,
        }
    }
}

#[derive(Serialize, Deserialize, Debug, Clone)]
#[serde(deny_unknown_fields)]
pub struct Fetch {
    #[serde(default)]
    pub stream: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub upload: Option<u64>,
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
    /// Set only by Core for a capsule principal. Independent of SQL capability.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub capsule: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub pg_host: bool,
    /// Assigned by the parent at launch; never copied into the JS snapshot.
    #[serde(default, skip_serializing_if = "ResourcePolicy::is_default")]
    pub policy: ResourcePolicy,
    /// Agent runs use the active manifest; standalone workers and views have their own APIs.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bindings: Option<Bindings>,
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
/// Safe to serialize across the worker boundary. No raw provider, SQL, URL or binding strings.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct RuntimeFault {
    pub code: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub actual: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub limit: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub unit: Option<String>,
}
/// A trusted worker reply, never reconstructed from guest output or a tool value.
#[derive(Deserialize)]
pub struct FetchFailureReply {
    pub fetch_error: FetchFailure,
}
#[derive(Deserialize)]
pub struct FetchFailure {
    code: String,
    stage: String,
    actual: Option<u64>,
    limit: Option<u64>,
    unit: Option<String>,
}
impl FetchFailure {
    pub fn fault(self) -> Option<RuntimeFault> {
        let Self { mut code, stage, actual, limit, unit } = self;
        if code == "FETCH_TIMEOUT" && stage == "receive_body" {
            code = "FETCH_BODY_TIMEOUT".into();
        }
        let f = RuntimeFault { code, actual, limit, unit };
        f.fetch_stage().map(|_| f)
    }
}
impl RuntimeFault {
    pub fn check_bytes(code: &str, actual: usize, limit: usize) -> Result<(), Self> {
        if actual <= limit {
            return Ok(());
        }
        Err(Self {
            code: code.into(),
            actual: Some(actual as u64),
            limit: Some(limit as u64),
            unit: Some("bytes".into()),
        })
    }
    /// Only locally classified transport errors are eligible for read recovery.
    pub fn fetch_stage(&self) -> Option<&'static str> {
        match self.code.as_str() {
            "FETCH_UPLOAD_UNKNOWN" | "FETCH_WRITE_IDLE" => Some("upload"),
            "FETCH_TRANSFER_TIMEOUT" => Some("transfer"),
            "FETCH_READ_IDLE" => Some("receive_body"),
            "FETCH_CONNECT_FAILED" => Some("connect"),
            "FETCH_TRANSPORT" => Some("request"),
            "FETCH_READ_INTERRUPTED" | "FETCH_BODY_TIMEOUT" => Some("receive_body"),
            "FETCH_TIMEOUT" => Some("request"),
            _ => None,
        }
    }
    pub fn message(&self) -> &'static str {
        match self.code.as_str() {
            "CAPSULE_SOURCE_LIMIT" => "The capsule source is too large.",
            "DEPENDENCY_LIMIT" => "The combined capsule dependencies are too large.",
            "CAPSULE_DEPTH_LIMIT" => "The capsule calls are nested too deeply.",
            "CAPSULE_INPUT_LIMIT" => "The capsule received too much data.",
            "CAPSULE_OUTPUT_LIMIT" => "The capsule returned too much data.",
            "FILE_TRANSFER_LIMIT" => "The file is too large to transfer.",
            "STORAGE_FULL" => "The capsule has reached its storage limit.",
            "SQL_CALL_LIMIT" => "There were too many database requests in one operation.",
            "SQL_COMPLEXITY" => "The query is too complex to process safely.",
            "SQL_TEXT_LIMIT" => "The query is too long.",
            "SQL_PARAMS_LIMIT" | "SQL_BIND_LIMIT" => "The query has too much input data.",
            "SQL_ROW_LIMIT" => "The query returned too many rows.",
            "SQL_RESULT_LIMIT" => "The query returned too much data.",
            "BROWSER_TAB_LIMIT" => "Too many browser tabs are open.",
            "BROWSER_WAIT_LIMIT" => "The requested browser wait is too long.",
            "SQL_TIMEOUT" => "The database operation took too long.",
            "SQL_READ_ONLY" => "This operation cannot change stored data.",
            "SQL_CONSTRAINT" => "The change conflicts with a data constraint.",
            "SQL_DENIED" => "That database operation is not permitted.",
            "SQL_MEMORY_LIMIT" => "There is not enough memory for this query.",
            "SQL_VALUE_LIMIT" => "A database value is too large.",
            "FETCH_REDIRECT_LIMIT" => "The address redirected too many times.",
            "SQL_CONFLICT" => "The capsule data changed before the operation finished.",
            "SQL_DISK_FULL" => "The database is out of disk space.",
            "SQL_BUSY" => "The database is busy. Try again later.",
            "SQL_UNAVAILABLE" => "The capsule database is unavailable.",
            "SQL_STORE_UNBOUND" => "The capsule database has not been provisioned.",
            "SQL_COMMIT_UNKNOWN" => {
                "The database commit could not be confirmed. Do not repeat the operation."
            }
            "SQL_EXTERNAL_WAIT" => "Complete external operations before starting the database transaction.",
            "SQL_MIGRATION_SCOPE" => "Run database migrations separately from queries and data changes.",
            "SQL_INVALID" => "The query is invalid.",
            "FETCH_CONNECT_FAILED" => "Could not connect to the server.",
            "FETCH_TRANSPORT" => "The connection failed before the server responded.",
            "FETCH_READ_INTERRUPTED" => "The connection closed before the response was complete.",
            "FETCH_BODY_TIMEOUT" => "The response took too long to read.",
            "FETCH_TRANSFER_TIMEOUT" => "The transfer took too long.",
            "FETCH_READ_IDLE" => "The server stopped sending data.",
            "FETCH_WRITE_IDLE" => "The destination stopped accepting data.",
            "FETCH_TIMEOUT" => "The server did not respond in time.",
            "FETCH_UPLOAD_UNKNOWN" => {
                "The upload result is unknown. Check the destination before trying again."
            }
            "FILE_STREAM_FAILED" => "The file could not be saved.",
            "FETCH_STREAM_LIMIT" => "Too many response streams are open.",
            "FETCH_STREAM_CLOSED" => "The response stream is no longer available.",
            "FETCH_STREAM_FAILED" => "The response stream could not be read.",
            "FETCH_RESPONSE_LIMIT" => "The response is too large to process.",
            "FETCH_URL_LIMIT" => "The request URL is too long.",
            "TOOL_ARGUMENT_LIMIT" => "The tool input is too large.",
            "TOOL_RESPONSE_LIMIT" | "TOOL_TOTAL_LIMIT" => "The tools returned too much data.",
            "RUNTIME_OUTPUT_LIMIT" => "The result is too large to return.",
            "TOOL_CALL_LIMIT" => "This operation made too many tool calls.",
            "DATA_CALL_LIMIT" => "This operation made too many file or network requests.",
            "WORKER_TRANSFER_FAILED" => "The data transfer was interrupted.",
            "WORKER_PROTOCOL_ERROR" => "The worker returned an invalid response.",
            "WORKER_INPUT_LIMIT" => "The operation received too much data.",
            "WORKER_MESSAGE_LIMIT" => "The operation returned too much data.",
            "RUNTIME_BUSY" => "All workers are busy. Try again later.",
            "WORKER_TIMEOUT" | "RUNTIME_WALL_TIMEOUT" | "RUNTIME_TIMEOUT" => "The operation took too long.",
            _ => "The operation could not be completed.",
        }
    }
}
impl std::fmt::Display for RuntimeFault {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let mut v = serde_json::json!(self);
        v["message"] = serde_json::json!(self.message());
        v["retryable"] = serde_json::json!(false);
        write!(f, "{v}")
    }
}
impl std::error::Error for RuntimeFault {}

#[derive(Serialize, Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct Output {
    // Set by Rust after guest output validation, never accepted from guest code.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fault: Option<RuntimeFault>,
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

pub const CAPSULE_DEPTH: usize = 4;
pub const CAPSULE_POST_BYTES: usize = 64 * 1024;
pub const CAPSULE_RESPONSE_BYTES: usize = 128 * 1024;
pub const FILE_READ_BYTES: usize = 2 * 1024 * 1024;
pub const CAPSULE_KV_BYTES: usize = 1024 * 1024;
pub const FETCH_INLINE_BYTES: usize = 2 * 1024 * 1024;
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct ResourceBoundary {
    pub key: String,
    pub group: String,
    pub kind: String,
    pub value: String,
    pub reason: String,
}
// Canonical defaults and editable bounds. Zero means no per-operation cap only
// where explicitly permitted; memory, concurrent processes and deadlines stay bounded.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ResourceSetting {
    pub key: String,
    pub value: u64,
    pub default_value: u64,
    pub min: u64,
    pub max: u64,
    pub unit: String,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Incident {
    pub id: String,
    pub code: String,
    pub at: i64,
    pub actual: Option<u64>,
    pub limit: Option<u64>,
    pub unit: Option<String>,
}
#[derive(Debug, Serialize, Deserialize)]
pub struct ResourceReport {
    pub catalog: Vec<ResourceBoundary>,
    pub revision: i64,
    pub settings: Vec<ResourceSetting>,
    pub recent: Vec<Incident>,
}
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ResourceUpdate {
    pub revision: i64,
    pub values: BTreeMap<String, u64>,
}
macro_rules! resource_policy {
    ($($field:ident => ($key:literal,$default:literal,$min:literal,$max:literal,$unit:literal)),+ $(,)?)=>{
        #[derive(Clone,Copy,Debug,Serialize,Deserialize,PartialEq,Eq)]
        #[serde(rename_all="camelCase",deny_unknown_fields)]
        pub struct ResourcePolicy { $(pub $field:u64,)+ }
        impl Default for ResourcePolicy { fn default()->Self {Self{$($field:$default,)+}} }
        impl ResourcePolicy {
            fn is_default(&self)->bool{*self==Self::default()}
            pub fn settings(&self)->Vec<ResourceSetting>{vec![$( ResourceSetting{key:$key.into(),value:self.$field,default_value:$default,min:$min,max:$max,unit:$unit.into()} ),+]}
            pub fn from_values(values:&BTreeMap<String,u64>)->Option<Self>{
                let settings=Self::default().settings();
                if settings.len()!=values.len()||settings.iter().any(|s| !values.get(&s.key).is_some_and(|v|(s.min..=s.max).contains(v))){return None}
                Some(Self{$($field:values[$key],)+})
            }
        }
    }
}
resource_policy! {
    heap_mib=>("heapMiB",256,32,4096,"MiB"),
    active_seconds=>("activeSeconds",30,1,3600,"s"),
    wall_seconds=>("wallSeconds",600,1,86400,"s"),
    workers=>("workers",4,1,128,"count"),
    sql_calls=>("sqlCalls",0,0,9007199254740991,"count"),
    sql_millis=>("sqlMillis",2000,0,9007199254740991,"ms"),
    data_calls=>("dataCalls",0,0,9007199254740991,"count"),
    tool_calls=>("toolCalls",256,0,9007199254740991,"count"),
    fetch_seconds=>("fetchSeconds",20,1,3600,"s"),
    connect_seconds=>("connectSeconds",5,1,3600,"s"),
    browser_tabs=>("browserTabs",12,1,256,"count"),
    browser_wait_seconds=>("browserWaitSeconds",30,1,600,"s"),
    tool_response_mib=>("toolResponseMiB",8,1,12,"MiB"),
    tool_total_mib=>("toolTotalMiB",64,1,4096,"MiB"),
    fetch_streams=>("fetchStreams",8,1,9007199254740991,"count"),
    read_idle_seconds=>("readIdleSeconds",30,1,86400,"s"),
    write_idle_seconds=>("writeIdleSeconds",30,1,86400,"s"),
    bridge_idle_seconds=>("bridgeIdleSeconds",120,1,86400,"s"),
    transfer_seconds=>("transferSeconds",0,0,86400,"s"),
}
#[test]
fn policy_requires_exact_keys_and_supported_ranges() {
    let mut vals: BTreeMap<_, _> =
        ResourcePolicy::default().settings().into_iter().map(|s| (s.key, s.value)).collect();
    assert_eq!(ResourcePolicy::from_values(&vals), Some(ResourcePolicy::default()));
    for s in ResourcePolicy::default().settings() {
        vals.insert(s.key.clone(), s.max + 1);
        assert!(ResourcePolicy::from_values(&vals).is_none());
        vals.insert(s.key.clone(), 0);
        assert_eq!(ResourcePolicy::from_values(&vals).is_some(), s.min == 0);
        vals.insert(s.key, s.value);
    }
    vals.insert("unrecognized".into(), 1);
    assert!(ResourcePolicy::from_values(&vals).is_none());
}
