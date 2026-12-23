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
use tokio::sync::{mpsc, oneshot, watch};
use unum_proto::envd::{Hello, HubToEnvd, LocalServer, LocalTool, Op, OpResult};
use uuid::Uuid;

/// Tools and server states as last advertised by envd.
#[derive(Clone, Default)]
pub struct Catalog {
    pub tools: Vec<LocalTool>,
    pub servers: Vec<LocalServer>,
}

pub struct Conn {
    pub closed: watch::Sender<bool>,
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
        let mut closed = self.closed.subscribe();
        tokio::select! {
            biased;
            _ = closed.wait_for(|v| *v) => bail!("environment disconnected"),
            result = self.request(op, timeout) => result,
        }
    }

    async fn request(&self, op: Op, timeout: Duration) -> Result<OpResult> {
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

struct OwnerConnections {
    active: watch::Sender<bool>,
    live: HashMap<String, Arc<Conn>>,
    handles: usize,
}

#[derive(Default)]
struct Manager {
    on_change: std::sync::OnceLock<Box<dyn Fn(Uuid) + Send + Sync>>,
    owners: Mutex<HashMap<Uuid, OwnerConnections>>,
    next_generation: AtomicU64,
}

pub struct Conns {
    shared: Arc<Manager>,
    owner: Uuid,
    active: watch::Sender<bool>,
}

impl Conns {
    pub fn new(owner: Uuid) -> Self {
        Self::handle(Arc::default(), owner)
    }

    pub fn scoped(&self, owner: Uuid) -> Self {
        Self::handle(self.shared.clone(), owner)
    }

    fn handle(shared: Arc<Manager>, owner: Uuid) -> Self {
        let active = {
            let mut owners = shared.owners.lock().unwrap();
            let entry = owners.entry(owner).or_insert_with(|| OwnerConnections {
                active: watch::channel(true).0,
                live: HashMap::new(),
                handles: 0,
            });
            entry.handles += 1;
            entry.active.clone()
        };
        Self { shared, owner, active }
    }

    pub fn on_change(&self, notify: impl Fn(Uuid) + Send + Sync + 'static) {
        assert!(self.shared.on_change.set(Box::new(notify)).is_ok());
    }

    pub fn changed(&self) {
        if let Some(notify) = self.shared.on_change.get() {
            notify(self.owner);
        }
    }

    pub fn subscribe(&self) -> watch::Receiver<bool> {
        self.active.subscribe()
    }

    pub fn is_active(&self) -> bool {
        *self.active.borrow()
    }

    pub fn set_active(&self, active: bool) {
        let mut owners = self.shared.owners.lock().unwrap();
        if self.is_active() == active {
            return;
        }
        self.active.send_replace(active);
        if !active {
            for (_, conn) in owners.get_mut(&self.owner).unwrap().live.drain() {
                conn.closed.send_replace(true);
            }
        }
        drop(owners);
        self.changed();
    }

    pub fn get(&self, name: &str) -> Option<Arc<Conn>> {
        self.shared.owners.lock().unwrap()[&self.owner].live.get(name).cloned()
    }

    pub fn register(
        &self,
        name: &str,
        hello: Hello,
        tx: mpsc::Sender<HubToEnvd>,
        active: &watch::Receiver<bool>,
    ) -> Result<Arc<Conn>> {
        let conn = Arc::new(Conn {
            closed: watch::channel(false).0,
            mcp_session: Mutex::new(Uuid::new_v4()),
            catalog: Mutex::new(Catalog { tools: hello.mcp.clone(), servers: hello.mcp_servers.clone() }),
            generation: self.shared.next_generation.fetch_add(1, Ordering::Relaxed),
            hello,
            tx,
            pending: Mutex::new(HashMap::new()),
        });
        // Check the handshake epoch under the same lock as suspension, including
        // a disable/re-enable while waiting for hello or database validation.
        let mut owners = self.shared.owners.lock().unwrap();
        if !self.is_active() || active.has_changed()? {
            bail!("inactive account");
        }
        if let Some(old) = owners.get_mut(&self.owner).unwrap().live.insert(name.into(), conn.clone()) {
            old.closed.send_replace(true);
        }
        drop(owners);
        self.changed();
        Ok(conn)
    }

    pub fn unregister(&self, name: &str, generation: u64) {
        let mut owners = self.shared.owners.lock().unwrap();
        let live = &mut owners.get_mut(&self.owner).unwrap().live;
        if live.get(name).is_some_and(|c| c.generation == generation) {
            live.remove(name).unwrap().closed.send_replace(true);
            drop(owners);
            self.changed();
        }
    }

    pub fn forget(&self, name: &str) {
        if let Some(conn) = self.shared.owners.lock().unwrap().get_mut(&self.owner).unwrap().live.remove(name)
        {
            conn.closed.send_replace(true);
        }
    }

    pub async fn wait_connected(&self, name: &str, timeout: Duration) -> Option<Arc<Conn>> {
        let mut active = self.subscribe();
        if !*active.borrow() {
            return None;
        }
        let deadline = Instant::now() + timeout;
        loop {
            if let Some(c) = self.get(name) {
                return Some(c);
            }
            if Instant::now() >= deadline {
                return None;
            }
            tokio::select! {
                _ = active.changed() => return None,
                _ = tokio::time::sleep(Duration::from_millis(200)) => (),
            }
        }
    }
}

// An idle owner has no channel or registry entry. Disabled owners keep only
// the suspension marker so reconnect attempts fail until explicit reactivation.
impl Drop for Conns {
    fn drop(&mut self) {
        let mut owners = self.shared.owners.lock().unwrap();
        let entry = owners.get_mut(&self.owner).expect("registered handle");
        entry.handles -= 1;
        if entry.handles == 0 && entry.live.is_empty() && self.is_active() {
            owners.remove(&self.owner);
        }
    }
}
#[test]
fn idle_owners_do_not_retain_connection_managers() {
    let root = Conns::new(Uuid::new_v4());
    for _ in 0..1000 {
        let id = Uuid::new_v4();
        let handle = root.scoped(id);
        let sibling = root.scoped(id);
        drop(handle);
        assert!(sibling.is_active());
    }
    assert_eq!(root.shared.owners.lock().unwrap().len(), 1);
}
