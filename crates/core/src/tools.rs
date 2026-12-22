//! Environment tools call paired envd connections, never a local shell.

use anyhow::{Context, Result, anyhow, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use unum_proto::envd::{ExecRequest, Op, OpResult, OpValue};

use crate::{
    Environments,
    llm::{FunctionSpec, ToolSpec},
};

/// Tool output is cut to this many characters before it reaches the model.
const MAX_TOOL_OUTPUT: usize = 24_000;

pub fn specs() -> Vec<ToolSpec> {
    let env = json!({"type": "string", "description": "Environment name from env_list"});
    vec![
        spec(
            "env_list",
            "List environments with user-provided display_name and purpose (description), connection state, OS and hostname. Use name, not display_name, for tool calls. A wsl entry is a Linux distribution on parent_env. Target it directly with Linux paths and its default shell, not via Windows. Operations start it on demand.",
            json!({"type": "object", "properties": {
                "include_mcp_tools": {"type": "boolean", "description": "Include MCP tool names by server. Default false for direct calls, true in code."}
            }}),
        ),
        spec(
            "env_exec",
            "Run a shell command in an environment with the exec capability.",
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
    ]
}

fn spec(name: &'static str, description: &'static str, parameters: Value) -> ToolSpec {
    ToolSpec {
        kind: "function",
        function: FunctionSpec { name: name.into(), description: description.into(), parameters },
    }
}

#[derive(Deserialize)]
struct EnvArg {
    env: String,
}

/// Apply only to resolved model calls. Runtime and capsule calls share `call`
/// but historically receive the full listing when no argument is supplied.
pub(crate) fn apply_model_defaults(name: &str, args: &mut Value) {
    if name == "env_list"
        && let Some(obj) = args.as_object_mut()
    {
        obj.entry("include_mcp_tools").or_insert(Value::Bool(false));
    }
}

pub async fn call(hub: &Environments, name: &str, args: &Value) -> Result<String> {
    let out =
        match name {
            "env_list" => {
                let include = args
                    .get("include_mcp_tools")
                    .map_or(Ok(true), |v| v.as_bool().context("include_mcp_tools must be a boolean"))?;
                let mut envs = hub.list().await?;
                if !include {
                    // EnvInfo omits empty maps. Strip before serialization and truncation.
                    for env in &mut envs {
                        env.mcp_tools.clear();
                        env.mcp_servers.clear();
                    }
                }
                serde_json::to_string_pretty(&envs)?
            }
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
            other => bail!(
                "unknown tool {other}. Only these tools exist: {}",
                specs().iter().map(|s| s.function.name.as_str()).collect::<Vec<_>>().join(", ")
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
