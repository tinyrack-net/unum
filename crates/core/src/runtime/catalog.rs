//! Non-editable boundaries visible to administrators, not prompt context.
//! Use runtime constants where available, and regression-check the cross-crate contract.
use unum_proto::runtime::ResourceBoundary;
use unum_proto::runtime::RuntimeFault;
use unum_runtime::limits;
pub(super) fn storage(bytes: usize) -> Result<(), RuntimeFault> {
    RuntimeFault::check_bytes("STORAGE_FULL", bytes, unum_proto::runtime::CAPSULE_KV_BYTES)
}
#[test]
fn storage_checks_kv() {
    use unum_proto::runtime::CAPSULE_KV_BYTES;
    assert!(storage(CAPSULE_KV_BYTES).is_ok());
    assert_eq!(storage(CAPSULE_KV_BYTES + 1).unwrap_err().code, "STORAGE_FULL");
}

pub(crate) fn boundaries() -> Vec<ResourceBoundary> {
    let mut rows = Vec::new();
    let mut add = |group: &str, key: &str, kind: &str, value: &str, reason: &str| {
        rows.push(ResourceBoundary {
            key: format!("{group}.{key}"),
            group: group.into(),
            kind: kind.into(),
            value: value.into(),
            reason: reason.into(),
        })
    };
    let mib = |name: &str, n: usize| format!("{name} · {} MiB", n / limits::MIB);
    add("runtime", "stack", "engine", &mib("QuickJS stack", limits::STACK), "memory");
    add("runtime", "thread", "engine", &mib("Thread stack", 4 * limits::STACK), "memory");
    add("runtime", "ipc", "deferred", &mib("IPC frame", limits::IPC), "wire");
    add("runtime", "ipcWrite", "fixed", &format!("IPC write · {} s", limits::IPC_TIMEOUT.as_secs()), "wire");
    add("runtime", "ipcRead", "fixed", "IPC read · min(active + 10 s, wall)", "wire");
    add("runtime", "output", "deferred", &mib("JS output", limits::OUTPUT), "output");
    add("runtime", "args", "deferred", &format!("Tool arguments · {} KiB", limits::TOOL_ARGS / 1024), "wire");
    add(
        "runtime",
        "depth",
        "security",
        &format!("Capsule nesting · {}", unum_proto::runtime::CAPSULE_DEPTH),
        "isolation",
    );
    add("storage", "pool", "fixed", "Core DB pool · PostgreSQL 10", "memory");
    add("storage", "kv", "deferred", &mib("KV", unum_proto::runtime::CAPSULE_KV_BYTES), "storage");
    add(
        "storage",
        "postgresSql",
        "engine",
        &format!(
            "PostgreSQL SQL · {} KiB / {} tokens / nesting {} / parser depth {}",
            super::pg_store::STATEMENT_BYTES / 1024,
            super::pg_store::MAX_TOKENS,
            super::pg_store::MAX_DEPTH,
            super::pg_store::PARSER_DEPTH
        ),
        "input",
    );
    add(
        "storage",
        "postgresRows",
        "engine",
        &format!(
            "PostgreSQL · {} rows per cursor fetch / {} MiB per result or page / connections ≤ workers",
            super::pg_store::CURSOR_ROWS,
            limits::OUTPUT / limits::MIB
        ),
        "output",
    );
    add(
        "network",
        "inline",
        "deferred",
        &format!(
            "{} / stream frame up to {} KiB",
            mib("Direct fetch inline", unum_proto::runtime::FETCH_INLINE_BYTES),
            super::streams::CHUNK / 1024
        ),
        "transfer",
    );
    add(
        "network",
        "file",
        "deferred",
        &format!(
            "Streaming file · {} MiB (multipart); inline · {} MiB",
            crate::attachments::MAX_STREAM_BYTES / limits::MIB as u64,
            unum_proto::client::MAX_FILE_BYTES / limits::MIB
        ),
        "transfer",
    );
    add(
        "network",
        "view",
        "deferred",
        &format!(
            "Browser GET + local API · {} KiB per pull; legacy GET 1 MiB",
            unum_proto::runtime::pipe::CHUNK / 1024
        ),
        "wire",
    );
    add("network", "headers", "fixed", "HTTP headers · 32 KiB", "protocol");
    add("network", "url", "fixed", "Capsule GET URL · 2,048 B", "input");
    add(
        "network",
        "redirect",
        "security",
        &format!("GET / HEAD · same origin ×{}", super::transport::MAX_REDIRECTS),
        "isolation",
    );
    add("network", "vault", "security", "Vault · HTTPS / TLS only", "isolation");
    add("network", "sockets", "deferred", "Socket · write 16 MiB / field 64 KiB / read 2 MiB", "transfer");
    add("capsule", "source", "fixed", &mib("Source", super::project::SOURCE_BYTES), "memory");
    add("capsule", "import", "fixed", "Import · 2 MiB / PUT 7 MiB", "transfer");
    add("capsule", "path", "fixed", "Source path · view 200 B / tool 240 B", "input");
    add("capsule", "sourceRead", "fixed", "Source read · 8,000 / max 16,000 chars", "output");
    add("capsule", "review", "fixed", "Review card · 576 KiB", "wire");
    add("capsule", "dependencies", "fixed", "Dependency scripts · 16 MiB", "memory");
    add("capsule", "form", "fixed", "Form · 64 fields / key 128 B / value 16 KiB / 64 KiB total", "input");
    add(
        "capsule",
        "api",
        "deferred",
        &format!(
            "Local API · path 2,048 B / POST {} KiB / inline preview and view tool {} KiB",
            unum_proto::runtime::CAPSULE_POST_BYTES / 1024,
            unum_proto::runtime::CAPSULE_RESPONSE_BYTES / 1024
        ),
        "wire",
    );
    add("capsule", "html", "deferred", "HTML / unum.call result · 128 KiB", "output");
    add("capsule", "capture", "fixed", "Capture · concurrency 2 / seed ×6 / JPEG 8 MiB", "memory");
    add("capsule", "client", "fixed", "View · native startup 25 s / check 15 s", "scheduling");
    add("browser", "open", "fixed", "Open · 120 s", "scheduling");
    add("browser", "cdp", "security", "CDP frame · 64 MiB", "wire");
    add("browser", "transfer", "fixed", "Browser transfer · 90 s / chunk 192 KiB", "transfer");
    add("browser", "preview", "fixed", "Preview · 2 MiB / 128–2,048 px / 12 actions / console ×20", "memory");
    add("browser", "render", "fixed", "Preview · static 10 s / JS 20 s", "scheduling");
    add("browser", "file", "deferred", "Files · 10 per send / image 20 MiB / file 32 MiB", "transfer");
    add("browser", "image", "security", "Image · 48 MP / high 2,048 px / original 4,096 px", "memory");
    add(
        "browser",
        "fileRead",
        "deferred",
        &format!(
            "File read · preload 512 KiB / chunk {} MiB / 24,000 chars",
            unum_proto::runtime::FILE_READ_BYTES / limits::MIB
        ),
        "transfer",
    );
    add("browser", "edit", "fixed", "File edit · 128 edits / 100,000 matches / 32 MiB", "memory");
    add("browser", "pdf", "fixed", "PDF · 8 pages / 64,000 chars per page / 256 KiB / PNG 20 MiB", "output");
    add(
        "browser",
        "audio",
        "engine",
        "Audio · 300 s / 16 kHz / 100,000 packets / 60M frames / 10 s decode",
        "memory",
    );
    add("agent", "envMcp", "fixed", "MCP · 64 servers / 2,048 tools / catalog 4 MiB", "memory");
    add("agent", "localMcp", "fixed", "Local MCP · discovery 15 s / call 60 s / 4 MiB", "wire");
    add(
        "agent",
        "remoteMcp",
        "fixed",
        "Remote MCP · connect 20 s / idle 30 min / redirects ×3",
        "scheduling",
    );
    add(
        "agent",
        "discovery",
        "fixed",
        "MCP discovery · 8 concurrent / 3 s each / refresh 20 s",
        "scheduling",
    );
    add("agent", "search", "fixed", "Tool search · 30 results / 16 names / 256 chars / 12 KiB", "output");
    add("agent", "truncate", "deferred", "Tool output truncation · 24,000 B", "output");
    add("agent", "subagents", "fixed", "Subagents · 16 IDs / wait 120 s / recent 20", "scheduling");
    add("agent", "activity", "fixed", "Subagent output · 128 KiB / arguments 2 KiB", "output");
    add("agent", "questions", "fixed", "Questions · 6 × 8 options / 2,000 chars", "input");
    add(
        "agent",
        "context",
        "engine",
        "Compaction · 90% / 2 attempts / 32,768 tokens / 256 requests",
        "memory",
    );
    add("scheduler", "runtime", "fixed", "Run · 0 or 1–60 min / 3 slots", "scheduling");
    add("scheduler", "input", "fixed", "Name 256 B / model 512 B / prompt & args 32 KiB each", "input");
    add("scheduler", "repeat", "fixed", "Interval · 5–525,600 min / repeat ×1,000,000", "scheduling");
    add("scheduler", "grace", "fixed", "Grace · 0–525,600 min", "scheduling");
    add("scheduler", "batch", "fixed", "Due jobs · batch 100 / poll 2 s", "scheduling");
    add("scheduler", "history", "fixed", "Search · max 100 / history 30 / result 32,768 chars", "output");
    add(
        "scheduler",
        "rules",
        "security",
        "Refresh · exact HTTPS origins / modal 2,048 B / button 256 B / load 30 s",
        "isolation",
    );
    add("scheduler", "refresh", "fixed", "Refresh · interval 0–86,400 s / timeout wall + 60 s", "scheduling");
    rows
}

#[test]
fn catalog_is_unambiguous_and_covers_every_group() {
    use std::collections::BTreeSet;
    let list = boundaries();
    assert_eq!(list.len(), 60, "review inventory changes and update resource documentation");
    let mut keys = BTreeSet::new();
    for b in &list {
        assert!(keys.insert(&b.key));
        assert!(!b.value.is_empty());
        assert!(matches!(
            b.reason.as_str(),
            "memory"
                | "storage"
                | "input"
                | "transfer"
                | "output"
                | "protocol"
                | "wire"
                | "scheduling"
                | "isolation"
        ));
        assert!(matches!(b.kind.as_str(), "fixed" | "engine" | "security" | "deferred"));
    }
    for group in ["runtime", "storage", "network", "capsule", "browser", "agent", "scheduler"] {
        assert!(list.iter().any(|b| b.group == group));
    }
    for setting in unum_proto::runtime::ResourcePolicy::default().settings() {
        assert!(!keys.contains(&setting.key));
    }
}
