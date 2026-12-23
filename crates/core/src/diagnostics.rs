//! Sessions allowed to request a fresh preview. Never retain prompt contents.
use std::{
    collections::HashSet,
    sync::{Arc, Mutex},
};
use uuid::Uuid;

#[derive(Clone)]
pub struct Diagnostics {
    owner: Uuid,
    enabled: Arc<Mutex<HashSet<(Uuid, Uuid)>>>,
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
            enabled.insert((self.owner, id));
        } else {
            enabled.remove(&(self.owner, id));
        }
    }
    pub fn enabled(&self, id: Uuid) -> bool {
        self.enabled.lock().unwrap().contains(&(self.owner, id))
    }
    pub(crate) fn clear(&self) {
        self.enabled.lock().unwrap().retain(|(owner, _)| *owner != self.owner);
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
    a.clear();
    assert!(!a.enabled(id) && b.enabled(id));
}
