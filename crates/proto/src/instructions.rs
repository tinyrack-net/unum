use serde::{Deserialize, Serialize};

pub const MAX_CHARS: usize = 16_000;

#[derive(Clone, Serialize, Deserialize)]
pub struct Instructions {
    pub enabled: bool,
    pub content: String,
}
impl Default for Instructions {
    fn default() -> Self {
        Self { enabled: true, content: String::new() }
    }
}

#[derive(Serialize, Deserialize)]
pub struct Diagnostics {
    pub enabled: bool,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Prompt {
    pub text: String,
}
