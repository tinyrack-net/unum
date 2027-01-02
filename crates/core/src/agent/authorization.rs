use super::*;

pub(crate) fn service_key(mcp: &mcp_tools::McpTurn, name: &str) -> Option<String> {
    mcp.local
        .get(name)
        .map(|r| r.key())
        .or_else(|| mcp.routes.get(name).map(|(s, t)| mcp_tools::service_key(s.id, t)))
}
pub(crate) fn is_read(mcp: &mcp_tools::McpTurn, name: &str) -> bool {
    mcp.read_only.contains(name) && mcp.routes.contains_key(name)
}

pub(super) fn repeatable_read(mcp: &mcp_tools::McpTurn, name: &str) -> bool {
    is_read(mcp, name) || builtin_read(name)
}

/// Built-ins that only read. The policy classifies them separately.
pub(crate) fn builtin_read(name: &str) -> bool {
    matches!(
        name,
        "subagent_list"
            | "goal_get"
            | "subagent_read"
            | "subagent_wait"
            | "device_list"
            | "time_now"
            | "env_list"
            | "file_list"
            | "file_search"
            | "file_read"
            | "capsule_list"
            | "capsule_read"
            | "skill_read"
            | "skill_list"
            | "skill_tree"
            | "notes_search"
            | "notes_read"
            | "agent_read"
            | "chats_search"
            | "chats_read"
    )
}

async fn approval_subject(turn: &Turn<'_>, policy: &Policy) -> Result<Option<ApprovalSubject>> {
    if let Some(principal) = turn.capsule {
        return Ok(Some(ApprovalSubject::Capsule { id: principal.id().to_owned() }));
    }
    let profiles = turn.store.agent_profiles().await?;
    anyhow::ensure!(profiles.revision == policy.agent_revision, "Permissions changed");
    let agent = profiles.agents.iter().find(|p| p.id == turn.agent_id).context("Agent removed")?;
    Ok(Some(ApprovalSubject::Agent { id: agent.id, name: agent.name.clone() }))
}

async fn remember_agent_read(turn: &Turn<'_>, current: &Policy, key: &str) -> Result<()> {
    let mut profiles = turn.store.agent_profiles().await?;
    anyhow::ensure!(profiles.revision == current.agent_revision, "Permissions changed");
    let agent = profiles.agents.iter_mut().find(|p| p.id == turn.agent_id).context("Agent removed")?;
    // A remembered read is not an explicit Allow: it must never defeat a
    // subsequent block, a profile limit, or a changed MCP read classification.
    agent.permissions.insert(format!("read:{key}"), Decision::Auto);
    let saved = turn.store.set_agent_profiles(profiles).await?;
    let live = turn.current_policy().await?;
    anyhow::ensure!(
        live.revision == current.revision && live.agent_revision == saved.revision,
        "Permissions changed"
    );
    Ok(())
}

pub(super) async fn authorize(
    turn: &Turn<'_>,
    mcp: &mcp_tools::McpTurn,
    name: &str,
    args: &Value,
    worker: Option<&crate::subagents::Worker<'_>>,
) -> Result<()> {
    authorize_call(turn, mcp, name, args, worker, None).await
}

pub(super) async fn authorize_call(
    turn: &Turn<'_>,
    mcp: &mcp_tools::McpTurn,
    name: &str,
    args: &Value,
    worker: Option<&crate::subagents::Worker<'_>>,
    host: Option<&mut CodeHost<'_>>,
) -> Result<()> {
    // Only CodeHost with a live worker can project a child onto its parent chat.
    // A capsule principal drops the agent profiles, so it cannot authorize this edge.
    if name == "file_send" && (worker.is_some() || turn.policy.delegated_by.is_some()) {
        anyhow::ensure!(
            turn.policy.delegated_by.is_some()
                && turn.capsule.is_none()
                && worker.is_some_and(|w| !w.parent.unattended()),
            "Missing delegated file delivery context"
        );
    }
    if !available_in_context(
        name,
        turn.conv.unattended(),
        worker.is_some(),
        name != "capsule_capture" || turn.capture_renderer().is_some(),
    ) {
        bail!("{name} is unavailable in this execution context");
    }
    if matches!(name, "env_exec" | "file_copy") {
        anyhow::ensure!(
            args["env"].as_str().is_some_and(|v| !v.trim().is_empty()),
            "Missing env: outside a project specify the target environment"
        );
    }
    let capsule_ask = match turn.capsule {
        Some(principal) if name != "tool_search" => principal.requires_approval(name)?,
        _ => false,
    };
    if crate::runtime::is_tool(name) && turn.capsule.is_none() {
        return Ok(());
    }
    let key = service_key(mcp, name);
    let read_only = is_read(mcp, name);
    let env = args["env"].as_str();
    let current = turn.current_policy().await?;
    // Searches (including tools.search from a running script) have no second
    // per-target authorization step. Do not disclose a stale catalog on revocation.
    if name == "tool_search" {
        if current != turn.policy {
            bail!("Permissions changed; request the catalog again");
        }
        if let Some(w) = worker {
            w.recheck(turn, name, mcp).await?;
        }
    }
    let decision = if let Some((id, _)) = name.strip_prefix("capsule__").and_then(|n| n.split_once("__")) {
        // The parent capsule grants this edge, not the agent. Keep explicit
        // global Run restrictions and mandatory ceilings on both entry points.
        let mut run = Decision::Auto;
        for key in [name, "runtime_run"] {
            match crate::policy::capsule_tool_decision(&current, key, args, "run", Some(id), Decision::Auto) {
                Decision::Deny => bail!("the user's policy does not allow {name}"),
                Decision::Ask => run = Decision::Ask,
                Decision::Auto => {}
            }
        }
        run
    } else {
        crate::policy::decide(&current, name, key.as_deref(), read_only, args)
    };
    let only_capsule_asks = capsule_ask && decision == Decision::Auto;
    let decision = if only_capsule_asks { Decision::Ask } else { decision };
    if !capsule_ask && name.starts_with("schedule_") && decision != Decision::Deny {
        // Scheduler validates the arguments and owns both read prompts and
        // mandatory mutation confirmations, including calls from code.
        return Ok(());
    }
    if name == "file_preview" && args["javascript"] == true {
        return authorize_script(turn, args, worker, current, capsule_ask).await;
    }
    // Only reads may be remembered across different arguments. No blanket
    // approval for payments, messaging, browser clicks or shell commands.
    let direct = worker.is_none()
        && current.delegated_by.is_none()
        && turn.refresh.is_none()
        && !turn.conv.unattended()
        && !crate::policy::agent_scoped(&current, name, key.as_deref());
    let safe_builtin = key.is_none() && crate::policy::rememberable_builtin(name);
    let agent_read = direct && turn.capsule.is_none() && (safe_builtin || read_only);
    // A capsule grant is keyed by the installed access snapshot, never by
    // agent identity alone. Do not persist a server-advertised read as an
    // unconditional capsule tool Allow (it could later become a write).
    let capsule_revision = turn
        .capsule
        .and_then(|p| p.direct_revision())
        .filter(|_| direct && only_capsule_asks && safe_builtin && host.is_some());
    let repeatable = agent_read || capsule_revision.is_some();
    let grant = match (turn.capsule, capsule_revision) {
        (Some(p), Some(revision)) => {
            turn.grant_key(&current, &format!("capsule:{}:{revision}:tool:{name}", p.id()))
        }
        _ => turn.grant_key(&current, &format!("{}:{env:?}", key.as_deref().unwrap_or(name))),
    };
    let pending = capsule_revision.is_some() && host.as_ref().is_some_and(|h| h.remembers_tool(name));
    match decision {
        Decision::Deny => bail!("the user's policy does not allow {name}"),
        Decision::Ask if pending || repeatable && turn.conv.granted(current.revision, &grant) => {}
        // The browser asks with the actual page and control instead.
        Decision::Ask
            if !capsule_ask
                && worker.is_none()
                && crate::browser::confirms(name)
                && (name != "browser_dialog"
                    || matches!(args["action"].as_str(), Some("accept" | "dismiss"))) => {}
        Decision::Ask => {
            let action = mcp.local.get(name).map(|r| r.label()).or_else(|| {
                mcp.routes.get(name).map(|(s, t)| format!("{} · {}", s.title, t.replace('_', " ")))
            });
            let summary = if read_only {
                "This service describes the action as read-only.".to_string()
            } else if key.is_some() {
                "This may change data or send information outside Unum. Review the details before allowing it.".to_string()
            } else {
                describe(name, args)
            };
            let summary = match turn.capsule {
                Some(principal) => format!("Capsule {}: {summary}", principal.id()),
                None => summary,
            };
            let (conv, summary) = match worker {
                Some(w) => (w.parent, w.waiting(&summary)),
                None => (turn.conv, summary),
            };
            let answer = conv
                .ask_for(
                    RequestKind::Approval {
                        tool: name.to_string(),
                        arguments: args.clone(),
                        summary,
                        action,
                        remember_chat: repeatable,
                        subject: approval_subject(turn, &current).await?,
                        remember_tool: repeatable && safe_builtin,
                        remember_service: agent_read && read_only && key.is_some(),
                    },
                    worker.is_some_and(|w| w.background),
                )
                .await;
            if turn.current_policy().await? != current {
                bail!("Permissions changed during approval; request the tool again");
            }
            match answer {
                Some(Answer::Approved) => {}
                Some(Answer::ApprovedChat) if repeatable => turn.conv.grant(current.revision, grant),
                Some(Answer::ApprovedTool) if capsule_revision.is_some() => {
                    host.context("missing capsule host")?.remember_tool(name)?;
                }
                Some(Answer::ApprovedTool) if agent_read && safe_builtin => {
                    remember_agent_read(turn, &current, name).await?;
                }
                Some(Answer::ApprovedService) if agent_read && read_only => {
                    remember_agent_read(turn, &current, key.as_deref().context("unknown service")?).await?;
                }
                Some(Answer::Denied | Answer::Dismissed) => {
                    bail!("The user denied running {name}. Do not retry it; ask or continue otherwise.");
                }
                _ => bail!("no approval"),
            }
        }
        Decision::Auto => {}
    }
    Ok(())
}

/// Running a file follows the owner's permissions: no prompt when they allow it,
/// otherwise one consent per chat, or per run when a rule asks every time.
async fn authorize_script(
    turn: &Turn<'_>,
    args: &Value,
    worker: Option<&crate::subagents::Worker<'_>>,
    current: Policy,
    capsule_ask: bool,
) -> Result<()> {
    let grant = turn.grant_key(&current, "file_preview:javascript");
    let consent = crate::policy::script_consent(&current, args);
    anyhow::ensure!(consent != ScriptConsent::Denied, "the user's policy does not allow file_preview");
    let conv = worker.map_or(turn.conv, |w| w.parent);
    anyhow::ensure!(
        !turn.conv.unattended() && !conv.unattended(),
        "JavaScript previews are unavailable in scheduled tasks"
    );
    // Refuse files that can never run before interrupting the user.
    crate::file_preview::runnable(turn, args).await?;
    let remember = turn.capsule.is_none()
        && worker.is_none()
        && consent == ScriptConsent::OncePerChat
        && !crate::policy::agent_scoped(&current, "file_preview", None);
    if !capsule_ask && consent == ScriptConsent::Allowed || remember && conv.granted(current.revision, &grant)
    {
        return Ok(());
    }
    let summary = "Run this file, written by Unum, in an isolated offline browser. Screenshots, text and errors go to the model. Isolation cannot rule out that scripts transmit data.";
    let answer = conv
        .ask_for(
            RequestKind::Approval {
                tool: "file_preview".into(),
                arguments: args.clone(),
                summary: worker.map_or_else(|| summary.to_string(), |w| w.waiting(summary)),
                action: None,
                remember_chat: remember,
                subject: approval_subject(turn, &current).await?,
                remember_tool: false,
                remember_service: false,
            },
            worker.is_some_and(|w| w.background),
        )
        .await;
    if turn.current_policy().await? != current {
        bail!("Permissions changed during approval; request the tool again");
    }
    match answer {
        Some(Answer::Approved) => Ok(()),
        Some(Answer::ApprovedChat) if remember => {
            conv.grant(current.revision, grant);
            Ok(())
        }
        Some(Answer::Denied | Answer::Dismissed) => {
            bail!("The user denied running this file. Do not retry it; use a static preview or ask.")
        }
        _ => bail!("no approval"),
    }
}

/// One line for the approval card.
fn describe(name: &str, args: &Value) -> String {
    if name == "file_send" {
        return "Share these files in this chat and the owner's Files library.".into();
    }
    if name == "goal_control" {
        return match args["action"].as_str() {
            Some("pause") => "Pause this goal and stop the current turn.",
            Some("resume") => "Resume this goal and continue working automatically.",
            Some("edit") if args["resume"] == true => {
                "Replace this goal's objective and continue working automatically."
            }
            Some("edit") => "Replace this goal's objective.",
            _ => "Remove this goal and stop any active goal work.",
        }
        .into();
    }
    let env = args.get("env").and_then(Value::as_str);
    let detail = ["cmd", "path", "level", "label"]
        .iter()
        .find_map(|k| args.get(*k).and_then(Value::as_str))
        .map(|d| d.lines().next().unwrap_or(d).chars().take(160).collect::<String>());
    match (env, detail) {
        (Some(e), Some(d)) => format!("{name} on {e}: {d}"),
        (Some(e), None) => format!("{name} on {e}"),
        (None, Some(d)) => format!("{name}: {d}"),
        (None, None) => name.to_string(),
    }
}
