//! Remote MCP servers over Streamable HTTP.
//!
//! * Modern servers (2026-07-28): every request is a self-describing POST with
//!   `_meta` and mirrored headers; no handshake, no session.
//! * Legacy servers (2025-11-25 and earlier): `initialize`, then requests with
//!   `Mcp-Session-Id`. Detected per the spec: a modern request answered with a
//!   4xx that is not a recognized modern error.
//! * Servers that need credentials are always called through the vault's
//!   proxy, so core never holds the token. OAuth discovery (protected resource
//!   metadata, authorization server metadata, client registration) happens
//!   here; the token exchange and refresh happen in the vault.
//!
//! core only sends HTTP requests to the server; it never runs server code.

use std::{
    collections::{BTreeMap, HashMap},
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, anyhow, bail};
use serde_json::{Value, json};
use sqlx::Row;
use tokio::sync::Mutex;
use unum_proto::{
    mcp::{McpAuth, McpServer, McpStatus, McpTool, PutMcpServer},
    vault::{OAuthStart, ProxyRequest, SecretKind},
};
use uuid::Uuid;

use crate::{Vault, chat::Conversation, db::Db};

pub const MODERN: &str = "2026-07-28";
const LEGACY: &str = "2025-11-25";
const CLIENT_NAME: &str = "Unum";

/// A response from an MCP endpoint, whichever way it was fetched. The body
/// is read lazily: an SSE stream stays open while the server waits for the
/// client to answer one of its requests (legacy servers).
struct HttpReply {
    status: u16,
    headers: BTreeMap<String, String>,
    /// Body bytes already received.
    buffered: Vec<u8>,
    /// The rest of the body, when still streaming.
    rest: Option<reqwest::Response>,
}

impl HttpReply {
    fn is_sse(&self) -> bool {
        self.headers.get("content-type").is_some_and(|c| c.to_lowercase().starts_with("text/event-stream"))
    }

    /// Reads the whole body (non-SSE replies, errors).
    async fn text(&mut self) -> String {
        if let Some(mut r) = self.rest.take() {
            while let Ok(Some(chunk)) = r.chunk().await {
                self.buffered.extend_from_slice(&chunk);
            }
        }
        String::from_utf8_lossy(&self.buffered).into_owned()
    }

    /// Next SSE event's JSON data, or None at the end of the stream.
    /// Lines are taken from the buffer as they complete; an event ends at a
    /// blank line (LF or CRLF).
    async fn next_event(&mut self) -> Result<Option<Value>> {
        let mut data: Vec<String> = Vec::new();
        loop {
            while let Some(nl) = self.buffered.iter().position(|b| *b == b'\n') {
                let raw: Vec<u8> = self.buffered.drain(..=nl).collect();
                let line = String::from_utf8_lossy(&raw);
                let line = line.trim_end_matches(['\r', '\n']);
                if line.is_empty() {
                    if data.is_empty() {
                        continue; // comment-only or keep-alive event
                    }
                    return Ok(serde_json::from_str(&data.join("\n")).ok());
                }
                if let Some(d) = line.strip_prefix("data:") {
                    data.push(d.strip_prefix(' ').unwrap_or(d).to_string());
                }
                // `event:`, `id:`, `retry:` and `:comment` lines are ignored.
            }
            let Some(r) = self.rest.as_mut() else {
                // End of stream: a last event without its blank line.
                let left = String::from_utf8_lossy(&std::mem::take(&mut self.buffered)).into_owned();
                if let Some(d) = left.trim_end().strip_prefix("data:") {
                    data.push(d.trim_start().to_string());
                }
                return Ok(if data.is_empty() { None } else { serde_json::from_str(&data.join("\n")).ok() });
            };
            match r.chunk().await.context("the server's event stream broke")? {
                Some(chunk) => self.buffered.extend_from_slice(&chunk),
                None => self.rest = None,
            }
        }
    }
}

type SharedMap<K, V> = Arc<Mutex<HashMap<K, V>>>;
type ServerKey = (Uuid, Uuid); // owner, server
type ToolSchemas = HashMap<String, Value>;
/// Registered OAuth client id and optional secret.
type Client = (String, Option<String>);

#[derive(Clone)]
pub struct Mcp {
    db: Db,
    vault: Vault,
    http: reqwest::Client,
    /// For MCP calls: no overall timeout (a call may wait for the user), only
    /// a connect and read-idle limit.
    stream_http: reqwest::Client,
    /// Legacy session ids by server id.
    sessions: SharedMap<ServerKey, String>,
    discovery: SharedMap<ServerKey, std::time::Instant>,
    schemas: SharedMap<ServerKey, ToolSchemas>,
    /// OAuth state -> server id, scoped to the account that started the flow.
    pending: SharedMap<String, ServerKey>,
    /// OAuth registrations by issuer and redirect URI.
    clients: SharedMap<(Uuid, String, String), Client>,
    /// Public base URL of this server (for OAuth redirects).
    public_url: Arc<std::sync::RwLock<HashMap<Uuid, String>>>,
}

fn now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

/// `mcp__<name>__<tool>`; names keep to what model APIs accept.
pub fn tool_name(server: &str, tool: &str) -> String {
    let clean: String = tool
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '_' || c == '-' { c } else { '_' })
        .collect();
    format!("mcp__{server}__{clean}")
}

/// A server name from a title: lowercase, `_` for anything else.
pub fn slug(title: &str) -> String {
    let mut s: String = title
        .trim()
        .to_lowercase()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '_' })
        .collect();
    while s.contains("__") {
        s = s.replace("__", "_");
    }
    let s = s.trim_matches('_').chars().take(32).collect::<String>();
    if s.is_empty() { "server".into() } else { s }
}

fn validate_url(url: &str) -> Result<reqwest::Url> {
    let u = reqwest::Url::parse(url.trim()).context("the server address is not a URL")?;
    match u.scheme() {
        "https" => {}
        "http" => {} // allowed for local and test servers
        _ => bail!("the server address must start with https://"),
    }
    if u.host_str().is_none() || u.fragment().is_some() {
        bail!("the server address needs a host and no #fragment");
    }
    Ok(u)
}

fn origin(u: &reqwest::Url) -> String {
    u.origin().ascii_serialization()
}

/// Never feed binary blobs or transport metadata directly to the model.
pub(crate) fn render_tool_result(r: &Value) -> Result<String> {
    let mut out = String::new();
    for c in r.get("content").and_then(Value::as_array).into_iter().flatten() {
        match c.get("type").and_then(Value::as_str) {
            Some("text") => out += c.get("text").and_then(Value::as_str).unwrap_or_default(),
            Some(kind) => out += &format!("[{kind} content]"),
            None => {}
        }
        out.push('\n');
    }
    if out.trim().is_empty()
        && let Some(sc) = r.get("structuredContent")
    {
        out = serde_json::to_string_pretty(sc)?;
    }
    if r.get("isError").and_then(Value::as_bool) == Some(true) {
        bail!("{}", out.trim());
    }
    Ok(out.trim_end().to_string())
}

impl Mcp {
    pub fn scoped(&self, owner: Uuid) -> Self {
        Self { db: self.db.scoped(owner), vault: self.vault.scoped(owner), ..self.clone() }
    }

    pub fn new(db: Db, vault: Vault) -> Self {
        Self {
            db,
            vault,
            http: reqwest::Client::builder()
                .timeout(Duration::from_secs(120))
                .redirect(reqwest::redirect::Policy::limited(3))
                .build()
                .expect("http client"),
            stream_http: reqwest::Client::builder()
                .connect_timeout(Duration::from_secs(20))
                .read_timeout(Duration::from_secs(30 * 60))
                .redirect(reqwest::redirect::Policy::limited(3))
                .build()
                .expect("http client"),
            sessions: Arc::default(),
            discovery: Arc::default(),
            schemas: Arc::default(),
            pending: Arc::default(),
            clients: Arc::default(),
            public_url: Arc::default(),
        }
    }

    /// Remembers this server's public URL from an incoming request, for OAuth
    /// redirect URIs.
    pub fn set_public_url(&self, url: &str) {
        let mut cur = self.public_url.write().unwrap();
        cur.insert(self.db.owner, url.trim_end_matches('/').to_string());
    }

    pub fn redirect_uri(&self) -> Result<String> {
        let base = self
            .public_url
            .read()
            .unwrap()
            .get(&self.db.owner)
            .cloned()
            .context("open Unum in a browser once first")?;
        Ok(format!("{base}/oauth/callback"))
    }

    // -----------------------------------------------------------------------
    // Storage

    fn from_row(row: &sqlx::postgres::PgRow) -> Result<McpServer> {
        let auth = match row.get::<String, _>("auth").as_str() {
            "token" => McpAuth::Token,
            "oauth" => McpAuth::Oauth,
            _ => McpAuth::None,
        };
        let enabled = row.get::<i32, _>("enabled") != 0;
        let tools: Vec<McpTool> = row
            .get::<Option<String>, _>("tools")
            .and_then(|t| serde_json::from_str(&t).ok())
            .unwrap_or_default();
        let last_error: Option<String> = row.get("last_error");
        let secret_id: Option<Uuid> = row.get::<Option<String>, _>("secret_id").and_then(|s| s.parse().ok());
        let connection = if auth != McpAuth::None && secret_id.is_none() {
            McpStatus::NeedsAuth
        } else if let Some(e) = &last_error {
            if e.starts_with("auth:") { McpStatus::NeedsAuth } else { McpStatus::Error }
        } else if row.get::<Option<i64>, _>("tools_at").is_some() {
            McpStatus::Connected
        } else {
            McpStatus::Error
        };
        let status = if enabled { connection } else { McpStatus::Disabled };
        Ok(McpServer {
            id: row.get::<String, _>("id").parse()?,
            name: row.get("name"),
            title: row.get("title"),
            url: row.get("url"),
            auth,
            secret_id,
            enabled,
            source: row.get("source"),
            status,
            connection,
            tools,
            last_error: last_error.map(|e| e.trim_start_matches("auth:").trim().to_string()),
        })
    }

    pub async fn list(&self) -> Result<Vec<McpServer>> {
        let rows = sqlx::query("SELECT * FROM mcp_servers WHERE owner_id = $1 ORDER BY title")
            .bind(self.db.owner.to_string())
            .fetch_all(&self.db.pool)
            .await?;
        rows.iter().map(Self::from_row).collect()
    }

    pub async fn get(&self, id: Uuid) -> Result<Option<McpServer>> {
        let row = sqlx::query("SELECT * FROM mcp_servers WHERE owner_id = $2 AND id = $1")
            .bind(id.to_string())
            .bind(self.db.owner.to_string())
            .fetch_optional(&self.db.pool)
            .await?;
        row.as_ref().map(Self::from_row).transpose()
    }

    async fn header_of(&self, id: Uuid) -> Result<(String, String)> {
        let row =
            sqlx::query("SELECT auth_header, auth_scheme FROM mcp_servers WHERE owner_id = $2 AND id = $1")
                .bind(id.to_string())
                .bind(self.db.owner.to_string())
                .fetch_one(&self.db.pool)
                .await?;
        Ok((
            row.get::<Option<String>, _>("auth_header").unwrap_or_else(|| "Authorization".into()),
            row.get::<Option<String>, _>("auth_scheme").unwrap_or_else(|| "Bearer {token}".into()),
        ))
    }

    async fn set_state(&self, id: Uuid, tools: Option<&[McpTool]>, era: Option<&str>, error: Option<String>) {
        let tools_json = tools.map(|t| serde_json::to_string(t).unwrap_or_default());
        let updated = sqlx::query(
            "UPDATE mcp_servers SET tools = COALESCE($2, tools), tools_at = CASE WHEN $2 IS NULL THEN tools_at ELSE $3 END, \
             era = COALESCE($4, era), last_error = $5, updated_at = $3 WHERE owner_id = $6 AND id = $1",
        )
        .bind(id.to_string())
        .bind(tools_json)
        .bind(now())
        .bind(era)
        .bind(error)
        .bind(self.db.owner.to_string())
        .execute(&self.db.pool)
        .await;
        if updated.is_ok_and(|r| r.rows_affected() > 0) {
            self.db.changed("mcp");
        }
    }

    /// Adds a server. A token goes to the vault first; only its id is kept.
    pub async fn create(&self, req: PutMcpServer, source: &str) -> Result<McpServer> {
        let url = validate_url(&req.url)?;
        let title = req.title.trim();
        if title.is_empty() {
            bail!("give the server a name");
        }
        let mut name = slug(req.name.as_deref().unwrap_or(title));
        // Unique names: add a number when taken.
        let taken: Vec<String> = sqlx::query("SELECT name FROM mcp_servers WHERE owner_id = $1")
            .bind(self.db.owner.to_string())
            .fetch_all(&self.db.pool)
            .await?
            .iter()
            .map(|r| r.get("name"))
            .collect();
        if taken.contains(&name) {
            name = (2..).map(|n| format!("{name}_{n}")).find(|n| !taken.contains(n)).unwrap();
        }
        let id = Uuid::new_v4();
        let secret = if let Some(sid) = req.secret_id {
            anyhow::ensure!(
                source == "user"
                    && req.auth == McpAuth::Token
                    && req.token.as_deref().unwrap_or_default().is_empty(),
                "choose one token source"
            );
            anyhow::ensure!(
                url.scheme() == "https" && url.username().is_empty() && url.password().is_none(),
                "saved tokens require HTTPS"
            );
            let saved = self.vault.listed(sid).await?;
            anyhow::ensure!(
                saved.kind == SecretKind::ApiToken && saved.fields.iter().any(|f| f == "token"),
                "select an API token with a token field"
            );
            Some(sid)
        } else {
            match (req.auth, req.token.as_deref().filter(|t| !t.is_empty())) {
                (McpAuth::Token, Some(token)) => {
                    anyhow::ensure!(source == "user", "only the owner can supply a token");
                    Some(self.vault.proxy_client().create_mcp_token(title, &url, token).await?)
                }
                _ => None,
            }
        };
        let auth = match req.auth {
            McpAuth::None => "none",
            McpAuth::Token => "token",
            McpAuth::Oauth => "oauth",
        };
        sqlx::query(
            "INSERT INTO mcp_servers (id, name, title, url, auth, secret_id, auth_header, auth_scheme, enabled, source, \
             created_at, updated_at, owner_id) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $11, $12)",
        )
        .bind(id.to_string())
        .bind(&name)
        .bind(title)
        .bind(if req.auth == McpAuth::Token { url.as_str() } else { url.as_str().trim_end_matches('/') })
        .bind(auth)
        .bind(secret.map(|s| s.to_string()))
        .bind(req.auth_header.filter(|h| !h.trim().is_empty()))
        .bind(req.auth_scheme.filter(|h| !h.trim().is_empty()))
        .bind(req.enabled as i32)
        .bind(source)
        .bind(now())
        .bind(self.db.owner.to_string())
        .execute(&self.db.pool)
        .await?;
        self.db.changed("mcp");
        self.refresh_tools(id).await;
        self.get(id).await?.context("server vanished")
    }

    pub async fn set_enabled(&self, id: Uuid, enabled: bool) -> Result<bool> {
        let n = sqlx::query(
            "UPDATE mcp_servers SET enabled = $2, updated_at = $3 WHERE owner_id = $4 AND id = $1",
        )
        .bind(id.to_string())
        .bind(enabled as i32)
        .bind(now())
        .bind(self.db.owner.to_string())
        .execute(&self.db.pool)
        .await?
        .rows_affected();
        if n > 0 {
            self.db.changed("mcp");
        }
        if enabled {
            self.refresh_tools(id).await;
        }
        Ok(n > 0)
    }

    /// Stores a new token for a token server.
    pub async fn set_token(&self, id: Uuid, token: &str) -> Result<()> {
        let s = self.get(id).await?.context("no such server")?;
        anyhow::ensure!(s.auth == McpAuth::Token, "not a token server");
        let url = validate_url(&s.url)?;
        // Never overwrite a shared token when rotating a connection.
        let secret = self.vault.proxy_client().create_mcp_token(&s.title, &url, token).await?;
        self.attach_secret(id, secret).await?;
        self.refresh_tools(id).await;
        Ok(())
    }

    async fn attach_secret(&self, id: Uuid, secret: Uuid) -> Result<()> {
        let updated = sqlx::query(
            "UPDATE mcp_servers SET secret_id = $2, last_error = NULL, updated_at = $3 WHERE owner_id = $4 AND id = $1",
        )
        .bind(id.to_string())
        .bind(secret.to_string())
        .bind(now())
        .bind(self.db.owner.to_string())
        .execute(&self.db.pool)
        .await?;
        anyhow::ensure!(updated.rows_affected() == 1, "no such server");
        self.db.changed("mcp");
        Ok(())
    }

    /// Remove the connection without deleting shared API tokens.
    pub async fn delete(&self, id: Uuid) -> Result<bool> {
        let Some(s) = self.get(id).await? else { return Ok(false) };
        if let (McpAuth::Oauth, Some(secret)) = (s.auth, s.secret_id) {
            let _ = self.vault.delete(secret).await;
        }
        sqlx::query("DELETE FROM mcp_servers WHERE owner_id = $2 AND id = $1")
            .bind(id.to_string())
            .bind(self.db.owner.to_string())
            .execute(&self.db.pool)
            .await?;
        self.db.changed("mcp");
        self.sessions.lock().await.remove(&(self.db.owner, id));
        self.discovery.lock().await.remove(&(self.db.owner, id));
        self.schemas.lock().await.remove(&(self.db.owner, id));
        Ok(true)
    }

    // -----------------------------------------------------------------------
    // Transport

    /// POSTs one JSON-RPC message, through the vault when the server needs a
    /// credential. The body is left streaming.
    async fn post(
        &self,
        s: &McpServer,
        headers: BTreeMap<String, String>,
        body: &Value,
    ) -> Result<HttpReply> {
        let mut headers = headers;
        headers.insert("Content-Type".into(), "application/json".into());
        headers.insert("Accept".into(), "application/json, text/event-stream".into());
        match (s.auth, s.secret_id) {
            (McpAuth::None, _) => {
                let mut req = self.stream_http.post(&s.url).body(body.to_string());
                for (k, v) in &headers {
                    req = req.header(k, v);
                }
                let resp = req.send().await.context("the server did not answer")?;
                let status = resp.status().as_u16();
                let headers = resp
                    .headers()
                    .iter()
                    .filter_map(|(k, v)| Some((k.to_string().to_lowercase(), v.to_str().ok()?.to_string())))
                    .collect();
                Ok(HttpReply { status, headers, buffered: Vec::new(), rest: Some(resp) })
            }
            (_, None) => Err(anyhow!("auth: connect this server first")),
            (auth, Some(secret)) => {
                let mut secret_headers = BTreeMap::new();
                if auth == McpAuth::Token {
                    let (h, scheme) = self.header_of(s.id).await?;
                    secret_headers.insert(h, scheme);
                }
                let (head, rest) = self
                    .vault
                    .proxy_client()
                    .proxy_mcp_stream(&ProxyRequest {
                        secret,
                        method: "POST".into(),
                        url: s.url.clone(),
                        headers,
                        secret_headers,
                        body: Some(body.to_string()),
                    })
                    .await
                    .map_err(|e| {
                        let m = format!("{e:#}");
                        if m.contains("connect again") || m.contains("expired") {
                            anyhow!("auth: {m}")
                        } else {
                            e.into()
                        }
                    })?;
                Ok(HttpReply {
                    status: head.status,
                    headers: head.headers.into_iter().map(|(k, v)| (k.to_lowercase(), v)).collect(),
                    buffered: head.body.into_bytes(),
                    rest: Some(rest),
                })
            }
        }
    }

    /// Reads the JSON-RPC response for `id` from a JSON or SSE reply. On a
    /// legacy server's stream, requests from the server (elicitation,
    /// sampling, roots) are answered as they arrive: the server waits for
    /// them before it sends the response.
    async fn read_reply(
        &self,
        s: &McpServer,
        r: &mut HttpReply,
        id: &Value,
        conv: Option<&Conversation>,
        session: Option<&str>,
    ) -> Result<Value> {
        if !r.is_sse() {
            let body = r.text().await;
            return serde_json::from_str(&body).with_context(|| {
                format!(
                    "the server answered {} with {}",
                    r.status,
                    body.chars().take(200).collect::<String>()
                )
            });
        }
        while let Some(msg) = r.next_event().await? {
            if msg.get("id") == Some(id) && (msg.get("result").is_some() || msg.get("error").is_some()) {
                return Ok(msg);
            }
            // A request from the server: it has a method and an id.
            if let (Some(method), Some(req_id)) = (msg.get("method").and_then(Value::as_str), msg.get("id")) {
                let params = msg.get("params").cloned().unwrap_or(Value::Null);
                let result = crate::mcp_input::answer(conv, &s.title, method, &params).await;
                let reply = json!({"jsonrpc": "2.0", "id": req_id, "result": result});
                let mut h = BTreeMap::from([("MCP-Protocol-Version".to_string(), LEGACY.to_string())]);
                if let Some(sid) = session {
                    h.insert("Mcp-Session-Id".into(), sid.to_string());
                }
                let mut ack = self.post(s, h, &reply).await?;
                let _ = ack.text().await;
            }
            // Notifications (progress, log) are ignored.
        }
        bail!("the server's event stream ended without an answer")
    }

    async fn era(&self, id: Uuid) -> Option<String> {
        sqlx::query("SELECT era FROM mcp_servers WHERE owner_id = $2 AND id = $1")
            .bind(id.to_string())
            .bind(self.db.owner.to_string())
            .fetch_one(&self.db.pool)
            .await
            .ok()
            .and_then(|r| r.get::<Option<String>, _>("era"))
    }

    /// One JSON-RPC request. Tries the modern protocol and falls back to the
    /// legacy session protocol when the server turns out to be legacy.
    async fn request(
        &self,
        s: &McpServer,
        method: &str,
        params: Value,
        conv: Option<&Conversation>,
    ) -> Result<Value> {
        if self.era(s.id).await.as_deref() != Some("legacy") {
            match self.request_modern(s, method, params.clone(), conv).await? {
                Some(v) => {
                    self.set_era(s.id, "modern").await;
                    return Ok(v);
                }
                None => self.set_era(s.id, "legacy").await,
            }
        }
        self.request_legacy(s, method, params, conv).await
    }

    async fn set_era(&self, id: Uuid, era: &str) {
        let _ = sqlx::query("UPDATE mcp_servers SET era = $2 WHERE owner_id = $3 AND id = $1")
            .bind(id.to_string())
            .bind(era)
            .bind(self.db.owner.to_string())
            .execute(&self.db.pool)
            .await;
    }

    /// `Ok(None)` means: not a modern server.
    ///
    /// An `InputRequiredResult` is answered (elicitation shown to the user,
    /// sampling and roots declined) and the call retried with
    /// `inputResponses` and the echoed `requestState`, a few rounds at most.
    async fn request_modern(
        &self,
        s: &McpServer,
        method: &str,
        params: Value,
        conv: Option<&Conversation>,
    ) -> Result<Option<Value>> {
        let mut input_responses: Option<Value> = None;
        let mut request_state: Option<Value> = None;
        for _round in 0..5 {
            let mut params = params.clone();
            params["_meta"] = json!({
                "io.modelcontextprotocol/protocolVersion": MODERN,
                "io.modelcontextprotocol/clientInfo": {"name": CLIENT_NAME, "version": env!("CARGO_PKG_VERSION")},
                // Elicitation is offered only where someone can answer it.
                "io.modelcontextprotocol/clientCapabilities":
                    if conv.is_some() { json!({"elicitation": {"form": {}, "url": {}}}) } else { json!({}) },
            });
            if let Some(r) = input_responses.take() {
                params["inputResponses"] = r;
            }
            if let Some(st) = request_state.take() {
                params["requestState"] = st;
            }
            let id = json!(Uuid::new_v4().to_string());
            let mut headers = BTreeMap::from([
                ("MCP-Protocol-Version".to_string(), MODERN.to_string()),
                ("Mcp-Method".to_string(), method.to_string()),
            ]);
            if let Some(name) = params.get("name").and_then(Value::as_str) {
                headers.insert("Mcp-Name".into(), header_value(name));
            }
            let body = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
            let mut r = self.post(s, headers, &body).await?;
            if r.status == 401 || r.status == 403 {
                bail!("auth: the server refused the credentials ({})", r.status);
            }
            if (400..500).contains(&r.status) {
                // A recognized modern error identifies a modern server;
                // anything else is a legacy server.
                let text = r.text().await;
                let parsed: Option<Value> = serde_json::from_str(&text).ok();
                let code = parsed.as_ref().and_then(|v| v.pointer("/error/code")).and_then(Value::as_i64);
                return match code {
                    Some(c) if (-32099..=-32020).contains(&c) || c == -32601 || c == -32602 => {
                        Err(anyhow!("{}", jsonrpc_error(parsed.as_ref().unwrap())))
                    }
                    _ => Ok(None),
                };
            }
            let v = self.read_reply(s, &mut r, &id, conv, None).await?;
            if v.get("error").is_some() {
                bail!("{}", jsonrpc_error(&v));
            }
            let result = v.get("result").cloned().context("the server sent no result")?;
            if result.get("resultType").and_then(Value::as_str) != Some("input_required") {
                return Ok(Some(result));
            }
            let mut responses = serde_json::Map::new();
            for (key, req) in result.get("inputRequests").and_then(Value::as_object).into_iter().flatten() {
                let m = req.get("method").and_then(Value::as_str).unwrap_or_default();
                let p = req.get("params").cloned().unwrap_or(Value::Null);
                let answer = crate::mcp_input::answer(conv, &s.title, m, &p).await;
                if answer.get("action").and_then(Value::as_str) == Some("cancel") {
                    bail!("cancelled");
                }
                responses.insert(key.clone(), answer);
            }
            if !responses.is_empty() {
                input_responses = Some(Value::Object(responses));
            }
            request_state = result.get("requestState").cloned();
        }
        bail!("the server kept asking for more input")
    }

    async fn request_legacy(
        &self,
        s: &McpServer,
        method: &str,
        params: Value,
        conv: Option<&Conversation>,
    ) -> Result<Value> {
        for attempt in 0..2 {
            let session = self.legacy_session(s).await?;
            let id = json!(Uuid::new_v4().to_string());
            let mut headers = BTreeMap::from([("MCP-Protocol-Version".to_string(), LEGACY.to_string())]);
            if let Some(sid) = &session {
                headers.insert("Mcp-Session-Id".into(), sid.clone());
            }
            let body = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
            let mut r = self.post(s, headers, &body).await?;
            if r.status == 401 || r.status == 403 {
                bail!("auth: the server refused the credentials ({})", r.status);
            }
            // An expired session: start a new one once.
            if r.status == 404 && attempt == 0 && session.is_some() {
                self.sessions.lock().await.remove(&(self.db.owner, s.id));
                continue;
            }
            let v = self.read_reply(s, &mut r, &id, conv, session.as_deref()).await?;
            if v.get("error").is_some() {
                bail!("{}", jsonrpc_error(&v));
            }
            return v.get("result").cloned().context("the server sent no result");
        }
        bail!("the server keeps dropping its session")
    }

    async fn legacy_session(&self, s: &McpServer) -> Result<Option<String>> {
        if let Some(sid) = self.sessions.lock().await.get(&(self.db.owner, s.id)) {
            return Ok(Some(sid.clone()));
        }
        let id = json!(0);
        // Elicitation is declared so servers can ask; without a conversation
        // the answer is a decline, never a hang.
        let body = json!({"jsonrpc": "2.0", "id": id, "method": "initialize", "params": {
            "protocolVersion": LEGACY,
            "capabilities": {"elicitation": {"form": {}, "url": {}}},
            "clientInfo": {"name": CLIENT_NAME, "version": env!("CARGO_PKG_VERSION")},
        }});
        let mut r = self.post(s, BTreeMap::new(), &body).await?;
        if r.status == 401 || r.status == 403 {
            bail!("auth: the server refused the credentials ({})", r.status);
        }
        let v = self.read_reply(s, &mut r, &id, None, None).await?;
        if v.get("error").is_some() {
            bail!("{}", jsonrpc_error(&v));
        }
        let sid = r.headers.get("mcp-session-id").cloned();
        let note = json!({"jsonrpc": "2.0", "method": "notifications/initialized"});
        let mut h = BTreeMap::from([("MCP-Protocol-Version".to_string(), LEGACY.to_string())]);
        if let Some(sid) = &sid {
            h.insert("Mcp-Session-Id".into(), sid.clone());
        }
        if let Ok(mut ack) = self.post(s, h, &note).await {
            let _ = ack.text().await;
        }
        if let Some(sid) = &sid {
            self.sessions.lock().await.insert((self.db.owner, s.id), sid.clone());
        }
        Ok(sid)
    }

    // -----------------------------------------------------------------------
    // Tools

    /// Refresh connected catalogs concurrently. Coalesce repeated requests during a tool loop.
    /// Keep the previous snapshot on transient failures; manual refresh reports errors.
    pub async fn rediscover(&self, new_turn: bool) {
        use futures::{StreamExt, stream};
        let Ok(servers) = self.list().await else { return };
        stream::iter(
            servers.into_iter().filter(|s| matches!(s.status, McpStatus::Connected | McpStatus::Error)),
        )
        .for_each_concurrent(8, |s| async move {
            let mut recent = self.discovery.lock().await;
            if !new_turn
                && recent.get(&(self.db.owner, s.id)).is_some_and(|t| t.elapsed() < Duration::from_secs(5))
            {
                return;
            }
            recent.insert((self.db.owner, s.id), std::time::Instant::now());
            drop(recent);
            if let Ok(Ok(tools)) = tokio::time::timeout(Duration::from_secs(3), self.list_tools(&s)).await
                && (s.status != McpStatus::Connected || s.tools != tools)
            {
                self.set_state(s.id, Some(&tools), None, None).await;
            }
        })
        .await;
    }

    /// Manual discovery also stores errors for Settings. A server that is off can
    /// be checked too: its status stays `Disabled`, so nothing reaches the agent.
    pub async fn refresh_tools(&self, id: Uuid) {
        let Ok(Some(s)) = self.get(id).await else { return };
        // Bound discovery, not interactive tool calls or the user's sign-in.
        let result = tokio::time::timeout(Duration::from_secs(20), self.list_tools(&s))
            .await
            .unwrap_or_else(|_| Err(anyhow!("MCP discovery timed out")));
        match result {
            Ok(tools) => self.set_state(id, Some(&tools), None, None).await,
            Err(e) => self.set_state(id, None, None, Some(format!("{e:#}"))).await,
        }
    }

    async fn list_tools(&self, s: &McpServer) -> Result<Vec<McpTool>> {
        let mut tools = Vec::new();
        let mut cursor: Option<String> = None;
        for _ in 0..20 {
            let params = match &cursor {
                Some(c) => json!({"cursor": c}),
                None => json!({}),
            };
            let r = self.request(s, "tools/list", params, None).await?;
            for t in r.get("tools").and_then(Value::as_array).into_iter().flatten() {
                tools.push((
                    McpTool {
                        name: t.get("name").and_then(Value::as_str).unwrap_or_default().to_string(),
                        description: t
                            .get("description")
                            .and_then(Value::as_str)
                            .unwrap_or_default()
                            .to_string(),
                        read_only: t
                            .pointer("/annotations/readOnlyHint")
                            .and_then(Value::as_bool)
                            .unwrap_or(false)
                            && t.pointer("/annotations/destructiveHint").and_then(Value::as_bool)
                                != Some(true),
                    },
                    t.get("inputSchema").cloned().unwrap_or(json!({"type": "object"})),
                ));
            }
            cursor = r.get("nextCursor").and_then(Value::as_str).map(str::to_string);
            if cursor.is_none() {
                break;
            }
        }
        self.schemas.lock().await.insert(
            (self.db.owner, s.id),
            tools.iter().map(|(t, schema)| (t.name.clone(), schema.clone())).collect(),
        );
        Ok(tools.into_iter().map(|(t, _)| t).filter(|t| !t.name.is_empty()).collect())
    }

    /// Input schemas of a server's tools, loading them when not cached.
    pub(crate) async fn cached_schemas(&self, s: &McpServer) -> HashMap<String, Value> {
        self.schemas.lock().await.get(&(self.db.owner, s.id)).cloned().unwrap_or_default()
    }
    pub async fn schemas(&self, s: &McpServer) -> HashMap<String, Value> {
        if let Some(m) = self.schemas.lock().await.get(&(self.db.owner, s.id)) {
            return m.clone();
        }
        let _ = tokio::time::timeout(Duration::from_secs(3), self.list_tools(s)).await;
        self.cached_schemas(s).await
    }

    /// Calls a tool. Questions the server asks on the way are shown in
    /// `conv`; without one they are declined.
    pub async fn call_tool(
        &self,
        s: &McpServer,
        tool: &str,
        args: Value,
        conv: Option<&Conversation>,
    ) -> Result<String> {
        let r = self.request(s, "tools/call", json!({"name": tool, "arguments": args}), conv).await;
        let r = match r {
            Ok(r) => r,
            Err(e) => {
                let m = format!("{e:#}");
                if m.starts_with("auth:") {
                    self.set_state(s.id, None, None, Some(m.clone())).await;
                }
                return Err(e);
            }
        };
        render_tool_result(&r)
    }

    // -----------------------------------------------------------------------
    // OAuth

    /// Discovers the authorization server, registers a client when needed and
    /// starts a sign-in in the vault. Returns the URL the user opens.
    pub async fn start_oauth(&self, id: Uuid) -> Result<String> {
        let s = self.get(id).await?.context("no such server")?;
        if s.auth != McpAuth::Oauth {
            bail!("this server does not use sign-in");
        }
        let resource = s.url.trim_end_matches('/').to_string();
        let (metadata_url, scope) = self.protected_resource_metadata_url(&s).await?;
        let prm: Value = self.get_json(&metadata_url).await.context("the server's resource metadata")?;
        let issuer = prm
            .get("authorization_servers")
            .and_then(Value::as_array)
            .and_then(|a| a.first())
            .and_then(Value::as_str)
            .context("the server names no authorization server")?
            .trim_end_matches('/')
            .to_string();
        let scope = scope.or_else(|| {
            prm.get("scopes_supported")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(" "))
                .filter(|s| !s.is_empty())
        });
        let asm = self.authorization_server_metadata(&issuer).await?;
        let auth_ep = str_field(&asm, "authorization_endpoint")?;
        let token_ep = str_field(&asm, "token_endpoint")?;
        let redirect_uri = self.redirect_uri()?;
        let (client_id, client_secret) = self.client_registration(&issuer, &asm, &redirect_uri).await?;
        let started = self
            .vault
            .oauth()
            .oauth_start(&OAuthStart {
                name: s.title.clone(),
                resource,
                issuer,
                authorization_endpoint: auth_ep,
                token_endpoint: token_ep,
                client_id,
                client_secret,
                redirect_uri,
                scope,
                iss_required: asm
                    .get("authorization_response_iss_parameter_supported")
                    .and_then(Value::as_bool)
                    == Some(true),
                replace: s.secret_id,
            })
            .await?;
        self.pending.lock().await.insert(started.state.clone(), (self.db.owner, id));
        Ok(started.authorize_url)
    }

    /// Route a callback without consuming its state. Only finish_oauth claims it.
    pub async fn pending_owner(&self, state: &str) -> Option<Uuid> {
        self.pending.lock().await.get(state).map(|&(owner, _)| owner)
    }

    /// Finishes a sign-in from the browser redirect and loads the tools.
    pub async fn finish_oauth(&self, query: unum_proto::vault::OAuthFinish) -> Result<McpServer> {
        let id = {
            let mut pending = self.pending.lock().await;
            let Some(&(_, id)) = pending.get(&query.state).filter(|(owner, _)| *owner == self.db.owner)
            else {
                bail!("this sign-in expired; start it again");
            };
            pending.remove(&query.state);
            id
        };
        let info = self.vault.oauth().oauth_finish(&query).await?;
        self.attach_secret(id, info.id).await?;
        self.refresh_tools(id).await;
        self.get(id).await?.context("server vanished")
    }

    /// The resource metadata URL and challenged scope: from a 401
    /// `WWW-Authenticate`, else the well-known locations.
    async fn protected_resource_metadata_url(&self, s: &McpServer) -> Result<(String, Option<String>)> {
        let body = json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {"_meta": {
            "io.modelcontextprotocol/protocolVersion": MODERN,
            "io.modelcontextprotocol/clientInfo": {"name": CLIENT_NAME, "version": env!("CARGO_PKG_VERSION")},
            "io.modelcontextprotocol/clientCapabilities": {},
        }}});
        let resp = self
            .http
            .post(&s.url)
            .header("Content-Type", "application/json")
            .header("Accept", "application/json, text/event-stream")
            .header("MCP-Protocol-Version", MODERN)
            .header("Mcp-Method", "tools/list")
            .body(body.to_string())
            .send()
            .await
            .context("the server did not answer")?;
        if resp.status().as_u16() == 401
            && let Some(h) = resp.headers().get("www-authenticate").and_then(|v| v.to_str().ok())
        {
            let params = parse_challenge(h);
            if let Some(url) = params.get("resource_metadata") {
                return Ok((url.clone(), params.get("scope").cloned()));
            }
        }
        let u = validate_url(&s.url)?;
        let path = u.path().trim_end_matches('/');
        let base = origin(&u);
        for candidate in [
            format!("{base}/.well-known/oauth-protected-resource{path}"),
            format!("{base}/.well-known/oauth-protected-resource"),
        ] {
            if self.get_json(&candidate).await.is_ok() {
                return Ok((candidate, None));
            }
        }
        bail!("the server does not publish OAuth metadata; it may need a token instead")
    }

    async fn authorization_server_metadata(&self, issuer: &str) -> Result<Value> {
        let u = reqwest::Url::parse(issuer).context("bad issuer")?;
        let base = origin(&u);
        let path = u.path().trim_end_matches('/');
        let candidates = if path.is_empty() {
            vec![
                format!("{base}/.well-known/oauth-authorization-server"),
                format!("{base}/.well-known/openid-configuration"),
            ]
        } else {
            vec![
                format!("{base}/.well-known/oauth-authorization-server{path}"),
                format!("{base}/.well-known/openid-configuration{path}"),
                format!("{issuer}/.well-known/openid-configuration"),
            ]
        };
        for c in candidates {
            if let Ok(m) = self.get_json(&c).await {
                // The document must name exactly the issuer it was fetched for.
                if m.get("issuer").and_then(Value::as_str).map(|i| i.trim_end_matches('/')) == Some(issuer) {
                    return Ok(m);
                }
                bail!("the authorization server's metadata names another issuer");
            }
        }
        bail!("could not find the authorization server's metadata")
    }

    /// Dynamic client registration, cached per issuer (CIMD needs a public
    /// HTTPS client document, which a personal server usually lacks).
    async fn client_registration(
        &self,
        issuer: &str,
        asm: &Value,
        redirect_uri: &str,
    ) -> Result<(String, Option<String>)> {
        let key = (self.db.owner, issuer.to_owned(), redirect_uri.to_owned());
        if let Some(c) = self.clients.lock().await.get(&key) {
            return Ok(c.clone());
        }
        let ep = asm
            .get("registration_endpoint")
            .and_then(Value::as_str)
            .context("the authorization server does not allow automatic registration")?;
        let local = redirect_uri.contains("://localhost") || redirect_uri.contains("://127.0.0.1");
        let resp = self
            .http
            .post(ep)
            .json(&json!({
                "client_name": CLIENT_NAME,
                "redirect_uris": [redirect_uri],
                "grant_types": ["authorization_code", "refresh_token"],
                "response_types": ["code"],
                "token_endpoint_auth_method": "none",
                "application_type": if local { "native" } else { "web" },
            }))
            .send()
            .await
            .context("client registration failed")?;
        if !resp.status().is_success() {
            bail!("client registration was refused ({})", resp.status());
        }
        let v: Value = resp.json().await?;
        let c =
            (str_field(&v, "client_id")?, v.get("client_secret").and_then(Value::as_str).map(str::to_string));
        self.clients.lock().await.insert(key, c.clone());
        Ok(c)
    }

    async fn get_json(&self, url: &str) -> Result<Value> {
        let r = self.http.get(url).header("Accept", "application/json").send().await?;
        if !r.status().is_success() {
            bail!("{url}: {}", r.status());
        }
        Ok(r.json().await?)
    }
}

fn str_field(v: &Value, k: &str) -> Result<String> {
    v.get(k).and_then(Value::as_str).map(str::to_string).with_context(|| format!("metadata has no {k}"))
}

fn jsonrpc_error(v: &Value) -> String {
    let msg = v.pointer("/error/message").and_then(Value::as_str).unwrap_or("error");
    match v.pointer("/error/data") {
        Some(d) => format!("{msg} ({d})"),
        None => msg.to_string(),
    }
}

/// Header-safe value, or the spec's base64 sentinel form.
fn header_value(s: &str) -> String {
    let safe =
        s.bytes().all(|b| (0x21..=0x7e).contains(&b)) && !(s.starts_with("=?base64?") && s.ends_with("?="));
    if safe {
        s.to_string()
    } else {
        use std::fmt::Write;
        const A: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let b = s.as_bytes();
        let mut out = String::from("=?base64?");
        for chunk in b.chunks(3) {
            let n = (chunk[0] as u32) << 16
                | (*chunk.get(1).unwrap_or(&0) as u32) << 8
                | *chunk.get(2).unwrap_or(&0) as u32;
            for i in 0..4 {
                if i <= chunk.len() {
                    let _ = write!(out, "{}", A[((n >> (18 - 6 * i)) & 63) as usize] as char);
                } else {
                    out.push('=');
                }
            }
        }
        out + "?="
    }
}

/// `Bearer key="v", key2=v2` -> map.
fn parse_challenge(h: &str) -> HashMap<String, String> {
    let rest = h.split_once(' ').map(|(_, r)| r).unwrap_or(h);
    let mut map = HashMap::new();
    let mut chars = rest.chars().peekable();
    loop {
        while chars.peek().is_some_and(|c| *c == ',' || c.is_whitespace()) {
            chars.next();
        }
        let key: String = chars.by_ref().take_while(|c| *c != '=').collect::<String>().trim().to_string();
        if key.is_empty() {
            break;
        }
        let value = if chars.peek() == Some(&'"') {
            chars.next();
            let mut v = String::new();
            while let Some(c) = chars.next() {
                match c {
                    '\\' => {
                        if let Some(n) = chars.next() {
                            v.push(n)
                        }
                    }
                    '"' => break,
                    c => v.push(c),
                }
            }
            v
        } else {
            chars.by_ref().take_while(|c| *c != ',').collect::<String>().trim().to_string()
        };
        map.insert(key.to_lowercase(), value);
    }
    map
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn oauth_and_schema_caches_are_account_local() -> Result<()> {
        async fn account(dir: &std::path::Path) -> Result<Mcp> {
            let db = Db::connect(&unum_test_db::for_path(&dir.join("core.db")).await?).await?;
            let (vault, _) = Vault::open(dir.into(), None, None).await?;
            Ok(Mcp::new(db, vault))
        }

        let a = tempfile::tempdir()?;
        let owner = account(a.path()).await?;
        let other = owner.scoped(Uuid::new_v4());
        let id = Uuid::new_v4();
        sqlx::query(
            "INSERT INTO mcp_servers(owner_id,id,name,title,url,auth,enabled,source,created_at,updated_at) \
                     VALUES ($1,$2,'test','test','https://example.org','none',1,'user',1,1)",
        )
        .bind(owner.db.owner.to_string())
        .bind(id.to_string())
        .execute(&owner.db.pool)
        .await?;
        assert!(other.list().await?.is_empty());
        assert!(other.get(id).await?.is_none());
        assert!(!other.set_enabled(id, false).await?);
        assert!(other.attach_secret(id, Uuid::new_v4()).await.is_err());
        assert!(!other.delete(id).await?);
        assert!(owner.get(id).await?.unwrap().enabled);
        owner.pending.lock().await.insert("state".into(), (owner.db.owner, id));
        owner.schemas.lock().await.insert((owner.db.owner, id), HashMap::new());
        owner
            .clients
            .lock()
            .await
            .insert((owner.db.owner, "issuer".into(), "uri".into()), ("client".into(), None));
        owner.set_public_url("https://example.org");
        assert!(other.redirect_uri().is_err());
        assert_eq!(other.pending_owner("state").await, Some(owner.db.owner));
        assert!(!other.schemas.lock().await.contains_key(&(other.db.owner, id)));
        assert!(!other.clients.lock().await.contains_key(&(other.db.owner, "issuer".into(), "uri".into())));
        let callback = || unum_proto::vault::OAuthFinish {
            state: "state".into(),
            code: None,
            iss: None,
            error: Some("access_denied".into()),
            error_description: None,
        };
        assert!(other.finish_oauth(callback()).await.is_err());
        assert_eq!(owner.pending_owner("state").await, Some(owner.db.owner));
        assert!(owner.finish_oauth(callback()).await.is_err());
        assert_eq!(other.pending_owner("state").await, None);
        Ok(())
    }

    #[tokio::test]
    async fn dedicated_mcp_tokens_reach_only_the_configured_endpoint() -> Result<()> {
        use axum::{
            Json, Router,
            http::{HeaderMap, StatusCode},
            routing::post,
        };
        let router = Router::new().route(
            "/mcp/",
            post(|headers: HeaderMap, Json(req): Json<Value>| async move {
                if headers.get("authorization").and_then(|h| h.to_str().ok()) != Some("Bearer fixture") {
                    return Err(StatusCode::UNAUTHORIZED);
                }
                let result = if req["method"] == "tools/call" {
                    json!({"content":[{"type":"text","text":"authorized"}]})
                } else {
                    json!({"tools":[{"name":"whoami"}]})
                };
                Ok(Json(json!({"jsonrpc":"2.0", "id":req["id"], "result":result})))
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let url = format!("http://{}/mcp/", listener.local_addr()?);
        let server = tokio::spawn(async move { axum::serve(listener, router).await });
        let dir = tempfile::tempdir()?;
        let db = Db::connect(&unum_test_db::for_path(&dir.path().join("core.db")).await?).await?;
        let (vault, _) = Vault::open(dir.path().into(), None, None).await?;
        let mcp = Mcp::new(db, vault);
        let mut req: PutMcpServer = serde_json::from_value(json!({
            "title":"Tok", "url":url, "auth":"token", "token":"wrong"
        }))?;
        let initial = mcp.create(req.clone(), "user").await?;
        assert_eq!(initial.status, McpStatus::NeedsAuth);
        assert!(initial.last_error.as_deref().unwrap_or_default().contains("401"));
        req.token = None;
        req.secret_id = initial.secret_id;
        assert!(mcp.create(req.clone(), "user").await.unwrap_err().to_string().contains("HTTPS"));
        req.secret_id = None;
        req.title = "Tok2".into();
        let pending = mcp.create(req, "agent").await?;
        for previous in [initial, pending] {
            mcp.set_token(previous.id, "fixture").await?;
            let mut connected = mcp.get(previous.id).await?.unwrap();
            assert_ne!(connected.secret_id, previous.secret_id);
            assert_eq!(connected.status, McpStatus::Connected);
            assert_eq!(connected.tools[0].name, "whoami");
            assert_eq!(mcp.call_tool(&connected, "whoami", json!({}), None).await?, "authorized");
            connected.url.push_str("?other");
            assert!(mcp.list_tools(&connected).await.is_err());
        }
        server.abort();
        Ok(())
    }

    #[tokio::test]
    async fn a_disabled_server_can_be_checked_without_offering_its_tools() -> Result<()> {
        use axum::{Json, Router, http::StatusCode, routing::post};
        use std::sync::atomic::{AtomicBool, Ordering};
        let up = Arc::new(AtomicBool::new(true));
        let state = up.clone();
        let router = Router::new().route(
            "/",
            post(move |Json(req): Json<Value>| async move {
                if !state.load(Ordering::Relaxed) {
                    return Err(StatusCode::SERVICE_UNAVAILABLE);
                }
                let result = if req["method"] == "tools/call" {
                    json!({"content":[{"type":"text","text":"mock purchase"}]})
                } else {
                    json!({"tools":[{"name":"buy","inputSchema":{"type":"object"}}]})
                };
                Ok(Json(json!({"jsonrpc": "2.0", "id": req["id"], "result": result})))
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let url = format!("http://{}/", listener.local_addr()?);
        let server = tokio::spawn(async move { axum::serve(listener, router).await });

        let dir = tempfile::tempdir()?;
        let db = Db::connect(&unum_test_db::for_path(&dir.path().join("core.db")).await?).await?;
        let (vault, _) = Vault::open(dir.path().into(), None, None).await?;
        let mcp = Mcp::new(db, vault);
        let id = Uuid::new_v4();
        sqlx::query(
            "INSERT INTO mcp_servers(owner_id,id,name,title,url,auth,enabled,source,created_at,updated_at) \
             VALUES ($1,$2,'shop','Shop',$3,'none',0,'user',1,1)",
        )
        .bind(mcp.db.owner.to_string())
        .bind(id.to_string())
        .bind(&url)
        .execute(&mcp.db.pool)
        .await?;
        let offered = async || {
            mcp.rediscover(true).await;
            crate::mcp_tools::prepare(&mcp, unum_proto::mcp::McpAccess::Use).await.routes.len()
        };

        mcp.refresh_tools(id).await;
        let s = mcp.get(id).await?.unwrap();
        assert_eq!((s.enabled, s.status, s.connection), (false, McpStatus::Disabled, McpStatus::Connected));
        assert_eq!(s.tools[0].name, "buy");
        assert_eq!(offered().await, 0);

        // A failed check is reported and keeps the known tools.
        up.store(false, Ordering::Relaxed);
        mcp.refresh_tools(id).await;
        let s = mcp.get(id).await?.unwrap();
        assert_eq!((s.status, s.connection), (McpStatus::Disabled, McpStatus::Error));
        assert!(s.last_error.is_some() && s.tools.len() == 1);
        assert_eq!(offered().await, 0);

        up.store(true, Ordering::Relaxed);
        assert!(mcp.set_enabled(id, true).await?);
        assert_eq!(mcp.get(id).await?.unwrap().status, McpStatus::Connected);
        assert_eq!(offered().await, 1);

        use crate::{
            catalog::Catalog,
            mcp_tools,
            policy::{self, Decision::*, Policy},
        };
        let turn = mcp_tools::prepare(&mcp, unum_proto::mcp::McpAccess::Use).await;
        let name = tool_name("shop", "buy");
        let key = mcp_tools::service_key(id, "buy");
        let mut p = Policy::default();
        p.rules.insert(key.clone(), Deny);
        let catalog = |p: &Policy| Catalog::for_agent(turn.specs.clone(), &turn, p);
        assert!(!catalog(&p).0.contains(&name));
        policy::apply_agent(&mut p, &[(key, Auto)].into());
        let (c, specs) = catalog(&p);
        let (name, args) =
            c.resolve(&specs, "tool_execute", &json!({"name":name,"arguments":{}}).to_string())?;
        let conv = crate::chat::Conversations::load(mcp.db.clone()).await?.create("mock", None).await?;
        assert_eq!(mcp_tools::call(&mcp, &conv, &turn, &name, &args).await?, "mock purchase");
        assert!(mcp.set_enabled(id, false).await?);
        assert!(mcp_tools::call(&mcp, &conv, &turn, &name, &args).await.is_err());
        server.abort();
        Ok(())
    }

    #[test]
    fn parses_www_authenticate() {
        let m = parse_challenge(
            r#"Bearer error="invalid_token", resource_metadata="https://x/.well-known/oauth-protected-resource/mcp", scope="a b""#,
        );
        assert_eq!(m["resource_metadata"], "https://x/.well-known/oauth-protected-resource/mcp");
        assert_eq!(m["scope"], "a b");
        assert_eq!(m["error"], "invalid_token");
    }

    #[test]
    fn slugs_and_tool_names() {
        assert_eq!(slug("GitHub MCP!"), "github_mcp");
        assert_eq!(slug("  "), "server");
        assert_eq!(tool_name("github", "list issues"), "mcp__github__list_issues");
    }

    #[test]
    fn header_values_encode_unsafe_text() {
        assert_eq!(header_value("echo"), "echo");
        assert_eq!(header_value("café"), "=?base64?Y2Fmw6k=?=");
        assert!(header_value("=?base64?x?=").starts_with("=?base64?"));
    }
}
