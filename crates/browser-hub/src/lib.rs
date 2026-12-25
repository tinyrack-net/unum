//! Conversation profiles own disposable Chromium contexts, not the caller's credentials.
mod session;
pub use cdp::valid_endpoint;
pub use session::{FileViewport, HANDOFF_IDLE, Services, Session, Target, action_url, sensitive};
