use super::{FunctionSpec, McpTurn, ToolSpec};
use anyhow::{Result, bail};
use env_hub::Environments;
use serde_json::Value;
use sha2::{Digest, Sha256};
use unum_proto::envd::{OpResult, OpValue};

/// Policy keys of environment MCP tools start with this and last for one connection.
pub(crate) const KEY_PREFIX: &str = "env_service:";

pub struct Route {
    pub env: String,
    pub server: String,
    tool: String,
    generation: uuid::Uuid,
}

impl Route {
    pub fn key(&self) -> String {
        // Local tools never get persistent read grants. A reconnect invalidates exact rules.
        format!("{KEY_PREFIX}{}:{}", self.generation, self.identity())
    }
    fn identity(&self) -> String {
        format!("{}:{}:{}", self.env, hex::encode(&self.server), hex::encode(&self.tool))
    }
    pub fn label(&self) -> String {
        format!("{} · {} · {}", self.env, self.server, self.tool)
    }
    fn name(&self) -> String {
        let mut name = format!("envmcp__{}__{}__{}", self.env, self.server, self.tool);
        let clean = |c: char| c.is_ascii_alphanumeric() || matches!(c, '_' | '-');
        if name.len() > 64
            || !name.chars().all(clean)
            || self.server.contains("__")
            || self.tool.contains("__")
        {
            name = name.chars().map(|c| if clean(c) { c } else { '_' }).take(47).collect();
            name += &format!("_{:.16}", hex::encode(Sha256::digest(self.identity())));
        }
        name
    }
    pub async fn call(&self, hub: &Environments, args: &Value) -> Result<String> {
        match hub.mcp_call(&self.env, self.generation, &self.server, &self.tool, args.clone()).await? {
            OpResult::Ok { value: OpValue::McpResult { result } } => crate::mcp::render_tool_result(&result),
            OpResult::Err { message } => bail!("{message}"),
            _ => bail!("Unexpected MCP reply"),
        }
    }
}

impl McpTurn {
    // env_list is also a discovery surface, including its legacy full listing
    // in code. Match raw names to unambiguous routes, not normalized aliases.
    pub(crate) fn filter_inventory(
        &self,
        envs: &mut [unum_proto::hub::EnvInfo],
        snapshot: &crate::policy::Policy,
        current: &crate::policy::Policy,
    ) {
        use crate::policy::{Decision, decide};
        let mut allowed = std::collections::HashSet::new();
        for (name, route) in &self.local {
            let key = route.key();
            if [snapshot, current]
                .into_iter()
                .all(|p| decide(p, name, Some(&key), false, &Value::Null) != Decision::Deny)
            {
                allowed.insert((route.env.as_str(), route.server.as_str(), route.tool.as_str()));
            }
        }
        for env in envs {
            env.mcp_tools.retain(|server, tools| {
                tools.retain(|tool| allowed.contains(&(env.name.as_str(), server.as_str(), tool.as_str())));
                !tools.is_empty()
            });
            env.mcp_servers.retain_mut(|server| {
                let Some(tools) = env.mcp_tools.get(&server.name) else { return false };
                server.tool_names = None; // Settings-only discovery metadata.
                server.tools = tools.len();
                true
            });
        }
    }

    pub async fn add_local(&mut self, hub: &Environments) -> Result<()> {
        let mut candidates = std::collections::BTreeMap::new();
        for env in hub.list().await? {
            let Some((generation, tools)) = hub.mcp_catalog(&env.name) else { continue };
            for t in tools {
                if !t.schema.is_object() || t.name.is_empty() {
                    continue;
                }
                let route = Route { env: env.name.clone(), server: t.server, tool: t.name, generation };
                let name = route.name();
                let description = format!(
                    "[Environment: {} | {} | MCP: {} | tool: {}] {}",
                    env.name,
                    env.os.as_deref().unwrap_or("unknown"),
                    route.server,
                    route.tool,
                    t.description.chars().take(1000).collect::<String>()
                );
                let spec = ToolSpec {
                    kind: "function",
                    function: FunctionSpec { name: name.clone(), description, parameters: t.schema },
                };
                // An ambiguous alias must not inherit a different tool's approval.
                candidates.entry(name).and_modify(|v| *v = None).or_insert(Some((route, spec)));
            }
        }
        for (route, spec) in candidates.into_values().flatten() {
            self.local.insert(spec.function.name.clone(), route);
            self.specs.push(spec);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn inventory_excludes_denied_unknown_and_revoked_routes() {
        use crate::policy::{Decision, Policy};
        use serde_json::json;
        let mut turn = McpTurn {
            access: unum_proto::mcp::McpAccess::Use,
            local: Default::default(),
            routes: Default::default(),
            specs: vec![],
            read_only: Default::default(),
        };
        let mut p = Policy::default();
        p.rules.insert("*".into(), Decision::Deny);
        for tool in ["read", "write"] {
            let route = Route {
                env: "pc".into(),
                server: "s".into(),
                tool: tool.into(),
                generation: uuid::Uuid::new_v4(),
            };
            if tool == "read" {
                crate::policy::apply_agent(&mut p, &[(route.key(), Decision::Auto)].into());
            }
            turn.local.insert(route.name(), route);
        }
        let mut envs: Vec<unum_proto::hub::EnvInfo> = serde_json::from_value(json!([{
            "name":"pc", "display_name":"pc", "description":"", "enabled":true, "state":"connected",
            "mcp_tools":{"s":["read","write"],"other":["unknown"]},
            "mcp_servers":[
                {"name":"s","transport":"stdio","state":"ready","tools":2,"tool_names":["write"]},
                {"name":"hidden","transport":"stdio","state":"off","tools":1,"tool_names":["secret"]}
            ]
        }]))
        .unwrap();
        turn.filter_inventory(&mut envs, &p, &p);
        assert_eq!(envs[0].mcp_tools["s"], ["read"]);
        assert_eq!(envs[0].mcp_tools.len(), 1);
        assert_eq!((envs[0].mcp_servers.len(), envs[0].mcp_servers[0].tools), (1, 1));
        assert!(envs[0].mcp_servers[0].tool_names.is_none());
        let mut current = p.clone();
        crate::policy::apply_agent(
            &mut current,
            &std::collections::BTreeMap::from([("envmcp__*".into(), Decision::Deny)]),
        );
        turn.filter_inventory(&mut envs, &p, &current);
        assert!(envs[0].mcp_tools.is_empty() && envs[0].mcp_servers.is_empty());
    }

    #[test]
    fn names_are_bounded_and_environment_specific() {
        let mut r = Route {
            env: "desktop".into(),
            server: "excel".into(),
            tool: "read".into(),
            generation: uuid::Uuid::new_v4(),
        };
        assert_eq!(r.name(), "envmcp__desktop__excel__read");
        r.tool = "셀".repeat(100);
        let name = r.name();
        assert!(name.is_ascii() && name.len() <= 64);
        let old_key = r.key();
        r.generation = uuid::Uuid::new_v4();
        assert_ne!(old_key, r.key());
        assert_eq!(name, r.name());
        r.env = "laptop".into();
        assert_ne!(name, r.name());
    }
}
