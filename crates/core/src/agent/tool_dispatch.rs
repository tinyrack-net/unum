use super::*;

async fn send_files(turn: &Turn<'_>, args: &Value) -> Result<String> {
    let batch = args["files"].as_array().context("files must be an array")?;
    anyhow::ensure!(args.as_object().is_some_and(|o| o.len() == 1), "use files alone");
    anyhow::ensure!(!batch.is_empty(), "send at least one file");
    let mut files = Vec::with_capacity(batch.len());
    let result = async {
        // Stage one payload at a time; only metadata accumulates in memory.
        for (i, item) in batch.iter().enumerate() {
            files.push(prepare_file(turn, item).await.with_context(|| format!("files[{i}]"))?);
        }
        let output = serde_json::to_string(&files)?;
        // Staging can block on envd. Do not publish under stale worker permissions.
        if turn.policy.delegated_by.is_some() {
            anyhow::ensure!(
                turn.capsule.is_none() && turn.current_policy().await? == turn.policy,
                "Permissions changed; request the tool again"
            );
        }
        turn.conv.show_attachments(&files).await?;
        Ok(output)
    }
    .await;
    if result.is_err() {
        for (item, file) in batch.iter().zip(files) {
            if item.get("id").is_none() {
                let _ = turn.server.attachments.discard(file.id).await;
            }
        }
    }
    result
}

async fn prepare_file(turn: &Turn<'_>, args: &Value) -> Result<Attachment> {
    let fields = args.as_object().context("expected file arguments")?;
    anyhow::ensure!(
        fields.keys().all(|key| matches!(key.as_str(), "id" | "text" | "path" | "env" | "name"))
            && fields.values().all(Value::is_string),
        "unsupported file argument"
    );
    let file = match (args["id"].as_str(), args["text"].as_str(), args["path"].as_str()) {
        (Some(id), None, None) if fields.len() == 1 => {
            turn.server.attachments.accessible(id.parse()?).await?
        }
        (None, Some(text), None) if !fields.contains_key("env") => {
            let name = args["name"].as_str().filter(|v| !v.trim().is_empty()).context("missing file name")?;
            turn.server.attachments.stage(name, text.as_bytes().to_vec()).await?
        }
        (None, None, Some(path)) if !path.is_empty() => {
            use base64::{Engine, engine::general_purpose::STANDARD};
            use unum_proto::envd::{Op, OpResult, OpValue};
            let env = args["env"].as_str().context("missing environment")?;
            let name = args["name"].as_str().filter(|n| !n.is_empty()).unwrap_or(path);
            let path = path.to_owned();
            let bytes = match turn.hub.op(env, &Op::ReadBytes { path }).await? {
                OpResult::Ok { value: OpValue::Bytes { data } } => STANDARD.decode(data)?,
                OpResult::Err { message } => bail!("{message}"),
                _ => bail!("Unexpected response from envd"),
            };
            turn.server.attachments.stage(name, bytes).await?
        }
        _ => bail!("provide text and name, an environment path, or a file id"),
    };
    Ok(file)
}

pub(super) async fn dispatch(
    turn: &Turn<'_>,
    features: &crate::features::Prepared,
    mcp: &mcp_tools::McpTurn,
    capabilities: &crate::composition::Capabilities,
    name: &str,
    args: &Value,
) -> Result<String> {
    match name {
        "time_now" => current_time(args, chrono::Utc::now()),
        n if n.starts_with("schedule_") => crate::scheduler::tools::call(turn, n, args).await,

        n if crate::features::Prepared::owns(n) => features.call(turn, n, args).await,
        "file_list" | "file_search" => {
            turn.server.attachments.browse(turn.conv.id, args, name == "file_search").await
        }
        "file_write" => Ok(turn.server.attachments.write_text(args).await?.to_string()),
        "file_edit" => Ok(turn.server.attachments.edit_text(args).await?.to_string()),
        "file_send" => send_files(turn, args).await,
        "file_copy" => {
            use base64::{Engine, engine::general_purpose::STANDARD};
            use unum_proto::envd::{Op, OpResult};
            let env = args["env"].as_str().context("missing environment")?;
            let a = turn.server.attachments.accessible(serde_json::from_value(args["id"].clone())?).await?;
            let path = args["path"].as_str().filter(|s| !s.is_empty()).context("missing destination path")?;
            let path = path.to_owned();
            let data = STANDARD.encode(turn.server.attachments.bytes(a.id).await?);
            match turn.hub.op(env, &Op::WriteBytes { path, data }).await? {
                OpResult::Ok { .. } => Ok(format!("Copied {} bytes", a.size)),
                OpResult::Err { message } => bail!("{message}"),
            }
        }
        "ask_user" => ask_user(turn, args).await,
        "request_credential" => request_credential(turn, args).await,
        n if mcp.local.contains_key(n) || mcp.routes.contains_key(n) => {
            let current = turn.current_policy().await?;
            let key = service_key(mcp, n);
            let decision = crate::policy::decide(&current, n, key.as_deref(), is_read(mcp, n), args);
            // Remembering a read may just have made it Auto. An Ask, on the
            // other hand, requires the exact policy used for authorization.
            anyhow::ensure!(
                decision == Decision::Auto || (decision == Decision::Ask && current == turn.policy),
                "MCP policy changed; start a new turn"
            );
            if let Some(route) = mcp.local.get(n) {
                route.call(turn.hub, args).await
            } else {
                mcp_tools::call(turn.mcp, turn.conv, mcp, n, args).await
            }
        }
        "mcp_add" => {
            if turn.store.mcp_access().await != unum_proto::mcp::McpAccess::Manage {
                bail!("MCP management disabled");
            }
            mcp_tools::call(turn.mcp, turn.conv, mcp, name, args).await
        }
        n if crate::devices::Devices::is_device_tool(n) => {
            turn.devices.call(n, args, &turn.current_policy().await?).await
        }
        n if crate::browser::is_browser_tool(n) => crate::browser::bounded::call(turn, n, args).await,
        n if skill_tools::is_skill_tool(n) => {
            let policy = turn.current_policy().await?;
            skill_tools::Permissions::new(&policy, turn.store.skill_access().await)
                .with_capabilities(capabilities)
                .call(turn.skills, n, args)
                .await
        }
        _ => environment_call(turn, mcp, name, args).await,
    }
}

pub(crate) fn current_time(args: &Value, now: chrono::DateTime<chrono::Utc>) -> Result<String> {
    #[derive(serde::Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Args {
        timezone: Option<String>,
    }
    let args: Args = serde_json::from_value(args.clone())?;
    let zone = args
        .timezone
        .as_deref()
        .unwrap_or("UTC")
        .parse::<chrono_tz::Tz>()
        .context("Expected an IANA time zone")?;
    Ok(json!({"utc":now.to_rfc3339(),"timezone":zone.name(),"local":now.with_timezone(&zone).to_rfc3339()})
        .to_string())
}

#[test]
fn time_is_explicit_and_zone_aware() {
    let now = "2026-01-01T20:00:00Z".parse().unwrap();
    let read = |args| serde_json::from_str::<Value>(&current_time(&args, now).unwrap()).unwrap();
    assert_eq!(read(json!({}))["timezone"], "UTC");
    assert_eq!(read(json!({"timezone":"Asia/Seoul"}))["local"], "2026-01-02T05:00:00+09:00");
    assert!(current_time(&json!({"timezone":"Not/AZone"}), now).is_err());
}

async fn environment_call(
    turn: &Turn<'_>,
    mcp: &mcp_tools::McpTurn,
    name: &str,
    args: &Value,
) -> Result<String> {
    use crate::projects::nested_instructions;
    let out = tools::call(turn, mcp, name, args).await?;
    if name == "env_exec"
        && let Some(project) = turn.project
        && args["env"] == project.env
        && let Some(cwd) = args.get("cwd").and_then(Value::as_str)
    {
        let nested = nested_instructions(turn.hub, project, cwd).await;
        if !nested.is_empty() {
            let mut s = out;
            for (file, text) in nested {
                s += &format!("\n\n<nested_instructions file=\"{file}\">\n{text}\n</nested_instructions>");
            }
            return Ok(s);
        }
    }
    Ok(out)
}
