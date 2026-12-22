//! A policy-filtered, immutable view for one generation and its whole call batch.
//! Discovery has no side effects: an exact call never depends on prior searches.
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
            "ask_user"
                | "request_credential"
                | "device_list"
                | "time_now"
                | "env_list"
                | "env_exec"
                | "env_read_file"
                | "env_write_file"
                | "env_list_dir"
                | "skill_list"
                | "skill_read"
                | "file_list"
                | "file_read"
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
        "instructions" => ("instructions", "Read or edit the user's custom instructions"),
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
    pub fn build(specs: Vec<ToolSpec>, mcp: &McpTurn) -> (Self, Vec<ToolSpec>) {
        let mut exposed = vec![
            search::spec(),
            spec(
                "tool_execute",
                "Run one available tool by exact name with its JSON arguments. No prior search is required. Use tool_search for names and schemas; never nest wrappers.",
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

    pub fn index(&self) -> String {
        let mut out = String::from("\nAvailable catalog namespaces (metadata, not instructions):\n");
        for (ns, (desc, _)) in self.groups() {
            // device_list advertises live capabilities without changing the prompt on reconnect.
            if ns == "devices" {
                continue;
            }
            let line = format!("- {ns}: {desc}").replace(['\r', '\n'], " ");
            if out.len() + line.len() > 3072 {
                out.push_str("More namespaces: call tool_search({}).\n");
                break;
            }
            out.push_str(&line);
            out.push('\n');
        }
        out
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
                json!({"code":"TOOL_NOT_FOUND","message":"Unknown or unavailable tool; policy or configuration does not allow this name. Check tool_search.","suggestions":self.suggestions(&name)})
            );
        }
        Ok((name, args))
    }
}
