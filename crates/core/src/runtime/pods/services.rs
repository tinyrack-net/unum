//! Pods have no conversation for approvals or elicitation. Only dispatch exact
//! remote routes, never the agent's generic tool dispatcher or MCP management.
use anyhow::{Context, Result, anyhow, ensure};
use serde_json::{Value, json};
use unum_proto::mcp::{McpAccess, McpStatus};

use crate::{
    UserScope, agent,
    catalog::Catalog,
    mcp, mcp_tools,
    policy::{self, Decision, Policy},
};

const UNAVAILABLE: &str = "unavailable Capsule service";

fn permitted(policy: &Policy, name: &str, key: &str, args: &Value) -> bool {
    // Service overrides replace (rather than supplement) name rules in decide.
    // Check both independently and never grant a read-only hint any authority.
    [None, Some(key)]
        .into_iter()
        .all(|service| policy::decide(policy, name, service, false, false, args) == Decision::Auto)
}

pub(super) async fn names(app: &UserScope, policy: &Policy, write: bool) -> Result<Vec<String>> {
    if !write {
        return Ok(Vec::new());
    }
    let turn = mcp_tools::prepare(&app.mcp, McpAccess::Use).await;
    let mut names = Vec::new();
    for (name, (server, _)) in &turn.routes {
        if server.enabled
            && let Some(key) = agent::service_key(&turn, name)
            && permitted(policy, name, &key, &Value::Null)
        {
            names.push(name.clone());
        }
    }
    names.sort_unstable();
    Ok(names)
}

pub(super) async fn call(
    app: &UserScope,
    policy: &Policy,
    write: bool,
    name: &str,
    args: Value,
) -> Result<Value> {
    ensure!(write && name.starts_with("mcp__"), UNAVAILABLE);
    let raw = args.to_string();
    ensure!(raw.len() <= 64 * 1024, "tool arguments too large");
    let turn = mcp_tools::prepare(&app.mcp, McpAccess::Use).await;
    let (server, tool) = turn.routes.get(name).context(UNAVAILABLE)?;
    let key = agent::service_key(&turn, name).context(UNAVAILABLE)?;
    ensure!(server.enabled && permitted(policy, name, &key, &args), UNAVAILABLE);
    let spec = turn.specs.iter().find(|s| s.function.name == name).context(UNAVAILABLE)?;
    let (catalog, _) = Catalog::build(vec![spec.clone()], &turn);
    let (_, args) =
        catalog.resolve(&[], name, &raw).map_err(|_| anyhow!("invalid service arguments or schema"))?;

    // Mirror mcp_tools::call without a conversation. Check uniqueness across
    // all live connections too, since normalized names can collide.
    let mut schema = app.mcp.schemas(server).await.remove(tool).context(UNAVAILABLE)?;
    schema.as_object_mut().context(UNAVAILABLE)?.entry("type").or_insert(json!("object"));
    ensure!(schema == spec.function.parameters, UNAVAILABLE);
    let current = app.store.policy().await?;
    ensure!(current == *policy && permitted(&current, name, &key, &args), UNAVAILABLE);
    let servers = app.mcp.list().await?;
    let mut selected = None;
    for s in &servers {
        if !s.enabled || s.status != McpStatus::Connected {
            continue;
        }
        for t in &s.tools {
            if mcp::tool_name(&s.name, &t.name) == name {
                ensure!(selected.is_none(), UNAVAILABLE);
                selected = Some((s, &t.name));
            }
        }
    }
    let (live, target) = selected.context(UNAVAILABLE)?;
    ensure!(
        live.id == server.id
            && live.url == server.url
            && live.name == server.name
            && live.auth == server.auth
            && live.secret_id == server.secret_id
            && live.tools == server.tools
            && target == tool,
        UNAVAILABLE
    );
    ensure!(app.is_active(), UNAVAILABLE);
    let output = app
        .mcp
        .call_tool(live, tool, args, None)
        .await
        .map_err(|_| anyhow!("service call failed; do not repeat writes"))?;
    ensure!(output.len() <= 512 * 1024, "tool result too large; do not repeat writes");
    Ok(serde_json::from_str(&output).unwrap_or(Value::String(output)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn both_rules_must_allow_writes() {
        let name = "mcp__shop__buy";
        let key = "service:123:627579";
        let mut p = Policy { mode: policy::Mode::Smart, ..Default::default() };
        let allowed = |p: &Policy| permitted(p, name, key, &Value::Null);
        p.rules.insert(format!("read:{key}"), Decision::Auto);
        p.rules.insert(name.into(), Decision::Auto);
        assert!(!allowed(&p));
        p.rules.insert("service:123:*".into(), Decision::Auto);
        assert!(allowed(&p));
        p.rules.insert(name.into(), Decision::Ask);
        assert!(!allowed(&p));
        p.rules.insert(name.into(), Decision::Auto);
        p.rules.insert(key.into(), Decision::Deny);
        assert!(!allowed(&p));
    }
}
