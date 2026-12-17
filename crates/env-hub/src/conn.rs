//! Live envd connections.

use std::{
    collections::HashMap,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

use agent_proto::envd::{Hello, HubToEnvd, Op, OpResult};
use anyhow::{Result, bail};
use tokio::sync::{mpsc, oneshot};
use uuid::Uuid;

pub struct Conn {
    pub generation: u64,
    pub hello: Hello,
    tx: mpsc::Sender<HubToEnvd>,
    pending: Mutex<HashMap<Uuid, oneshot::Sender<OpResult>>>,
}

impl Conn {
    pub async fn call(&self, op: Op, timeout: Duration) -> Result<OpResult> {
        let id = Uuid::new_v4();
        let (tx, rx) = oneshot::channel();
        self.pending.lock().unwrap().insert(id, tx);
        if self.tx.send(HubToEnvd::Request { id, op }).await.is_err() {
            self.pending.lock().unwrap().remove(&id);
            bail!("environment disconnected");
        }
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(result)) => Ok(result),
            Ok(Err(_)) => bail!("environment disconnected while running the operation"),
            Err(_) => {
                self.pending.lock().unwrap().remove(&id);
                bail!(
                    "no response from the environment within {}s",
                    timeout.as_secs()
                )
            }
        }
    }

    pub fn complete(&self, id: Uuid, result: OpResult) {
        if let Some(tx) = self.pending.lock().unwrap().remove(&id) {
            let _ = tx.send(result);
        }
    }
}

#[derive(Default)]
struct Health {
    /// When the environment was last seen without a connection.
    down_since: Option<Instant>,
    /// Automatic repair attempts since the last successful connection.
    attempts: u32,
}

#[derive(Default)]
pub struct Conns {
    conns: Mutex<HashMap<String, Arc<Conn>>>,
    health: Mutex<HashMap<String, Health>>,
    next_generation: AtomicU64,
}

impl Conns {
    pub fn get(&self, name: &str) -> Option<Arc<Conn>> {
        self.conns.lock().unwrap().get(name).cloned()
    }

    pub fn register(&self, name: &str, hello: Hello, tx: mpsc::Sender<HubToEnvd>) -> Arc<Conn> {
        let conn = Arc::new(Conn {
            generation: self.next_generation.fetch_add(1, Ordering::Relaxed),
            hello,
            tx,
            pending: Mutex::new(HashMap::new()),
        });
        self.conns
            .lock()
            .unwrap()
            .insert(name.to_string(), conn.clone());
        self.health
            .lock()
            .unwrap()
            .insert(name.to_string(), Health::default());
        conn
    }

    /// Removes the connection unless a newer one already replaced it.
    pub fn unregister(&self, name: &str, generation: u64) {
        let mut conns = self.conns.lock().unwrap();
        if conns.get(name).is_some_and(|c| c.generation == generation) {
            conns.remove(name);
            self.mark_down(name);
        }
    }

    pub fn mark_down(&self, name: &str) {
        self.health
            .lock()
            .unwrap()
            .entry(name.to_string())
            .or_default()
            .down_since
            .get_or_insert_with(Instant::now);
    }

    pub fn ever_connected(&self, name: &str) -> bool {
        self.health
            .lock()
            .unwrap()
            .get(name)
            .is_some_and(|h| h.attempts > 0 || h.down_since.is_some())
            && self.get(name).is_none()
    }

    /// Returns how long the environment has been down and how many automatic
    /// repairs were attempted, if it is down.
    pub fn downtime(&self, name: &str) -> Option<(Duration, u32)> {
        if self.get(name).is_some() {
            return None;
        }
        let health = self.health.lock().unwrap();
        let h = health.get(name)?;
        Some((h.down_since?.elapsed(), h.attempts))
    }

    pub fn record_attempt(&self, name: &str) {
        let mut health = self.health.lock().unwrap();
        let h = health.entry(name.to_string()).or_default();
        h.attempts += 1;
        h.down_since = Some(Instant::now());
    }

    pub fn forget(&self, name: &str) {
        self.conns.lock().unwrap().remove(name);
        self.health.lock().unwrap().remove(name);
    }

    pub async fn wait_connected(&self, name: &str, timeout: Duration) -> Option<Arc<Conn>> {
        self.wait_reconnected(name, None, timeout).await
    }

    /// Waits for a connection other than generation `old`.
    pub async fn wait_reconnected(
        &self,
        name: &str,
        old: Option<u64>,
        timeout: Duration,
    ) -> Option<Arc<Conn>> {
        let deadline = Instant::now() + timeout;
        loop {
            if let Some(c) = self.get(name)
                && Some(c.generation) != old
            {
                return Some(c);
            }
            if Instant::now() >= deadline {
                return None;
            }
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
    }
}
