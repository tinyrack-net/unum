use serde::{Deserialize, Serialize};
use uuid::Uuid;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Definition {
    pub name: String,
    pub description: String,
    pub instructions: String,
    pub enabled: bool,
    pub read_only: bool,
    #[serde(default)]
    pub skills: Vec<Uuid>,
    #[serde(default)]
    pub mcp_servers: Vec<Uuid>,
    pub max_steps: Option<u32>,
    pub provider: Option<Uuid>,
    pub model: Option<String>,
}

pub fn defaults() -> Vec<Definition> {
    [
        ("general", "Complete an independent task, including edits when requested.", false),
        ("explorer", "Explore files and explain code with precise file references.", true),
        ("researcher", "Compare evidence from available files and notes. Cite sources and gaps.", true),
        (
            "reviewer",
            "Review work for correctness, regressions and missing tests. Prioritize findings.",
            true,
        ),
    ]
    .into_iter()
    .map(|(name, role, read_only)| Definition {
        name: name.into(),
        description: role.into(),
        instructions: role.into(),
        enabled: true,
        read_only,
        skills: vec![],
        mcp_servers: vec![],
        max_steps: None,
        provider: None,
        model: None,
    })
    .collect()
}

pub fn validate(agents: &[Definition]) -> Result<(), &'static str> {
    if agents.len() > 32 {
        return Err("At most 32 agents");
    }
    for (i, a) in agents.iter().enumerate() {
        if a.name.is_empty()
            || a.name.len() > 48
            || !a
                .name
                .bytes()
                .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || matches!(c, b'-' | b'_'))
            || agents[..i].iter().any(|other| other.name == a.name)
        {
            return Err("Agent IDs must be unique lowercase letters, digits, - or _ (1–48 characters)");
        }
        if a.description.trim().is_empty()
            || a.description.len() > 512
            || a.instructions.trim().is_empty()
            || a.instructions.len() > 16384
        {
            return Err("Provide a description (up to 512 bytes) and instructions (up to 16384 bytes)");
        }
        if a.skills.len() > 256 || a.mcp_servers.len() > 128 {
            return Err("Too many allowed skills or services");
        }
        if a.max_steps.is_some_and(|n| !(1..=40).contains(&n)) {
            return Err("Invalid step limit");
        }
        if a.provider.is_some() != a.model.is_some()
            || a.provider.is_some_and(|id| id.is_nil())
            || a.model
                .as_ref()
                .is_some_and(|m| m.trim().is_empty() || m.len() > 512 || m.chars().any(char::is_control))
        {
            return Err("Select a saved provider and model or inherit both");
        }
    }
    Ok(())
}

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
    pub tasks: Vec<Task>,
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
    pub task: Task,
    pub model: String,
    pub status: Status,
    pub steps: u32,
    #[serde(default)]
    pub usage: TokenUsage,
    pub started_at: u64,
    pub finished_at: Option<u64>,
    pub result: Option<String>,
    pub activity: Vec<Step>,
}
