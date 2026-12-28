//! Every permission key the owner can set, whether or not it is usable now.
//! Names come from the definitions the agent registry advertises.
use super::{Decision, Policy, browser_consent, decide};
use crate::{UserScope, agent, browser, mcp, mcp_tools, scheduler};
use anyhow::Result;
use serde_json::Value;
use std::collections::BTreeMap;
use unum_proto::policy::PolicyTool;

#[cfg(test)]
mod tests;

const GROUPS: [&str; 13] = [
    "env_*",
    "file_*",
    "browser_*",
    "device_*",
    "subagent_*",
    "skill_*",
    "notes_*",
    "instructions_*",
    "chats_*",
    "goal_*",
    "schedule_*",
    "capsule_*",
    "capsule__*",
];

/// The most specific wildcard, as in the policy lookup.
fn group(name: &str) -> &'static str {
    if name == "agent_read" {
        return "instructions_*";
    }
    GROUPS
        .into_iter()
        .filter(|g| g.strip_suffix('*').is_some_and(|prefix| name.starts_with(prefix)))
        .max_by_key(|g| g.len())
        .unwrap_or("*")
}

fn installed_id(name: &str) -> Option<&str> {
    name.strip_prefix("capsule__")?.split_once("__").map(|(id, _)| id)
}

/// Discovery is existential for tools taking a capsule argument. Check the same
/// id against all delegating profiles; a grant for a different id cannot help.
pub(crate) fn capsule_visible(p: &Policy, name: &str) -> Option<bool> {
    use crate::runtime::capsule_operation;
    use Decision::{Ask, Deny};
    if let Some(id) = installed_id(name) {
        return Some(
            [name, "runtime_run"].into_iter().all(|tool| {
                super::capsule_tool_decision(p, tool, &Value::Null, "run", Some(id), Ask) != Deny
            }),
        );
    }
    if !name.starts_with("capsule_") || !crate::runtime::is_tool(name) {
        return None;
    }
    if name == "capsule_capture" && super::rule(p, "browser_screenshot") == Some(Deny) {
        return Some(false);
    }
    let allowed = |id| {
        capsule_operation(p, name, &Value::Null, id, false) != Deny
            && (name != "capsule_capture"
                || capsule_operation(p, "capsule_preview", &Value::Null, id, false) != Deny)
    };
    if allowed(None)
        || (name == "capsule_save"
            && capsule_operation(p, name, &serde_json::json!({"revision":0}), None, false) != Deny)
    {
        return Some(true);
    }
    Some(
        std::iter::once(&p.rules)
            .chain(super::profiles(p))
            .chain(&p.ceilings)
            .flat_map(|rules| rules.keys())
            .filter_map(|key| key.strip_prefix("capsule:")?.split_once(':').map(|(_, id)| id))
            .any(|id| allowed(Some(id))),
    )
}

/// Browser effects confirm on their own, so their outcome is not `decide` alone.
/// Built-ins never pass a read-only hint to the policy.
fn global(policy: &Policy, name: &str) -> Decision {
    if let Some(id) = installed_id(name) {
        return super::capsule_tool_decision(policy, name, &Value::Null, "run", Some(id), Decision::Ask);
    }
    if name.starts_with("capsule_") && crate::runtime::is_tool(name) {
        return crate::runtime::capsule_operation(policy, name, &Value::Null, None, false);
    }
    if browser::confirms(name) || browser::PERMISSIONS.iter().any(|(key, _)| *key == name) {
        browser_consent(policy, name)
    } else {
        decide(policy, name, None, false, &Value::Null)
    }
}

fn read_only(name: &str) -> bool {
    agent::builtin_read(name)
        || scheduler::tools::is_read(name)
        || matches!(
            name,
            "browser_tabs" | "browser_snapshot" | "browser_blockers" | "browser_wait" | "capsule_info"
        )
}

/// Sorted by key. Uses the saved global policy only, never a profile's limits.
pub(crate) async fn list(app: &UserScope) -> Result<Vec<PolicyTool>> {
    let policy = app.store.policy().await?;
    let mut named: BTreeMap<String, String> = agent::builtins()
        .into_iter()
        // No rules: a blocked capability must stay listed.
        .chain(app.devices.prepare(&Policy::default()))
        .chain(app.runtime.capsule_specs().await?)
        .map(|s| (s.function.name, s.function.description))
        .collect();
    let fixed = [("device_location", "Read the location of a device that shares it.")];
    for (key, description) in browser::PERMISSIONS.into_iter().chain(fixed) {
        named.entry(key.into()).or_insert_with(|| description.into());
    }
    let mut tools: BTreeMap<String, PolicyTool> = named
        .into_iter()
        .map(|(key, description)| {
            let tool = PolicyTool {
                group: group(&key).into(),
                read_only: read_only(&key),
                global: global(&policy, &key),
                description,
                key: key.clone(),
            };
            (key, tool)
        })
        .collect();
    for server in app.mcp.list().await? {
        for tool in &server.tools {
            let key = mcp_tools::service_key(server.id, &tool.name);
            // A repeated name is read-only only if every definition says so.
            let read_only = server.tools.iter().all(|t| t.name != tool.name || t.read_only);
            let name = mcp::tool_name(&server.name, &tool.name);
            tools.entry(key.clone()).or_insert_with(|| PolicyTool {
                group: mcp_tools::service_key(server.id, "") + "*",
                description: tool.description.chars().take(1000).collect(),
                read_only,
                global: decide(&policy, &name, Some(&key), read_only, &Value::Null),
                key,
            });
        }
    }
    // Exact keys of environment MCP tools end with the connection.
    let key = format!("{}*", mcp_tools::LOCAL_KEY_PREFIX);
    tools.insert(
        key.clone(),
        PolicyTool {
            group: group(&key).into(),
            description: "Tools of MCP servers that run in connected environments.".into(),
            read_only: false,
            global: decide(&policy, &key, Some(&key), false, &Value::Null),
            key,
        },
    );
    Ok(tools.into_values().collect())
}
