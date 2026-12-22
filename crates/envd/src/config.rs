//! Local MCP settings owned by envd. Paired clients read and replace them
//! through the hub; connecting an environment already grants shell access.
//!
//! File format: `{"mcpServers": {...}, "cachedTools": [...], "cachedRevisions": {...}}`.
//! A cached catalog is trusted only for servers whose revision still matches,
//! so hand edits trigger discovery instead of advertising stale tools.
use crate::mcp::{self, Entry, Manager};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Map, Value, json};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    sync::{Arc, RwLock},
};
use tokio::sync::Mutex;
use unum_proto::envd::{LocalMcpConfig, LocalMcpUpdate, LocalServer, LocalServerState, LocalTool};
use uuid::Uuid;

#[cfg(all(test, unix))]
#[path = "config_tests.rs"]
mod tests;

pub struct Local {
    /// None: settings came from stdin and cannot be saved.
    path: Option<PathBuf>,
    wsl: Option<Uuid>,
    state: RwLock<Snapshot>,
    updating: Mutex<()>,
}

#[derive(Clone)]
struct Snapshot {
    servers: Map<String, Value>,
    manager: Arc<Manager>,
}

/// Stable across Rust releases, unlike `DefaultHasher`. Not a security boundary.
fn revision(raw: &Value) -> String {
    let mut hash: u64 = 0xcbf29ce484222325;
    for b in raw.to_string().bytes() {
        hash ^= u64::from(b);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    format!("{hash:016x}")
}

/// Default location when no `--mcp-config` is given, so standalone envd can be managed too.
/// Each WSL distribution keeps its own file.
pub fn default_path(wsl: Option<Uuid>) -> Option<PathBuf> {
    let base = if cfg!(windows) {
        std::env::var_os("APPDATA").map(PathBuf::from)
    } else {
        std::env::var_os("XDG_CONFIG_HOME")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .or_else(|| std::env::home_dir().map(|h| h.join(".config")))
    };
    let file = match wsl {
        Some(id) => format!("mcp-wsl-{id}.json"),
        None => "mcp.json".into(),
    };
    base.map(|b| b.join("unum").join("envd").join(file))
}

fn servers_of(doc: &Value) -> Result<Map<String, Value>> {
    match doc.get("mcpServers") {
        None | Some(Value::Null) => Ok(Map::new()),
        Some(Value::Object(m)) => Ok(m.clone()),
        Some(_) => bail!("Invalid local MCP configuration"),
    }
}

impl Local {
    /// `input` is the raw document. `path` is where updates are saved.
    pub async fn open(
        input: &str,
        path: Option<PathBuf>,
        wsl: Option<Uuid>,
        use_cache: bool,
    ) -> Result<Self> {
        // Windows editors (Notepad, PowerShell 5) may save a byte order mark.
        let input = input.strip_prefix('\u{feff}').unwrap_or(input);
        let doc: Value = if input.trim().is_empty() {
            json!({})
        } else {
            serde_json::from_str(input).map_err(|_| anyhow::anyhow!("Invalid local MCP JSON"))?
        };
        let servers = servers_of(&doc)?;
        let cached: Option<Vec<LocalTool>> = if use_cache {
            doc.get("cachedTools")
                .cloned()
                .map(serde_json::from_value)
                .transpose()
                .map_err(|_| anyhow::anyhow!("Invalid local MCP catalog"))?
        } else {
            None
        };
        let revisions = doc.get("cachedRevisions").and_then(Value::as_object).cloned();
        let manager = Manager::build(servers.clone().into_iter().collect(), wsl, |name, raw| {
            let tools = cached.as_ref()?;
            // Legacy documents carry no revisions and were written together with the catalog.
            if let Some(revs) = &revisions
                && revs.get(name).and_then(Value::as_str) != Some(revision(raw).as_str())
            {
                return None;
            }
            Some(Ok(tools.iter().filter(|t| t.server == name).cloned().collect()))
        })
        .await?;
        Ok(Self {
            path,
            wsl,
            state: RwLock::new(Snapshot { servers, manager: Arc::new(manager) }),
            updating: Mutex::new(()),
        })
    }

    pub fn writable(&self) -> bool {
        self.path.is_some()
    }

    pub fn manager(&self) -> Arc<Manager> {
        self.state.read().unwrap().manager.clone()
    }

    pub fn tools(&self) -> Vec<LocalTool> {
        self.manager().tools.clone()
    }

    pub fn status(&self) -> Vec<LocalServer> {
        let snap = self.state.read().unwrap().clone();
        status(&snap)
    }

    pub fn config(&self) -> LocalMcpConfig {
        let snap = self.state.read().unwrap().clone();
        LocalMcpConfig {
            status: status(&snap),
            servers: snap.servers,
            writable: self.writable(),
            path: self.path.as_ref().map(|p| p.display().to_string()),
        }
    }

    /// Apply atomically. Changed servers must start and list tools unless
    /// `allow_errors` is set. Refresh failures are reported, not fatal.
    pub async fn update(&self, change: LocalMcpUpdate) -> Result<LocalMcpConfig> {
        let path = self.path.clone().context(
            "This environment reads its MCP settings from standard input; edit them where envd is started",
        )?;
        let _guard = self.updating.lock().await;
        let old = self.state.read().unwrap().clone();
        let mut servers = old.servers.clone();
        for name in &change.remove {
            servers.remove(name);
        }
        for (name, raw) in &change.set {
            ensure!(raw.is_object(), "Invalid settings for {name}");
            servers.insert(name.clone(), raw.clone());
        }
        ensure!(servers.len() <= mcp::MAX_SERVERS, "Up to {} servers are supported", mcp::MAX_SERVERS);
        for (name, raw) in &servers {
            // Validate disabled entries too; they must start later when turned on.
            mcp::parse(name, raw, self.wsl).map_err(|e| anyhow::anyhow!("{name}: {e:#}"))?;
        }
        let retest = |name: &str, raw: &Value| {
            change.refresh.iter().any(|r| r == name) || old.servers.get(name) != Some(raw)
        };
        let reused: BTreeMap<String, Arc<Entry>> = servers
            .iter()
            .filter(|(name, raw)| mcp::enabled(raw) && !retest(name, raw))
            .filter_map(|(name, _)| old.manager.entries.get(name).map(|e| (name.clone(), e.clone())))
            .collect();
        let manager = Manager::build(servers.clone().into_iter().collect(), self.wsl, |name, raw| {
            if retest(name, raw) {
                return None;
            }
            // Keep earlier failures until the user asks for a retry.
            if let Some(e) = old.manager.errors.get(name) {
                return Some(Err(e.clone()));
            }
            reused
                .contains_key(name)
                .then(|| Ok(old.manager.tools.iter().filter(|t| t.server == name).cloned().collect()))
        })
        .await;
        let mut manager = manager?;
        // Reuse running sessions for unchanged servers instead of the placeholders.
        for (name, entry) in &reused {
            if let Some(slot) = manager.entries.get_mut(name) {
                *slot = entry.clone();
            }
        }
        if !change.allow_errors
            && let Some((name, error)) = manager
                .errors
                .iter()
                .find(|(name, _)| change.set.contains_key(*name) && !change.refresh.contains(name))
        {
            let message = format!("{name}: {error}");
            close_new(&manager, &old.manager).await;
            bail!(message);
        }
        if let Err(e) = save(&path, &servers, &manager).await {
            close_new(&manager, &old.manager).await;
            return Err(e);
        }
        let manager = Arc::new(manager);
        *self.state.write().unwrap() = Snapshot { servers, manager: manager.clone() };
        close_new(&old.manager, &manager).await;
        Ok(self.config())
    }
}

/// Close sessions of `from` that `keep` no longer uses.
async fn close_new(from: &Manager, keep: &Manager) {
    for (name, entry) in &from.entries {
        if !keep.entries.get(name).is_some_and(|k| Arc::ptr_eq(k, entry)) {
            entry.close().await;
        }
    }
}

fn status(snap: &Snapshot) -> Vec<LocalServer> {
    let m = &snap.manager;
    snap.servers
        .iter()
        .map(|(name, raw)| {
            let (state, error) = if !mcp::enabled(raw) {
                (LocalServerState::Off, None)
            } else if let Some(e) = m.errors.get(name) {
                (LocalServerState::Error, Some(e.clone()))
            } else if m.entries.contains_key(name) {
                (LocalServerState::Ready, None)
            } else {
                (LocalServerState::Unchecked, None)
            };
            LocalServer {
                name: name.clone(),
                transport: mcp::transport(raw).into(),
                state,
                tools: m.tools.iter().filter(|t| &t.server == name).count(),
                error,
            }
        })
        .collect()
}

async fn save(path: &Path, servers: &Map<String, Value>, manager: &Manager) -> Result<()> {
    let revisions: Map<String, Value> = servers
        .iter()
        .filter(|(name, _)| manager.entries.contains_key(*name))
        .map(|(name, raw)| (name.clone(), Value::String(revision(raw))))
        .collect();
    let doc = json!({"mcpServers": servers, "cachedTools": manager.tools, "cachedRevisions": revisions});
    let text = serde_json::to_string_pretty(&doc)?;
    let dir = path.parent().context("Invalid settings path")?;
    if !dir.exists() {
        let mut builder = std::fs::DirBuilder::new();
        builder.recursive(true);
        #[cfg(unix)]
        std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
        builder.create(dir).context("Could not create the settings folder")?;
    }
    let temp = dir.join(format!(".mcp-{}.tmp", Uuid::new_v4()));
    let write = async {
        let mut options = tokio::fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        options.mode(0o600);
        use tokio::io::AsyncWriteExt;
        let mut file = options.open(&temp).await?;
        file.write_all(text.as_bytes()).await?;
        file.sync_all().await?;
        drop(file);
        tokio::fs::rename(&temp, path).await?;
        anyhow::Ok(())
    };
    let result = write.await;
    if result.is_err() {
        let _ = tokio::fs::remove_file(&temp).await;
    }
    result.context("Could not save the MCP settings")
}
