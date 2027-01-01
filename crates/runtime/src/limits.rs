//! Shared by the disposable worker and its authorizing parent.
use anyhow::{Result, ensure};
use std::time::{Duration, Instant};

pub const MIB: usize = 1024 * 1024;
pub const STACK: usize = 2 * MIB;
pub const IPC_TIMEOUT: Duration = Duration::from_secs(40);
pub const IPC: usize = 16 * MIB;
pub const OUTPUT: usize = 4 * MIB;
pub const TOOL_ARGS: usize = 256 * 1024;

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
