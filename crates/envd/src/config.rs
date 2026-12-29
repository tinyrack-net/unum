//! Local MCP settings owned by envd. Paired clients read and replace them
//! through the hub; connecting an environment already grants shell access.
//!
//! File format: `{"mcpServers": {...}, "cachedTools": [...], "cachedRevisions": {...}}`.
//! A cached catalog is trusted only for servers whose revision still matches,
//! so hand edits trigger discovery instead of advertising stale tools.
use crate::mcp::{self, Entry, Manager};
use anyhow::{Context, Result, bail, ensure};
use futures::{StreamExt, stream};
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
    /// Results for servers that are off: shown in settings, never offered.
    checks: Checks,
}

type Checks = BTreeMap<String, Result<Vec<String>, String>>;

/// How a server starts, whether or not it is on.
fn connection(raw: &Value) -> Value {
    let mut raw = raw.clone();
    if let Some(fields) = raw.as_object_mut() {
        fields.remove("enabled");
    }
    raw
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
            state: RwLock::new(Snapshot { servers, manager: Arc::new(manager), checks: Checks::new() }),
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
            supports_disabled_save: true,
            path: self.path.as_ref().map(|p| p.display().to_string()),
        }
    }

    /// Apply atomically. Changed servers must start and list tools unless
    /// `allow_errors` is set. Refresh failures are reported, not fatal. Servers
    /// that are off are tested and stopped unless using `save_disabled`.
    pub async fn update(&self, mut change: LocalMcpUpdate) -> Result<LocalMcpConfig> {
        let path = self.path.clone().context(
            "This environment reads its MCP settings from standard input; edit them where envd is started",
        )?;
        let save_disabled = change.save_disabled.is_some();
        if let Some(save) = change.save_disabled.take() {
            ensure!(
                change.set.is_empty()
                    && change.remove.is_empty()
                    && change.refresh.is_empty()
                    && !change.allow_errors,
                "Cannot combine a disabled save with other MCP operations"
            );
            ensure!(
                !save.set.is_empty() && save.set.values().all(|raw| !mcp::enabled(raw)),
                "Expected disabled MCP servers"
            );
            change.set = save.set;
            change.remove = save.remove;
        }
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
        let checks = self.check_disabled(&servers, &old, &change.refresh, save_disabled).await;
        let failed = checks.iter().filter_map(|(name, r)| Some((name, r.as_ref().err()?)));
        if !change.allow_errors
            && let Some((name, error)) = manager
                .errors
                .iter()
                .chain(failed.filter(|(name, _)| {
                    old.servers.get(*name).map(connection) != servers.get(*name).map(connection)
                }))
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
        *self.state.write().unwrap() = Snapshot { servers, manager: manager.clone(), checks };
        close_new(&old.manager, &manager).await;
        Ok(self.config())
    }

    /// Test servers that are off when asked to or when they start differently.
    /// The others keep what is known, including from before they were turned off.
    async fn check_disabled(
        &self,
        servers: &Map<String, Value>,
        old: &Snapshot,
        refresh: &[String],
        save_disabled: bool,
    ) -> Checks {
        let mut checks = Checks::new();
        let mut jobs = Vec::new();
        for (name, raw) in servers.iter().filter(|(_, raw)| !mcp::enabled(raw)) {
            let changed = old.servers.get(name).map(connection) != Some(connection(raw));
            // Neither probe nor inherit stale tools/errors from a different connection.
            if changed && save_disabled {
                continue;
            }
            if changed || refresh.contains(name) {
                jobs.push(check(name.clone(), raw.clone(), self.wsl));
            } else if let Some(known) = old.checks.get(name) {
                checks.insert(name.clone(), known.clone());
            } else if let Some(e) = old.manager.errors.get(name) {
                checks.insert(name.clone(), Err(e.clone()));
            } else if old.manager.entries.contains_key(name) {
                let tools = old.manager.tools.iter().filter(|t| &t.server == name);
                checks.insert(name.clone(), Ok(tools.map(|t| t.name.clone()).collect()));
            }
        }
        checks.extend(stream::iter(jobs).buffered(4).collect::<Vec<_>>().await);
        checks
    }
}

/// Start a server once, list its tools and stop it again.
async fn check(name: String, raw: Value, wsl: Option<Uuid>) -> (String, Result<Vec<String>, String>) {
    let result = match mcp::parse(&name, &raw, wsl) {
        Ok(config) => mcp::probe(&name, &config, wsl).await,
        Err(e) => Err(format!("{e:#}")),
    };
    let result = match result {
        Ok((client, tools)) => {
            mcp::stop(client).await;
            Ok(tools.into_iter().map(|t| t.name).collect())
        }
        Err(e) => Err(e),
    };
    (name, result)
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
    // The hub limits this message. Beyond the budget only the count is sent.
    let mut budget = 512 << 10;
    snap.servers
        .iter()
        .map(|(name, raw)| {
            let check = snap.checks.get(name).filter(|_| !mcp::enabled(raw));
            let found = check.and_then(|r| r.as_ref().ok());
            let (state, error) = if !mcp::enabled(raw) {
                (LocalServerState::Off, check.and_then(|r| r.clone().err()))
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
                tools: found.map_or_else(|| m.tools.iter().filter(|t| &t.server == name).count(), Vec::len),
                error,
                tool_names: found.map(|names| {
                    let size: usize = names.iter().map(|n| n.len() * 2 + 8).sum();
                    if size > budget {
                        return vec![];
                    }
                    budget -= size;
                    names.clone()
                }),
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

#[cfg(test)]
mod disabled_save_tests {
    use super::*;

    #[tokio::test]
    async fn failed_edit_preserves_session_and_disabled_retry_never_launches() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("mcp.json");
        let doc = json!({"mcpServers":{"s":{"command":"original"}},"cachedTools":[]});
        let local = Local::open(&doc.to_string(), Some(path.clone()), None, true).await.unwrap();
        let original = local.manager();
        assert!(original.entries.contains_key("s"));
        assert!(local.config().supports_disabled_save);
        let marker = dir.path().join("started");
        let mut raw = if cfg!(windows) {
            json!({"command":"cmd.exe","args":["/d","/c","mkdir","started"]})
        } else {
            json!({"command":"mkdir","args":["started"]})
        };
        raw["cwd"] = json!(dir.path());
        let edit = serde_json::from_value(json!({"set":{"s":raw}})).unwrap();
        assert!(local.update(edit).await.is_err());
        assert!(Arc::ptr_eq(&original, &local.manager()));
        assert!(!path.exists());
        std::fs::remove_dir(&marker).unwrap(); // The first check really ran.

        raw["enabled"] = json!(false);
        let retry = serde_json::from_value(json!({"save_disabled":{"set":{"s":raw}}})).unwrap();
        let saved = local.update(retry).await.unwrap();
        assert!(!marker.exists());
        assert_eq!(saved.status[0].state, LocalServerState::Off);
        assert!(saved.status[0].tool_names.is_none() && saved.status[0].error.is_none());
        let reopened = Local::open(&std::fs::read_to_string(path).unwrap(), None, None, true).await.unwrap();
        assert_eq!(reopened.config().servers["s"], raw);
        assert!(!marker.exists());
    }

    #[tokio::test]
    async fn disabled_save_is_exclusive_and_legacy_fields_are_inert() {
        let legacy: LocalMcpConfig =
            serde_json::from_value(json!({"servers":{},"status":[],"writable":true})).unwrap();
        assert!(!legacy.supports_disabled_save);
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("mcp.json");
        let local = Local::open("", Some(path.clone()), None, true).await.unwrap();
        let mut change: LocalMcpUpdate = serde_json::from_value(
            json!({"save_disabled":{"set":{"s":{"command":"x","enabled":false}},"remove":["old"]}}),
        )
        .unwrap();
        assert!(change.set.is_empty() && change.remove.is_empty() && change.refresh.is_empty());
        change.refresh.push("s".into());
        assert!(local.update(change).await.is_err());
        for raw in [json!({"command":"x"}), json!({"enabled":false})] {
            let change = serde_json::from_value(json!({"save_disabled":{"set":{"s":raw}}})).unwrap();
            assert!(local.update(change).await.is_err());
        }
        assert!(!path.exists());
    }
}
