//! Local-only launch settings. The hub can invoke advertised tools, never supply a command.
use anyhow::{Context, Result, bail, ensure};
use futures::{StreamExt, stream};
use rmcp::{
    RoleClient, ServiceExt,
    model::CallToolRequestParams,
    service::RunningService,
    transport::{StreamableHttpClientTransport, TokioChildProcess},
};
use serde::Deserialize;
use serde_json::Value;
use std::{
    collections::BTreeMap,
    process::Stdio,
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};
use tokio::{process::Command, sync::Mutex, time::timeout};
use unum_proto::envd::{LocalTool, OpResult, OpValue};
use uuid::Uuid;

#[derive(Deserialize)]
struct Config {
    #[serde(rename = "mcpServers")]
    servers: BTreeMap<String, Value>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Server {
    #[serde(rename = "type")]
    transport: Option<String>,
    command: Option<String>,
    #[serde(default)]
    args: Vec<String>,
    cwd: Option<String>,
    #[serde(default)]
    env: BTreeMap<String, String>,
    url: Option<String>,
    #[serde(rename = "enabled")]
    _enabled: Option<bool>,
}

#[cfg(all(test, unix))]
#[path = "mcp_tests.rs"]
mod tests;

// An unsolicited change cannot silently replace a tool approved for a previous schema.
// Drop the session and compare the full server catalog before the next invocation.
#[derive(Default)]
struct Handler {
    stale: AtomicBool,
}
impl rmcp::ClientHandler for Handler {
    async fn on_tool_list_changed(&self, _: rmcp::service::NotificationContext<RoleClient>) {
        self.stale.store(true, Ordering::Release);
    }
}
type Client = RunningService<RoleClient, Handler>;
struct Entry {
    config: Server,
    client: Mutex<Option<Client>>,
}

#[derive(Default)]
pub struct Manager {
    entries: BTreeMap<String, Entry>,
    pub tools: Vec<LocalTool>,
    pub failed: usize,
    wsl: Option<Uuid>,
}

// Only whole values in env may be references. Never evaluate command arguments.
fn variable(name: &str) -> bool {
    !name.to_ascii_uppercase().starts_with("ENVD_")
        && !name.is_empty()
        && name
            .bytes()
            .enumerate()
            .all(|(i, b)| b == b'_' || b.is_ascii_alphabetic() || (i > 0 && b.is_ascii_digit()))
}
fn reference(value: &str) -> Result<Option<&str>> {
    let Some(rest) = value.strip_prefix("${env:") else { return Ok(None) };
    Ok(Some(rest.strip_suffix('}').filter(|n| variable(n)).context("Invalid environment reference")?))
}

impl Server {
    async fn connect(&self, wsl: Option<Uuid>) -> Result<Client> {
        if let Some(url) = &self.url {
            ensure!(
                wsl.is_none()
                    && self.command.is_none()
                    && self.env.is_empty()
                    && self.args.is_empty()
                    && self.cwd.is_none()
                    && matches!(self.transport.as_deref(), None | Some("http" | "streamable-http")),
                "Expected native HTTP MCP"
            );
            return Ok(Handler::default()
                .serve(StreamableHttpClientTransport::from_uri(url.clone()))
                .await?);
        }
        ensure!(matches!(self.transport.as_deref(), None | Some("stdio")), "Unsupported MCP transport");
        let program = self.command.as_ref().context("Missing command")?;
        ensure!(!self.env.keys().any(|k| !variable(k)), "Invalid MCP environment variable");
        let mut cmd = if let Some(id) = wsl {
            let mut cmd = crate::wsl::Distribution(id).command();
            cmd.args([
                "-c",
                r#"cd "$1" || exit 1; shift
while [ "$1" != -- ]; do
    value=$(printenv "$2" && printf .) || exit 1
    value=${value%??}
    export "$1=$value" || exit 1
    case "$2" in UNUM_MCP_LITERAL_*) unset "$2";; esac
    shift 2
done
shift
exec "$@""#,
                "mcp",
                self.cwd.as_deref().unwrap_or("."),
            ]);
            // WSLENV transfers literals without putting values on the wsl.exe command line.
            let mut pass = Vec::new();
            for (i, (key, value)) in self.env.iter().enumerate() {
                cmd.arg(key);
                if let Some(source) = reference(value)? {
                    cmd.arg(source);
                } else {
                    let alias = format!("UNUM_MCP_LITERAL_{i}");
                    cmd.env(&alias, value).arg(&alias);
                    pass.push(alias);
                }
            }
            cmd.env("WSLENV", pass.join(":")).arg("--").arg(program);
            cmd
        } else {
            let mut cmd = Command::new(program);
            if let Some(cwd) = &self.cwd {
                cmd.current_dir(cwd);
            }
            for (key, value) in &self.env {
                if let Some(source) = reference(value)? {
                    cmd.env(key, std::env::var_os(source).context("Environment variable unavailable")?);
                } else {
                    cmd.env(key, value);
                }
            }
            cmd
        };
        for (name, _) in std::env::vars_os() {
            if name.to_string_lossy().to_ascii_uppercase().starts_with("ENVD_") {
                cmd.env_remove(name);
            }
        }
        cmd.args(&self.args).kill_on_drop(true);
        let (transport, _) = TokioChildProcess::builder(cmd)
            .process_tree_cleanup(true)
            .stderr(Stdio::null())
            .max_line_length(4 << 20)
            .spawn()?;
        Ok(Handler::default().serve(transport).await?)
    }
}

async fn discover(client: &Client, server: &str) -> Result<Vec<LocalTool>> {
    let mut tools = Vec::new();
    for t in client.list_all_tools_with_max_pages(32).await?.items {
        ensure!(
            !t.name.is_empty()
                && !t.name.contains(char::is_control)
                && tools.len() < 512
                && !tools.iter().any(|x: &LocalTool| x.name == t.name),
            "Invalid tool list"
        );
        tools.push(LocalTool {
            server: server.to_owned(),
            name: t.name.into_owned(),
            description: t.description.unwrap_or_default().into_owned(),
            schema: Value::Object((*t.input_schema).clone()),
        });
    }
    Ok(tools)
}

impl Manager {
    pub async fn load(json: &str, wsl: Option<Uuid>, cache: Option<Vec<LocalTool>>) -> Result<Self> {
        let config: Config =
            serde_json::from_str(json).map_err(|_| anyhow::anyhow!("Invalid local MCP configuration"))?;
        ensure!(config.servers.len() <= 64, "Too many MCP servers");
        let mut manager = Self { wsl, ..Default::default() };
        let cache = cache.as_deref();
        let mut jobs = stream::iter(config.servers)
            .filter(|(_, s)| std::future::ready(s.get("enabled") != Some(&Value::Bool(false))))
            .map(|(name, raw)| async move {
                let config: Server = serde_json::from_value(raw)?;
                ensure!(
                    !name.trim().is_empty() && name.len() <= 128 && !name.contains(char::is_control),
                    "Invalid server name"
                );
                let (client, tools) = if let Some(cache) = cache {
                    (None, cache.iter().filter(|t| t.server == name).cloned().collect())
                } else {
                    timeout(Duration::from_secs(15), async {
                        let client = config.connect(wsl).await?;
                        let tools = discover(&client, &name).await?;
                        anyhow::Ok((Some(client), tools))
                    })
                    .await??
                };
                anyhow::Ok((name, Entry { config, client: Mutex::new(client) }, tools))
            })
            .buffered(4);
        let mut bytes = 2;
        while let Some(result) = jobs.next().await {
            if let Ok((name, entry, tools)) = result {
                let size = serde_json::to_vec(&tools)?.len();
                if manager.tools.len() + tools.len() <= 2048 && bytes + size <= 4 << 20 {
                    bytes += size;
                    manager.tools.extend(tools);
                    manager.entries.insert(name, entry);
                    continue;
                }
            }
            manager.failed += 1;
            tracing::warn!("Skipping an unavailable or invalid local MCP server");
        }
        Ok(manager)
    }

    pub async fn disconnect(&self) {
        futures::future::join_all(self.entries.values().map(|entry| async {
            if let Some(mut client) = entry.client.lock().await.take() {
                let _ = client.close_with_timeout(Duration::from_secs(2)).await;
            }
        }))
        .await;
    }

    async fn invoke(&self, server: &str, tool: &str, args: Value) -> Result<Value> {
        let entry = self.entries.get(server).context("Unknown MCP server")?;
        ensure!(self.tools.iter().any(|t| t.server == server && t.name == tool), "Unknown MCP tool");
        let Value::Object(arguments) = args else { bail!("Expected an object") };
        let mut guard = entry.client.lock().await;
        // A cancelled or timed-out operation drops the session. Never replay a call.
        let client = match guard.take() {
            Some(c) if !c.is_closed() && !c.service().stale.load(Ordering::Acquire) => c,
            _ => {
                let c = entry.config.connect(self.wsl).await?;
                let live = discover(&c, server).await?;
                let mut expected = self.tools.iter().filter(|t| t.server == server);
                ensure!(
                    live.len() == expected.clone().count() && expected.all(|spec| live.contains(spec)),
                    "MCP tools changed"
                );
                c
            }
        };
        ensure!(!client.service().stale.load(Ordering::Acquire), "MCP tools changed");
        let result =
            client.call_tool(CallToolRequestParams::new(tool.to_owned()).with_arguments(arguments)).await?;
        *guard = Some(client);
        let value = serde_json::to_value(result)?;
        ensure!(serde_json::to_vec(&value)?.len() <= 4 << 20, "MCP response too large");
        Ok(value)
    }

    pub async fn call(&self, server: &str, tool: &str, args: Value) -> OpResult {
        match timeout(Duration::from_secs(60), self.invoke(server, tool, args)).await {
            Ok(Ok(result)) => OpResult::Ok {value: OpValue::McpResult {result}},
            _ => OpResult::Err {message:"Local MCP failed or timed out; check the connection and refresh its tools before retrying".into()},
        }
    }
}
