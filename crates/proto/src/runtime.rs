//! Isolated one-shot runtime. Only explicit inputs cross the process boundary.
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
/// A closed set of browser operations. Selectors and values are data, never JS.
#[derive(Serialize, Deserialize, Debug, Clone)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum BrowserStep {
    Open {
        url: String,
    },
    Goto {
        url: String,
    },
    Help {
        reason: String,
        resume: String,
    },
    Login,
    Verify,
    Submit {
        url: String,
        fields: BTreeMap<String, String>,
    },
    Upload {
        url: String,
        name: String,
        field: String,
    },
    Download {
        url: String,
        name: String,
    },
    Reload,
    Back,
    Snapshot,
    Screenshot,
    Read {
        selector: String,
        #[serde(default)]
        attribute: Option<String>,
    },
    Extract {
        selector: String,
        fields: BTreeMap<String, BrowserField>,
    },
    Exists {
        selector: String,
    },
    Wait {
        selector: String,
    },
    WaitUrl {
        url: String,
    },
    Click {
        selector: String,
    },
    Fill {
        selector: String,
        text: String,
    },
    Select {
        selector: String,
        text: String,
    },
    Press {
        key: String,
    },
    Scroll {
        down: bool,
    },
    Close,
}
#[derive(Serialize, Deserialize, Debug, Clone)]
#[serde(deny_unknown_fields)]
pub struct BrowserField {
    pub selector: String,
    #[serde(default)]
    pub attribute: Option<String>,
    #[serde(default)]
    pub text: bool,
}
#[derive(Serialize, Deserialize, Debug, Clone, Default)]
#[serde(default, deny_unknown_fields)]
pub struct BrowserGrant {
    pub url: String,
    #[serde(default)]
    pub interact: bool,
    pub origins: Vec<String>,
    pub cdn: Vec<String>,
    pub post: Vec<String>,
    pub login: Option<LoginGrant>,
}
#[derive(Serialize, Deserialize, Debug, Clone)]
#[serde(deny_unknown_fields)]
pub struct LoginGrant {
    pub account: uuid::Uuid,
    pub url: String,
    pub username: String,
    pub password: String,
    #[serde(default)]
    pub verification: Option<String>,
    #[serde(default)]
    pub code: Option<String>,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PageRequest {
    pub url: String,
    pub cookie: Option<String>,
    pub form: Option<BTreeMap<String, String>>,
    pub upload: Option<UploadPart>,
}
#[derive(Serialize, Deserialize)]
pub struct UploadPart {
    pub name: String,
    pub field: String,
    pub base64: String,
}
#[derive(Serialize, Deserialize)]
pub struct PresetAction {
    pub step: BrowserStep,
    #[serde(default)]
    pub data: Option<String>,
}
#[derive(Serialize, Deserialize)]
pub struct PublicPage {
    #[serde(default)]
    pub cookies: Vec<String>,
    pub content_type: String,
    pub status: u16,
    pub body: String,
}
fn get() -> String {
    "GET".into()
}

#[derive(Serialize, Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct Grant {
    pub url: String,
    #[serde(default)]
    pub credential: Option<uuid::Uuid>,
}

#[derive(Serialize, Deserialize, Debug)]
#[serde(rename_all = "snake_case")]
pub enum Frame {
    Browser(BrowserStep),
    Tab { tab: u8, step: BrowserStep },
    Fetch(Fetch),
    Read { name: String, offset: u64, length: u64 },
    Done(Box<Output>),
    Failed(String),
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
    #[serde(default)]
    pub credential: Option<uuid::Uuid>,
}

#[derive(Serialize, Deserialize, Debug)]
pub struct FetchResult {
    #[serde(default)]
    pub binary: bool,
    pub status: u16,
    pub body: String,
}

#[derive(Serialize, Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct Execution {
    #[serde(default)]
    pub live: bool,
    pub code: String,
    #[serde(default)]
    pub tests: String,
    #[serde(default)]
    pub responses: BTreeMap<String, FetchResult>,
    #[serde(default)]
    pub replay: Vec<serde_json::Value>,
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
