use serde::{Deserialize, Serialize};
use uuid::Uuid;
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Frequency {
    Once,
    Interval,
    Daily,
    Weekly,
    Monthly,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Trigger {
    pub frequency: Frequency,
    pub timezone: String,
    pub date: String,
    pub time: String,
    #[serde(default)]
    pub minutes: Option<i64>,
    #[serde(default)]
    pub weekdays: Vec<u32>,
    #[serde(default)]
    pub last_day: bool,
    pub until: Option<String>,
    pub count: Option<i64>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum Action {
    Agent {
        prompt: String,
        model: Option<String>,
    },
    Reminder {
        message: String,
    },
    Capsule {
        name: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tool: Option<String>,
        args: serde_json::Value,
        digest: Option<String>,
    },
}
#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Notify {
    Always,
    Failure,
    Never,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Definition {
    pub name: String,
    pub trigger: Trigger,
    pub action: Action,
    pub project_id: Option<Uuid>,
    pub notify: Notify,
    pub grace_minutes: Option<i64>,
    /// 0 disables the deadline; 1..=60 sets a limit. Missing/null in stored
    /// definitions means 15 minutes. Omission on create defaults to 0; edits inherit.
    pub timeout_minutes: Option<i64>,
}
#[derive(Serialize, Deserialize)]
pub struct Task {
    pub id: Uuid,
    pub revision: i64,
    pub definition: Definition,
    pub state: String,
    pub next_at: i64,
    pub occurrences: i64,
    pub last_state: Option<String>,
    pub unread: i64,
}
#[derive(Serialize, Deserialize)]
pub struct Run {
    pub sequence: i64,
    pub id: Uuid,
    pub scheduled_at: i64,
    pub state: String,
    pub started_at: Option<i64>,
    pub finished_at: Option<i64>,
    pub conversation: Option<String>,
    pub result: String,
    pub manual: bool,
    pub revision: i64,
}
#[derive(Serialize, Deserialize)]
pub struct Settings {
    pub enabled: bool,
    pub access: crate::features::Access,
}
#[derive(Default, Serialize, Deserialize)]
pub struct IndexQuery {
    pub id: Option<Uuid>,
    pub q: Option<String>,
    pub state: Option<String>,
    pub cursor: Option<String>,
    pub limit: Option<u32>,
}
#[derive(Serialize, Deserialize)]
pub struct Index {
    pub next_cursor: Option<String>,
    pub settings: Settings,
    pub tasks: Vec<Task>,
}
#[derive(Serialize, Deserialize)]
pub struct Change {
    pub revision: i64,
    pub operation: String,
    pub definition: Option<Definition>,
}
#[derive(Serialize, Deserialize)]
pub struct History {
    pub before: Option<i64>,
    pub limit: Option<u32>,
    pub offset: Option<i64>,
}
