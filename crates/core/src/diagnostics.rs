//! Sessions allowed to request a fresh preview. Never retain prompt contents.
use std::{collections::HashSet, sync::Mutex};
use uuid::Uuid;

#[derive(Default)]
pub struct Diagnostics(Mutex<HashSet<Uuid>>);
impl Diagnostics {
    pub fn set(&self, id: Uuid, on: bool) {
        let mut enabled = self.0.lock().unwrap();
        if on {
            enabled.insert(id);
        } else {
            enabled.remove(&id);
        }
    }
    pub fn enabled(&self, id: Uuid) -> bool {
        self.0.lock().unwrap().contains(&id)
    }
}
