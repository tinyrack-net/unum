//! Session-private, process-local main inference snapshots. Never serialize the cache.
use agent_proto::instructions::Prompt;
use std::{
    collections::{HashSet, VecDeque},
    sync::Mutex,
    time::{Duration, Instant},
};
use uuid::Uuid;

const TTL: Duration = Duration::from_secs(1800);
const MAX_BYTES: usize = 4 * 1024 * 1024;
const MAX_COUNT: usize = 64;
struct Entry {
    session: Uuid,
    conversation: Uuid,
    at: Instant,
    bytes: usize,
    prompt: Prompt,
}
#[derive(Default)]
struct State {
    enabled: HashSet<Uuid>,
    entries: VecDeque<Entry>,
}
impl State {
    fn expire(&mut self) {
        self.entries.retain(|e| e.at.elapsed() < TTL);
    }
}
#[derive(Default)]
pub struct Cache(Mutex<State>);
impl Cache {
    pub fn set(&self, id: Uuid, on: bool) {
        let mut state = self.0.lock().unwrap();
        if on {
            state.enabled.insert(id);
        } else {
            state.enabled.remove(&id);
            state.entries.retain(|e| e.session != id);
        }
    }
    pub fn enabled(&self, id: Uuid) -> bool {
        self.0.lock().unwrap().enabled.contains(&id)
    }
    pub fn expire(&self) {
        self.0.lock().unwrap().expire();
    }
    pub fn record(&self, session: Uuid, conversation: Uuid, make: impl FnOnce() -> Prompt) {
        if !self.enabled(session) {
            return;
        }
        let prompt = make();
        let bytes = prompt.sections.iter().map(|s| s.text.capacity() + s.name.capacity()).sum::<usize>()
            + prompt.model.capacity()
            + prompt.project.as_ref().map_or(0, String::capacity);
        let mut state = self.0.lock().unwrap();
        if !state.enabled.contains(&session) {
            return;
        }
        state.expire();
        let entries = &mut state.entries;
        entries.retain(|e| (e.session, e.conversation) != (session, conversation));
        if bytes > MAX_BYTES {
            return;
        }
        let mut total = entries.iter().map(|e| e.bytes).sum::<usize>() + bytes;
        while entries.len() >= MAX_COUNT || total > MAX_BYTES {
            total -= entries.pop_front().unwrap().bytes;
        }
        entries.push_back(Entry { session, conversation, at: Instant::now(), bytes, prompt });
    }
    pub fn latest(&self, session: Uuid, conversation: Uuid) -> Option<Prompt> {
        let mut state = self.0.lock().unwrap();
        state.expire();
        state
            .entries
            .iter()
            .find(|e| (e.session, e.conversation) == (session, conversation))
            .map(|e| e.prompt.clone())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn sample(model: &str) -> Prompt {
        Prompt {
            sections: vec![],
            timestamp: 0,
            model: model.into(),
            project: None,
            characters: 0,
            tokens: 0,
        }
    }
    #[test]
    fn session_isolation_expiry_and_eviction() {
        let c = Cache::default();
        let a = Uuid::new_v4();
        let b = Uuid::new_v4();
        let id = Uuid::new_v4();
        c.record(a, id, || panic!("disabled"));
        c.set(a, true);
        c.set(b, true);
        c.record(a, id, || sample("one"));
        c.record(a, id, || sample("two"));
        assert_eq!(c.latest(a, id).unwrap().model, "two");
        assert!(c.latest(b, id).is_none());
        assert_eq!(c.0.lock().unwrap().entries.len(), 1);
        c.0.lock().unwrap().entries[0].at -= TTL;
        assert!(c.latest(a, id).is_none());
        c.record(a, id, || sample("old"));
        for _ in 0..MAX_COUNT {
            c.record(b, Uuid::new_v4(), || sample("x"));
        }
        assert!(c.latest(a, id).is_none());
        c.record(a, id, || sample(&"x".repeat(MAX_BYTES)));
        assert_eq!(c.0.lock().unwrap().entries.len(), 1);
        c.set(a, false);
        c.set(a, true);
        assert!(c.latest(a, id).is_none());
    }
}
