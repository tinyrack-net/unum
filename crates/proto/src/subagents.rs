use serde::{Deserialize, Serialize};
use uuid::Uuid;

/// A selector is optional only on input. Explicit null is not a selector.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TaskRequest {
    #[serde(default, deserialize_with = "selector")]
    pub agent: Option<String>,
    pub title: String,
    pub task: String,
}

fn selector<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    String::deserialize(d).map(Some)
}

/// The resolved name is kept even after a profile is renamed or deleted.
#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Task {
    pub agent: String,
    pub title: String,
    pub task: String,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Batch {
    pub tasks: Vec<TaskRequest>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Status {
    Queued,
    Running,
    WaitingForApproval,
    Completed,
    Failed,
    Blocked,
    Cancelled,
    LimitReached,
    Interrupted,
}
impl Status {
    pub fn active(self) -> bool {
        matches!(self, Self::Queued | Self::Running | Self::WaitingForApproval)
    }
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Step {
    /// Offset into public response text at invocation, in Dart UTF-16 code units.
    #[serde(default)]
    pub response_offset: usize,
    pub tool: String,
    pub arguments: serde_json::Value,
    pub ok: Option<bool>,
    pub output: Option<String>,
}
#[derive(Debug, Default, Clone, Serialize, Deserialize)]
pub struct TokenUsage {
    pub input: usize,
    pub output: usize,
    pub estimated: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Run {
    pub id: Uuid,
    pub batch: Uuid,
    /// Absent on runs saved before named delegation.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_id: Option<Uuid>,
    pub task: Task,
    pub model: String,
    pub status: Status,
    pub steps: u32,
    #[serde(default)]
    pub usage: TokenUsage,
    pub started_at: u64,
    pub finished_at: Option<u64>,
    /// Public assistant text across steps. Never reasoning, prompts or tool output.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub response: String,
    pub result: Option<String>,
    pub activity: Vec<Step>,
}

impl Run {
    pub fn compact(&self) -> Self {
        Self {
            id: self.id,
            batch: self.batch,
            agent_id: self.agent_id,
            task: Task {
                agent: self.task.agent.clone(),
                title: self.task.title.clone(),
                task: String::new(),
            },
            model: self.model.clone(),
            status: self.status,
            steps: self.steps,
            usage: self.usage.clone(),
            started_at: self.started_at,
            finished_at: self.finished_at,
            response: String::new(),
            result: None,
            activity: vec![],
        }
    }
}
