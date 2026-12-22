//! Live envd connections.

use std::{
    collections::HashMap,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

use anyhow::{Result, bail};
use tokio::sync::{mpsc, oneshot};
use unum_proto::envd::{Hello, HubToEnvd, LocalServer, LocalTool, Op, OpResult};
use uuid::Uuid;

/// Tools and server states as last advertised by envd.
#[derive(Clone, Default)]
pub struct Catalog {
    pub tools: Vec<LocalTool>,
    pub servers: Vec<LocalServer>,
}

pub struct Conn {
    pub generation: u64,
    /// Replaced together with the catalog so earlier approvals never reach new tools.
    pub mcp_session: Mutex<Uuid>,
    pub catalog: Mutex<Catalog>,
    pub hello: Hello,
    tx: mpsc::Sender<HubToEnvd>,
    pending: Mutex<HashMap<Uuid, oneshot::Sender<OpResult>>>,
}

// Dropping the caller (including chat cancellation) must release its pending slot.
struct Pending<'a> {
    conn: &'a Conn,
    id: Uuid,
    cancel_mcp: bool,
}
impl Drop for Pending<'_> {
    fn drop(&mut self) {
        if self.conn.pending.lock().unwrap().remove(&self.id).is_some() && self.cancel_mcp {
            let _ = self.conn.tx.try_send(HubToEnvd::CancelMcp { id: self.id });
        }
    }
}

impl Conn {
    pub async fn call(&self, op: Op, timeout: Duration) -> Result<OpResult> {
        let id = Uuid::new_v4();
        let (tx, rx) = oneshot::channel();
        let mut pending = Pending { conn: self, id, cancel_mcp: false };
        let mcp = matches!(op, Op::McpCall { .. });
        self.pending.lock().unwrap().insert(id, tx);
        if self.tx.send(HubToEnvd::Request { id, op }).await.is_err() {
            self.pending.lock().unwrap().remove(&id);
            bail!("environment disconnected");
        }
        pending.cancel_mcp = mcp;
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(result)) => Ok(result),
            Ok(Err(_)) => bail!("environment disconnected while running the operation"),
            Err(_) => {
                bail!("no response from the environment within {}s", timeout.as_secs())
            }
        }
    }

    pub fn catalog(&self) -> Catalog {
        self.catalog.lock().unwrap().clone()
    }

    pub fn replace_catalog(&self, catalog: Catalog) {
        let mut session = self.mcp_session.lock().unwrap();
        *self.catalog.lock().unwrap() = catalog;
        *session = Uuid::new_v4();
    }

    pub fn complete(&self, id: Uuid, result: OpResult) {
        if let Some(tx) = self.pending.lock().unwrap().remove(&id) {
            let _ = tx.send(result);
        }
    }
}

#[derive(Default)]
pub struct Conns {
    pub(super) on_change: std::sync::OnceLock<Box<dyn Fn() + Send + Sync>>,
    conns: Mutex<HashMap<String, Arc<Conn>>>,
    next_generation: AtomicU64,
}

impl Conns {
    pub(super) fn changed(&self) {
        if let Some(notify) = self.on_change.get() {
            notify();
        }
    }

    pub fn get(&self, name: &str) -> Option<Arc<Conn>> {
        self.conns.lock().unwrap().get(name).cloned()
    }

    pub fn register(&self, name: &str, hello: Hello, tx: mpsc::Sender<HubToEnvd>) -> Arc<Conn> {
        let conn = Arc::new(Conn {
            mcp_session: Mutex::new(Uuid::new_v4()),
            catalog: Mutex::new(Catalog { tools: hello.mcp.clone(), servers: hello.mcp_servers.clone() }),
            generation: self.next_generation.fetch_add(1, Ordering::Relaxed),
            hello,
            tx,
            pending: Mutex::new(HashMap::new()),
        });
        self.conns.lock().unwrap().insert(name.to_string(), conn.clone());
        self.changed();
        conn
    }

    /// Removes the connection unless a newer one already replaced it.
    pub fn unregister(&self, name: &str, generation: u64) {
        let mut conns = self.conns.lock().unwrap();
        if conns.get(name).is_some_and(|c| c.generation == generation) {
            conns.remove(name);
            drop(conns);
            self.changed();
        }
    }

    pub fn forget(&self, name: &str) {
        self.conns.lock().unwrap().remove(name);
    }

    pub async fn wait_connected(&self, name: &str, timeout: Duration) -> Option<Arc<Conn>> {
        let deadline = Instant::now() + timeout;
        loop {
            if let Some(c) = self.get(name) {
                return Some(c);
            }
            if Instant::now() >= deadline {
                return None;
            }
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
    }
}
