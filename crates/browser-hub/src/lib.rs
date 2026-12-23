//! Browser sessions own disposable Chromium contexts, not the caller's credentials.
mod session;
pub use cdp::valid_endpoint;
pub use session::{HANDOFF_IDLE, Services, Session};
