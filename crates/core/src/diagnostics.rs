//! Login-scoped developer grants. Never retain prompt contents.
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};
use uuid::Uuid;

type Grants = HashMap<(Uuid, Uuid), tokio::sync::watch::Sender<()>>;

#[derive(Clone)]
pub struct Diagnostics {
    owner: Uuid,
    enabled: Arc<Mutex<Grants>>,
}
impl Default for Diagnostics {
    fn default() -> Self {
        Self { owner: crate::PRIMARY, enabled: Default::default() }
    }
}
impl Diagnostics {
    pub(crate) fn scoped(&self, owner: Uuid) -> Self {
        Self { owner, enabled: self.enabled.clone() }
    }
    pub fn set(&self, id: Uuid, on: bool) {
        let mut enabled = self.enabled.lock().unwrap();
        if on {
            enabled.entry((self.owner, id)).or_insert_with(|| tokio::sync::watch::channel(()).0);
        } else {
            enabled.remove(&(self.owner, id));
        }
    }
    // Removing this session drops its sender even if diagnostics are immediately re-enabled.
    pub fn watch(&self, id: Uuid) -> Option<tokio::sync::watch::Receiver<()>> {
        Some(self.enabled.lock().unwrap().get(&(self.owner, id))?.subscribe())
    }
    pub fn enabled(&self, id: Uuid) -> bool {
        self.enabled.lock().unwrap().contains_key(&(self.owner, id))
    }
    pub(crate) fn clear(&self) {
        self.enabled.lock().unwrap().retain(|(owner, _), _| *owner != self.owner);
    }
}

#[test]
fn previews_are_scoped() {
    let a = Diagnostics::default();
    let b = a.scoped(Uuid::new_v4());
    let id = Uuid::new_v4();
    a.set(id, true);
    assert!(!b.enabled(id));
    b.set(id, true);
    let lease = a.watch(id).unwrap();
    a.clear();
    assert!(lease.has_changed().is_err());
    assert!(!a.enabled(id) && b.enabled(id));
}
