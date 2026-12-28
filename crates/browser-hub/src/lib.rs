//! Conversation profiles own disposable Chromium contexts, not the caller's credentials.
mod session;
pub use cdp::valid_endpoint;
pub use session::{
    FileViewport, HANDOFF_IDLE, Obscured, Services, Session, Target, WAIT_DEFAULT, WAIT_MAX, WaitFor,
    action_url, sensitive,
};
