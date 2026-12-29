//! A policy-filtered, immutable view for one generation and its whole call batch.
//! Discovery has no side effects: an exact call never depends on prior searches.
use crate::policy::{self, Decision, Policy};
use crate::{agent::spec, llm::ToolSpec, mcp_tools::McpTurn};
use anyhow::{Result, bail, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::BTreeMap;

mod search;
#[cfg(test)]
mod tests;

#[derive(Clone)]
pub struct Catalog {
    entries: BTreeMap<String, Entry>,
}
#[derive(Clone)]
struct Entry {
    spec: ToolSpec,
    namespace: String,
    summary: String,
}

fn direct(name: &str) -> bool {
    crate::subagents::is_tool(name)
        || matches!(
            name,
            "goal_create"
                | "goal_update"
                | "goal_get"
                | "goal_control"
                | "ask_user"
                | "request_credential"
                | "device_list"
                | "time_now"
                | "env_list"
                | "env_exec"
                | "skill_list"
                | "skill_read"
                | "file_list"
                | "file_search"
                | "file_read"
                | "file_write"
                | "file_edit"
                | "file_preview"
                | "file_send"
        )
}

fn classify(name: &str, mcp: &McpTurn) -> (String, String) {
    if let Some(route) = mcp.local.get(name) {
        return (
            format!("envmcp.{}.{}", route.env, route.server),
            format!("{} (runs on {}; paths belong there)", route.server, route.env),
        );
    }
    if let Some((server, _)) = mcp.routes.get(name) {
        return (format!("mcp.{}", server.name), server.title.clone());
    }
    if let Some((capsule, _)) = name.strip_prefix("capsule__").and_then(|s| s.split_once("__")) {
        return (format!("capsule.{capsule}"), format!("Saved capsule {capsule}"));
    }
    let group = name.split('_').next().unwrap_or(name);
    let (ns, desc) = match group {
        "capsule" => ("capsule", "Build and test capsules with optional interactive views and agent tools"),
        "runtime" | "dry" | "fetch" => ("runtime", "Run or test programs; inspect available operations"),
        "schedule" => ("scheduler", "Scheduled tasks, reminders and recurring jobs"),
        "notes" => ("notes", "Persistent notes"),
        "agent" | "instructions" => ("agents", "Read agent settings; edit global or per-agent instructions"),
        "chats" => ("chats", "Search and read past conversations"),
        "skill" => ("skills", "Inspect or manage skills"),
        "browser" => ("browser", "Browse websites and interact with pages"),
        "device" => ("devices", "Capabilities offered by online devices"),
        "file" => ("files", "Chat file transfer"),
        "env" => ("environment", "Execution environments"),
        "mcp" => ("mcp", "Connect a remote MCP service"),
        _ => (group, "Built-in"),
    };
    (ns.into(), desc.into())
}

impl Catalog {
    pub(crate) fn compose_runtime(&mut self, caps: &crate::composition::Capabilities) {
        for key in ["runtime_run", "dry_run", "fetch"] {
            if let Some(entry) = self.entries.get_mut(key) {
                crate::runtime::compose_specs(std::slice::from_mut(&mut entry.spec), caps);
            }
        }
    }

    pub(crate) fn filtered(&self, allow: impl Fn(&str) -> bool) -> Self {
        Self {
            entries: self
                .entries
                .iter()
                .filter(|(key, _)| allow(key))
                .map(|(key, value)| (key.clone(), value.clone()))
                .collect(),
        }
    }

    #[cfg(test)]
    pub(crate) fn for_agent(mut specs: Vec<ToolSpec>, mcp: &McpTurn, p: &Policy) -> (Self, Vec<ToolSpec>) {
        Self::authorize_specs(&mut specs, mcp, p);
        Self::route(specs, mcp, p)
    }

    pub(crate) fn authorize_specs(specs: &mut Vec<ToolSpec>, mcp: &McpTurn, p: &Policy) {
        specs.retain(|s| {
            let name = s.function.name.as_str();
            if let Some(visible) = policy::catalog::capsule_visible(p, name) {
                return visible;
            }
            let key = crate::agent::service_key(mcp, name);
            policy::decide(p, name, key.as_deref(), crate::agent::is_read(mcp, name), &Value::Null)
                != Decision::Deny
        });
    }

    pub(crate) fn route(specs: Vec<ToolSpec>, mcp: &McpTurn, p: &Policy) -> (Self, Vec<ToolSpec>) {
        // A wildcard does not itself disable discovery. Only advertise the
        // wrappers if at least one permitted target needs catalog routing.
        let (catalog, mut exposed) = Self::build(specs, mcp);
        exposed.retain(|s| {
            let name = s.function.name.as_str();
            !matches!(name, "tool_execute" | "tool_search")
                || !catalog.entries.is_empty() && policy::rule(p, name) != Some(Decision::Deny)
        });
        (catalog, exposed)
    }

    pub fn build(specs: Vec<ToolSpec>, mcp: &McpTurn) -> (Self, Vec<ToolSpec>) {
        let mut exposed = vec![
            search::spec(),
            spec(
                "tool_execute",
                "Use a match's exact name and JSON arguments. Do not prefix the namespace. No prior search is required; never nest wrappers.",
                json!({"type":"object","properties":{"name":{"type":"string"},"arguments":{"type":"object"}},"required":["name","arguments"],"additionalProperties":false}),
            ),
        ];
        let mut entries = BTreeMap::new();
        for spec in specs {
            let name = &spec.function.name;
            if direct(name) {
                exposed.push(spec);
                continue;
            }
            let (namespace, summary) = classify(name, mcp);
            entries.insert(name.clone(), Entry { spec, namespace, summary });
        }
        exposed.sort_by(|a, b| a.function.name.cmp(&b.function.name));
        (Self { entries }, exposed)
    }

    /// Capsules have no model-visible direct specs. Include matching built-ins
    /// in their discovery surface, alongside the normally routed tools.
    pub(crate) fn for_capsule(
        &self,
        direct: &[ToolSpec],
        mcp: &McpTurn,
        allow: impl Fn(&str) -> bool,
    ) -> Self {
        let mut catalog = self.filtered(&allow);
        for spec in direct.iter().filter(|s| allow(&s.function.name)) {
            let name = &spec.function.name;
            let (namespace, summary) = classify(name, mcp);
            catalog.entries.insert(name.clone(), Entry { spec: spec.clone(), namespace, summary });
        }
        catalog
    }

    fn groups(&self) -> BTreeMap<&str, (&str, usize)> {
        let mut groups = BTreeMap::new();
        for e in self.entries.values() {
            groups.entry(e.namespace.as_str()).or_insert((e.summary.as_str(), 0)).1 += 1;
        }
        groups
    }

    pub fn contains(&self, name: &str) -> bool {
        self.entries.contains_key(name)
    }

    pub(crate) fn specs(&self) -> impl Iterator<Item = &ToolSpec> {
        self.entries.values().map(|e| &e.spec)
    }
    pub fn names(&self) -> impl Iterator<Item = &str> {
        self.entries.keys().map(String::as_str)
    }

    /// Resolve before transcript, approval, grant, cancellation and worker handling.
    /// The original provider message and call id are never rewritten.
    pub fn resolve(&self, exposed: &[ToolSpec], name: &str, raw: &str) -> Result<(String, Value)> {
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Execute {
            name: String,
            arguments: Value,
        }
        let args: Value = serde_json::from_str(raw)
            .map_err(|_| anyhow::anyhow!("INVALID_ARGUMENTS: expected JSON object"))?;
        let (name, args) = if name == "tool_execute" {
            ensure!(
                exposed.iter().any(|s| s.function.name == name),
                "TOOL_NOT_FOUND: tool_execute unavailable"
            );
            let call: Execute = serde_json::from_value(args).map_err(|_| {
                anyhow::anyhow!("INVALID_ARGUMENTS: expected {{name:string,arguments:object}}")
            })?;
            ensure!(
                !matches!(call.name.as_str(), "tool_execute" | "tool_search"),
                "INVALID_ARGUMENTS: do not nest tool wrappers"
            );
            (call.name, call.arguments)
        } else {
            (name.to_owned(), args)
        };
        ensure!(args.is_object(), "INVALID_ARGUMENTS: expected an object");
        if let Some(e) = self.entries.get(&name) {
            let schema = &e.spec.function.parameters;
            let validator = jsonschema::validator_for(schema)
                .map_err(|_| anyhow::anyhow!("INVALID_SCHEMA: inspect the current tool with tool_search"))?;
            if let Err(error) = validator.validate(&args) {
                bail!(
                    "{}",
                    json!({"code":"INVALID_ARGUMENTS","name":name,"path":error.instance_path().to_string(),"constraint":error.schema_path().to_string(),"recovery":"Correct arguments using the schema; the tool did not run.","input_schema":search::bounded_schema(schema)})
                );
            }
        } else if !exposed.iter().any(|s| s.function.name == name) {
            bail!(
                "{}",
                json!({"code":"TOOL_NOT_FOUND","message":"Unknown or unavailable tool; policy or configuration does not allow this name.","suggestions":self.suggestions(&name)})
            );
        }
        Ok((name, args))
    }
}
