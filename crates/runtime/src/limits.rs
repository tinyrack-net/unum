//! Shared by the disposable worker and its authorizing parent.
use anyhow::{Result, ensure};
use std::time::{Duration, Instant};

pub const MIB: usize = 1024 * 1024;
pub const HEAP: usize = 256 * MIB;
pub const STACK: usize = 2 * MIB;
pub const ACTIVE: Duration = Duration::from_secs(30);
pub const WALL: Duration = Duration::from_secs(600);
pub const IPC_TIMEOUT: Duration = Duration::from_secs(ACTIVE.as_secs() + 10);
pub const IPC: usize = 16 * MIB;
pub const OUTPUT: usize = 4 * MIB;
pub const TOOL_CALLS: usize = 256;
pub const TOOL_RESPONSE: usize = 8 * MIB;
pub const TOOL_TOTAL: usize = 64 * MIB;
pub const TOOL_ARGS: usize = 256 * 1024;
pub const WORKERS: usize = 4;

pub fn check(resource: &str, actual: usize, limit: usize) -> Result<()> {
    ensure!(actual <= limit, "{resource} limit exceeded: actual={actual} limit={limit}");
    Ok(())
}

pub fn timeout(resource: &str, start: Instant, limit: Duration) -> anyhow::Error {
    anyhow::anyhow!(
        "{resource} timed out: elapsed_ms={} limit_ms={}",
        start.elapsed().as_millis(),
        limit.as_millis()
    )
}
