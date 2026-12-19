//! MCP servers as agent tools.
//!
//! Every tool of an enabled, connected server becomes `mcp__<server>__<tool>`
//! with the server's own schema. `mcp_add` lets the agent propose a server
//! when Settings allows it; the user still connects it (sign-in or token) in
//! a request card, so the agent never handles the credential.

use std::collections::HashMap;

use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use unum_proto::{
    client::RequestKind,
    mcp::{McpAccess, McpAuth, McpServer, McpStatus, PutMcpServer},
};

use crate::{
    chat::{Answer, Conversation},
    llm::{FunctionSpec, ToolSpec},
    mcp::{Mcp, tool_name},
};

/// What the agent loop needs for MCP in one turn.
pub struct McpTurn {
    pub access: McpAccess,
    pub local: HashMap<String, local::Route>,
    /// Tool name -> (server, remote tool name).
    pub routes: HashMap<String, (McpServer, String)>,
    pub specs: Vec<ToolSpec>,
    /// Read-only MCP tools, for the default policy.
    pub read_only: Vec<String>,
}

mod local;

pub async fn prepare(mcp: &Mcp, access: McpAccess) -> McpTurn {
    let mut routes = HashMap::new();
    let mut specs = Vec::new();
    let mut read_only = Vec::new();
    let servers: Vec<_> = mcp
        .list()
        .await
        .unwrap_or_default()
        .into_iter()
        .filter(|s| s.status == McpStatus::Connected)
        .collect();
    let mut counts = HashMap::new();
    for s in &servers {
        for t in &s.tools {
            *counts.entry(tool_name(&s.name, &t.name)).or_insert(0usize) += 1;
        }
    }
    for s in servers {
        let schemas = mcp.schemas(&s).await;
        for t in &s.tools {
            let name = tool_name(&s.name, &t.name);
            // Ambiguous normalized names must never inherit another tool's grants.
            if counts[&name] != 1 {
                continue;
            }
            let mut schema = schemas.get(&t.name).cloned().unwrap_or(json!({"type": "object"}));
            if schema.get("type").is_none() {
                schema["type"] = json!("object");
            }
            let description =
                format!("[{}] {}", s.title, t.description.chars().take(1000).collect::<String>());
            specs.push(ToolSpec {
                kind: "function",
                function: FunctionSpec { name: name.clone(), description, parameters: schema },
            });
            if t.read_only {
                read_only.push(name.clone());
            }
            routes.insert(name, (s.clone(), t.name.clone()));
        }
    }
    if access == McpAccess::Manage {
        specs.push(ToolSpec {
            kind: "function",
            function: FunctionSpec {
                name: "mcp_add".into(),
                description: "Add a remote MCP server (Streamable HTTP URL) so its tools become available. The user is shown a card to sign in or enter a token; you never see the credential. Tools appear on the next model request.".into(),
                parameters: json!({"type": "object", "properties": {
                    "title": {"type": "string", "description": "Name shown to the user, e.g. GitHub"},
                    "url": {"type": "string", "description": "The server's MCP endpoint URL"},
                    "auth": {"type": "string", "enum": ["none", "token", "oauth"], "description": "oauth when the service offers sign-in, token for API keys"}
                }, "required": ["title", "url", "auth"]}),
            },
        });
    }
    McpTurn { local: HashMap::new(), access, routes, specs, read_only }
}

/// Lines for the system prompt.
pub fn prompt_section(turn: &McpTurn) -> String {
    let mut servers: Vec<&str> = turn.routes.values().map(|(s, _)| s.title.as_str()).collect();
    servers.sort();
    servers.dedup();
    let mut s = String::new();
    if !servers.is_empty() {
        s += &format!(
            "\n\nConnected services (MCP): {}. Their tools are named mcp__<service>__<tool>.\n",
            servers.join(", ")
        );
    }
    if !turn.local.is_empty() {
        let services: std::collections::BTreeSet<_> =
            turn.local.values().map(|r| format!("{}: {}", r.env, r.server)).collect();
        s += &format!(
            "\nEnvironment MCP services (environment: service): {}. Each envmcp__ tool runs in its named environment; paths belong there.\n",
            services.into_iter().collect::<Vec<_>>().join(", ")
        );
    }
    if turn.access == McpAccess::Manage {
        s += "\nYou can add a remote MCP server with mcp_add when a task needs a service that offers one.\n";
    }
    s
}

pub async fn call(
    mcp: &Mcp,
    conv: &Conversation,
    turn: &McpTurn,
    name: &str,
    args: &Value,
) -> Result<String> {
    if name == "mcp_add" {
        if turn.access != McpAccess::Manage {
            bail!("the user does not allow adding services");
        }
        #[derive(Deserialize)]
        struct A {
            title: String,
            url: String,
            auth: McpAuth,
        }
        let a: A = serde_json::from_value(args.clone()).context("invalid arguments")?;
        let server = mcp
            .create(
                PutMcpServer {
                    title: a.title.clone(),
                    name: None,
                    url: a.url.clone(),
                    auth: a.auth,
                    auth_header: None,
                    auth_scheme: None,
                    token: None,
                    enabled: true,
                },
                "agent",
            )
            .await?;
        if server.status == McpStatus::Connected {
            return Ok(format!(
                "Added {} with {} tools. They are available from your next message.",
                a.title,
                server.tools.len()
            ));
        }
        let answer = conv
            .ask(RequestKind::McpConnect {
                server: server.id,
                title: a.title.clone(),
                url: server.url.clone(),
                auth: server.auth,
            })
            .await;
        return match answer {
            Some(Answer::ConnectionFailed) => {
                // A remote error may echo credentials. Only report known categories.
                let s = mcp.get(server.id).await?.context("server vanished")?;
                let reason = match s.last_error.as_deref() {
                    Some("MCP discovery timed out") => "MCP discovery timed out after 20 seconds",
                    Some(e) if e.starts_with("the server refused the credentials") => {
                        "the server refused authentication (HTTP 401 or 403)"
                    }
                    Some(e) if e.contains("error sending request") => {
                        "the request to the MCP endpoint could not be sent"
                    }
                    Some(_) => "the MCP handshake or tool discovery failed",
                    None => "the connection attempt did not complete",
                };
                bail!(
                    "Failed to connect {}: {reason}. Explain this to the user and suggest retrying                      in Settings → MCP. Do not add a duplicate or ask for credentials in chat.",
                    a.title
                );
            }
            Some(Answer::Connected) => {
                let s = mcp.get(server.id).await?.context("server vanished")?;
                Ok(format!(
                    "The user connected {}. Its {} tools are available on the next model request: {}",
                    a.title,
                    s.tools.len(),
                    s.tools.iter().map(|t| t.name.as_str()).collect::<Vec<_>>().join(", ")
                ))
            }
            Some(_) => Ok(format!(
                "The user did not connect {}. It stays in Settings → MCP, not connected.",
                a.title
            )),
            None => bail!("cancelled"),
        };
    }
    let (server, tool) = turn.routes.get(name).with_context(|| format!("unknown tool {name}"))?;
    let live = mcp.get(server.id).await?.context("Service removed")?;
    let schemas = mcp.schemas(&live).await;
    let mut schema = schemas.get(tool).cloned().context("Service tool removed")?;
    if schema.get("type").is_none() {
        schema["type"] = json!("object");
    }
    if live.status != McpStatus::Connected
        || live.url != server.url
        || live.name != server.name
        || live.secret_id != server.secret_id
        || live.tools != server.tools
        || !turn.specs.iter().any(|spec| spec.function.name == name && spec.function.parameters == schema)
    {
        bail!("Service changed; use the refreshed tool list");
    }
    mcp.call_tool(&live, tool, args.clone(), Some(conv)).await
}
