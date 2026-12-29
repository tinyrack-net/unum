//! Local MCP servers. Pairing an environment grants the server full shell access,
//! so paired clients may also read and replace these launch settings (see `config`).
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
use std::sync::Arc;
use std::{
    collections::BTreeMap,
    process::Stdio,
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};
use tokio::{process::Command, sync::Mutex, time::timeout};
use unum_proto::envd::{LocalTool, OpResult, OpValue};
use uuid::Uuid;

#[cfg(windows)]
#[path = "mcp_windows.rs"]
mod windows;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Server {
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

pub(crate) const MAX_SERVERS: usize = 64;
pub(crate) const MAX_TOOLS: usize = 2048;
pub(crate) const MAX_CATALOG_BYTES: usize = 4 << 20;
const DISCOVERY: Duration = Duration::from_secs(15);

pub(crate) fn enabled(raw: &Value) -> bool {
    raw.get("enabled") != Some(&Value::Bool(false))
}

/// Check one `mcpServers` entry without starting it.
pub(crate) fn parse(name: &str, raw: &Value, wsl: Option<Uuid>) -> Result<Server> {
    ensure!(
        !name.trim().is_empty() && name.len() <= 128 && !name.contains(char::is_control),
        "Invalid server name"
    );
    let server: Server =
        serde_json::from_value(raw.clone()).map_err(|e| anyhow::anyhow!("Invalid settings: {e}"))?;
    match &server.url {
        Some(_) => ensure!(wsl.is_none(), "WSL supports commands only, not URLs"),
        None => ensure!(server.command.as_deref().is_some_and(|c| !c.trim().is_empty()), "Missing command"),
    }
    ensure!(!server.env.keys().any(|k| !variable(k)), "Invalid MCP environment variable");
    for value in server.env.values() {
        reference(value)?;
    }
    Ok(server)
}

pub(crate) fn transport(raw: &Value) -> &'static str {
    if raw.get("url").is_some() { "http" } else { "stdio" }
}

/// A plain sentence for the settings screen. Never include environment values.
fn explain(e: &anyhow::Error) -> String {
    if e.is::<tokio::time::error::Elapsed>() {
        return "No response within 15 seconds".into();
    }
    if let Some(io) = e.downcast_ref::<std::io::Error>() {
        return match io.kind() {
            std::io::ErrorKind::NotFound => "Command or folder not found".into(),
            std::io::ErrorKind::PermissionDenied => "Permission denied".into(),
            _ => format!("{io}"),
        };
    }
    let text = format!("{e:#}");
    text.chars().take(500).collect()
}

/// Start a server and list its tools.
pub(crate) async fn probe(
    name: &str,
    server: &Server,
    wsl: Option<Uuid>,
) -> Result<(Client, Vec<LocalTool>), String> {
    timeout(DISCOVERY, async {
        let client = server.connect(wsl).await?;
        let tools = discover(&client, name).await?;
        anyhow::Ok((client, tools))
    })
    .await
    .map_err(|e| explain(&e.into()))?
    .map_err(|e| explain(&e))
}

#[cfg(all(test, unix))]
#[path = "mcp_tests.rs"]
pub(crate) mod tests;

// An unsolicited change cannot silently replace a tool approved for a previous schema.
// Drop the session and compare the full server catalog before the next invocation.
#[derive(Default)]
pub(crate) struct Handler {
    stale: AtomicBool,
}
impl rmcp::ClientHandler for Handler {
    async fn on_tool_list_changed(&self, _: rmcp::service::NotificationContext<RoleClient>) {
        self.stale.store(true, Ordering::Release);
    }
}
pub(crate) type Client = RunningService<RoleClient, Handler>;
pub(crate) struct Entry {
    config: Server,
    pub(crate) client: Mutex<Option<Client>>,
}

pub(crate) async fn stop(mut client: Client) {
    let _ = client.close_with_timeout(Duration::from_secs(2)).await;
}

impl Entry {
    pub(crate) fn new(config: Server, client: Option<Client>) -> Arc<Self> {
        Arc::new(Self { config, client: Mutex::new(client) })
    }
    pub(crate) async fn close(&self) {
        if let Some(client) = self.client.lock().await.take() {
            stop(client).await;
        }
    }
}

#[derive(Default)]
pub struct Manager {
    pub(crate) entries: BTreeMap<String, Arc<Entry>>,
    pub tools: Vec<LocalTool>,
    pub failed: usize,
    /// Discovery errors by server name.
    pub errors: BTreeMap<String, String>,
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
pub(crate) fn reference(value: &str) -> Result<Option<&str>> {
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
            #[cfg(windows)]
            let program = windows::program(program);
            let mut cmd = Command::new(program);
            if let Some(cwd) = &self.cwd {
                #[cfg(windows)]
                let cwd = windows::folder(cwd).await?;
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
        let spawned = TokioChildProcess::builder(cmd)
            .process_tree_cleanup(true)
            .stderr(Stdio::null())
            .max_line_length(4 << 20)
            .spawn();
        #[cfg(windows)]
        let spawned = spawned
            .map_err(|e| if wsl.is_none() { windows::launch_error(program, e.into()) } else { e.into() });
        let (transport, _) = spawned?;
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
    /// Servers with cached tools start on first use. The others are discovered now.
    pub(crate) async fn build(
        servers: BTreeMap<String, Value>,
        wsl: Option<Uuid>,
        cached: impl Fn(&str, &Value) -> Option<Result<Vec<LocalTool>, String>>,
    ) -> Result<Self> {
        ensure!(servers.len() <= MAX_SERVERS, "Too many MCP servers");
        let mut manager = Self { wsl, ..Default::default() };
        let mut jobs = stream::iter(servers.into_iter().filter(|(_, s)| enabled(s)))
            .map(|(name, raw)| {
                let cache = cached(&name, &raw);
                async move {
                    let config = match parse(&name, &raw, wsl) {
                        Ok(config) => config,
                        Err(e) => return (name, Err(explain(&e))),
                    };
                    let found = match cache {
                        Some(Ok(tools)) => Ok((None, tools)),
                        Some(Err(e)) => Err(e),
                        None => probe(&name, &config, wsl).await.map(|(c, t)| (Some(c), t)),
                    };
                    (name, found.map(|(client, tools)| (Entry::new(config, client), tools)))
                }
            })
            .buffered(4);
        let mut bytes = 2;
        while let Some((name, result)) = jobs.next().await {
            let error = match result {
                Ok((entry, tools)) => {
                    let size = serde_json::to_vec(&tools)?.len();
                    if manager.tools.len() + tools.len() <= MAX_TOOLS && bytes + size <= MAX_CATALOG_BYTES {
                        bytes += size;
                        manager.tools.extend(tools);
                        manager.entries.insert(name, entry);
                        continue;
                    }
                    entry.close().await;
                    "Too many tools in total".to_owned()
                }
                Err(e) => e,
            };
            manager.failed += 1;
            manager.errors.insert(name, error);
            tracing::warn!("Skipping an unavailable or invalid local MCP server");
        }
        Ok(manager)
    }

    pub async fn disconnect(&self) {
        futures::future::join_all(self.entries.values().map(|entry| entry.close())).await;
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
