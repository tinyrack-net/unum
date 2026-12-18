//! Browser sessions own disposable Chromium contexts, not the caller's credentials.
mod session;
pub use session::{Services, Session};
