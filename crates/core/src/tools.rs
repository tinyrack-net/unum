//! Tools the agent can call. Every tool runs through env-hub; core itself
//! never executes generated code.

use agent_proto::{
    envd::{ExecRequest, Op, OpResult, OpValue},
    hub::{RepairLevel, RepairRequest},
};
use anyhow::{Context, Result, anyhow, bail};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::{
    hub::HubClient,
    llm::{FunctionSpec, ToolSpec},
};

/// Tool output is cut to this many characters before it reaches the model.
const MAX_TOOL_OUTPUT: usize = 24_000;

pub fn specs() -> Vec<ToolSpec> {
    let env = json!({"type": "string", "description": "Environment name from env_list"});
    vec![
        spec(
            "env_list",
            "List execution environments with their state, access mode, capabilities, allowed roots and snapshots.",
            json!({"type": "object", "properties": {}}),
        ),
        spec(
            "env_exec",
            "Run a shell command in an environment. Requires the exec capability. Sandboxes run Linux with /bin/sh; /workspace persists across repairs.",
            json!({"type": "object", "properties": {
                "env": env,
                "cmd": {"type": "string"},
                "cwd": {"type": "string"},
                "stdin": {"type": "string"},
                "timeout_sec": {"type": "integer", "description": "Default 120, max 1800"}
            }, "required": ["env", "cmd"]}),
        ),
        spec(
            "env_read_file",
            "Read a text file from an environment (up to 1 MiB).",
            json!({"type": "object", "properties": {"env": env, "path": {"type": "string"}}, "required": ["env", "path"]}),
        ),
        spec(
            "env_write_file",
            "Create or overwrite a text file in an environment. Requires fs_write.",
            json!({"type": "object", "properties": {"env": env, "path": {"type": "string"}, "content": {"type": "string"}}, "required": ["env", "path", "content"]}),
        ),
        spec(
            "env_list_dir",
            "List a directory in an environment.",
            json!({"type": "object", "properties": {"env": env, "path": {"type": "string"}}, "required": ["env", "path"]}),
        ),
        spec(
            "env_status",
            "Health and resource usage of an environment (uptime, running processes, load, memory, disk).",
            json!({"type": "object", "properties": {"env": env}, "required": ["env"]}),
        ),
        spec(
            "env_snapshot",
            "Save the environment's system layer as a snapshot before risky changes (installing packages, editing system files). Requires the snapshot capability.",
            json!({"type": "object", "properties": {"env": env, "label": {"type": "string", "description": "letters, digits, '-', '_', '.'"}}, "required": ["env", "label"]}),
        ),
        spec(
            "env_repair",
            "Repair a broken environment. Use the lowest level that fixes the problem. kill_processes: stop runaway commands. restart: restart the environment, keeps disk. rollback: restore the system layer from a snapshot (latest when omitted), keeps /workspace. rebuild: recreate the system from the base image, keeps /workspace; installed packages are lost.",
            json!({"type": "object", "properties": {
                "env": env,
                "level": {"type": "string", "enum": ["kill_processes", "restart", "rollback", "rebuild"]},
                "snapshot": {"type": "string"}
            }, "required": ["env", "level"]}),
        ),
    ]
}

fn spec(name: &'static str, description: &'static str, parameters: Value) -> ToolSpec {
    ToolSpec { kind: "function", function: FunctionSpec { name, description, parameters } }
}

#[derive(Deserialize)]
struct EnvArg {
    env: String,
}

pub async fn call(hub: &HubClient, name: &str, args: &Value) -> Result<String> {
    let out =
        match name {
            "env_list" => serde_json::to_string_pretty(&hub.list().await?)?,
            "env_exec" => {
                #[derive(Deserialize)]
                struct A {
                    env: String,
                    cmd: String,
                    cwd: Option<String>,
                    stdin: Option<String>,
                    timeout_sec: Option<u64>,
                }
                let a: A = parse(args)?;
                let op = Op::Exec(ExecRequest {
                    cmd: a.cmd,
                    cwd: a.cwd,
                    env: vec![],
                    stdin: a.stdin,
                    timeout_sec: a.timeout_sec,
                });
                match unwrap(hub.op(&a.env, &op).await?)? {
                    OpValue::Exec(r) => {
                        let mut s = match (r.exit_code, r.timed_out) {
                            (_, true) => "timed out (process group killed)\n".to_string(),
                            (Some(c), _) => format!("exit code {c}\n"),
                            (None, _) => "killed\n".to_string(),
                        };
                        if !r.stdout.is_empty() {
                            s += &format!("--- stdout ---\n{}\n", r.stdout);
                        }
                        if !r.stderr.is_empty() {
                            s += &format!("--- stderr ---\n{}\n", r.stderr);
                        }
                        if r.truncated {
                            s += "(output truncated)\n";
                        }
                        s
                    }
                    other => bail!("unexpected response {other:?}"),
                }
            }
            "env_read_file" => {
                #[derive(Deserialize)]
                struct A {
                    env: String,
                    path: String,
                }
                let a: A = parse(args)?;
                match unwrap(hub.op(&a.env, &Op::ReadFile { path: a.path, max_bytes: None }).await?)? {
                    OpValue::File { content, truncated } => {
                        if truncated {
                            content + "\n(file truncated)"
                        } else {
                            content
                        }
                    }
                    other => bail!("unexpected response {other:?}"),
                }
            }
            "env_write_file" => {
                #[derive(Deserialize)]
                struct A {
                    env: String,
                    path: String,
                    content: String,
                }
                let a: A = parse(args)?;
                let len = a.content.len();
                unwrap(hub.op(&a.env, &Op::WriteFile { path: a.path.clone(), content: a.content }).await?)?;
                format!("wrote {len} bytes to {}", a.path)
            }
            "env_list_dir" => {
                #[derive(Deserialize)]
                struct A {
                    env: String,
                    path: String,
                }
                let a: A = parse(args)?;
                match unwrap(hub.op(&a.env, &Op::ListDir { path: a.path }).await?)? {
                    OpValue::Dir { entries } => entries
                        .iter()
                        .map(|e| {
                            if e.is_dir {
                                format!("{}/", e.name)
                            } else {
                                format!("{} ({} B)", e.name, e.size)
                            }
                        })
                        .collect::<Vec<_>>()
                        .join("\n"),
                    other => bail!("unexpected response {other:?}"),
                }
            }
            "env_status" => {
                let a: EnvArg = parse(args)?;
                let info = hub.get(&a.env).await?;
                let status = match hub.op(&a.env, &Op::Status).await {
                    Ok(r) => match unwrap(r) {
                        Ok(OpValue::Status(s)) => serde_json::to_value(s)?,
                        Ok(_) => Value::Null,
                        Err(e) => json!({"error": e.to_string()}),
                    },
                    Err(e) => json!({"error": e.to_string()}),
                };
                serde_json::to_string_pretty(&json!({"env": info, "status": status}))?
            }
            "env_snapshot" => {
                #[derive(Deserialize)]
                struct A {
                    env: String,
                    label: String,
                }
                let a: A = parse(args)?;
                let info = hub.snapshot(&a.env, &a.label).await?;
                format!("snapshot {} saved; snapshots: {}", a.label, info.snapshots.join(", "))
            }
            "env_repair" => {
                #[derive(Deserialize)]
                struct A {
                    env: String,
                    level: String,
                    snapshot: Option<String>,
                }
                let a: A = parse(args)?;
                let level = match a.level.as_str() {
                    "kill_processes" => RepairLevel::KillProcesses,
                    "restart" => RepairLevel::Restart,
                    "rollback" => RepairLevel::Rollback { snapshot: a.snapshot },
                    "rebuild" => RepairLevel::Rebuild,
                    other => bail!("unknown repair level {other}"),
                };
                hub.repair(&a.env, &RepairRequest { level }).await?.summary
            }
            other => bail!(
                "unknown tool {other}. Only these tools exist: {}",
                specs().iter().map(|s| s.function.name).collect::<Vec<_>>().join(", ")
            ),
        };
    Ok(truncate(out))
}

fn parse<T: for<'de> Deserialize<'de>>(args: &Value) -> Result<T> {
    serde_json::from_value(args.clone()).context("invalid tool arguments")
}

fn unwrap(r: OpResult) -> Result<OpValue> {
    match r {
        OpResult::Ok { value } => Ok(value),
        OpResult::Err { message } => Err(anyhow!(message)),
    }
}

fn truncate(mut s: String) -> String {
    if s.len() > MAX_TOOL_OUTPUT {
        let mut cut = MAX_TOOL_OUTPUT;
        while !s.is_char_boundary(cut) {
            cut -= 1;
        }
        s.truncate(cut);
        s += "\n(output truncated)";
    }
    s
}
