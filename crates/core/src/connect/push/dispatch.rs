//! One call per live change, never replay the batch (even after cancellation).
//! The owner-scoped listener maintains the baseline: replace on snapshot/resync,
//! clear on removal/lag, advance even on silent changes. Capture the old value
//! before advancing. Keep consuming while dispatch runs so `current` sees reads,
//! removals and newer revisions. Return None when the stream is unreliable.

use super::{Delivery, jwe::DevicePushKey};
use crate::{
    connect::{
        ServerIdentity,
        relay::push::{Binding, Failure},
    },
    store::{
        Store,
        connect::{ConnectDevice, delivery::DeliveryProtector},
        now,
    },
};
use futures::future::join_all;
use std::{collections::HashSet, time::Duration};
use unum_proto::client::{ActivityEvent, ConversationActivity};
use uuid::Uuid;

/// All inputs come from the same account's server-side listener. Supply the
/// original Unix-second window, not a fresh TTL when a worker starts.
pub(crate) struct Change<'a> {
    pub(crate) previous: Option<&'a ConversationActivity>,
    pub(crate) event: &'a ActivityEvent,
    pub(crate) issued_at: u64,
    pub(crate) expires_at: u64,
}

impl Change<'_> {
    pub(super) async fn dispatch_subscriptions(
        &self,
        store: &Store,
        identity: &ServerIdentity,
        protector: &DeliveryProtector,
        candidates: &[super::broker::Target],
        current: impl Fn(Uuid) -> Option<ConversationActivity> + Sync,
    ) {
        let ActivityEvent::Changed { activity, notify: Some(_), .. } = self.event else { return };
        let Some(old) = self.previous else { return };
        if !identity.post_pair_push_enabled() {
            return;
        }
        let Some(relay) = identity.active_relay() else { return };
        let server = identity.server_id;
        let owner = store.db.owner;
        let current = &current;
        join_all(candidates.iter().map(|target| async move {
            let Ok(Some((key, ticket, deadline))) = target.load(store, server, protector).await else {
                return;
            };
            let expires = self.expires_at.min(deadline);
            let delivery = Delivery::new(self.issued_at, expires);
            let Some(latest) = current(activity.id) else { return };
            let Some(event) =
                delivery.map_session((server, owner), target.session, Some(old), &latest, self.event, now())
            else {
                return;
            };
            let Ok(jwe) =
                DevicePushKey::new(server, owner, target.session, &key).and_then(|key| key.encrypt(&event))
            else {
                return;
            };
            let request = relay
                .broker_request(reqwest::Method::POST, server, target.device)
                .json(&serde_json::json!({"ticket":ticket,"jwe":jwe,"expiresAt":expires}));
            // A send is one-shot, including disconnects, 429 and malformed replies.
            if now() < expires && identity.post_pair_push_enabled() {
                let _accepted =
                    request.send().await.is_ok_and(|r| r.status() == reqwest::StatusCode::NO_CONTENT);
            }
        }))
        .await;
    }

    /// Pass the owner-scoped store, registration protector and a bounded list of
    /// candidate devices active at change time. Candidates are hints, not grants.
    /// `current` reads the latest committed activity for this owner synchronously.
    /// No listener lock may be held across dispatch. Failures are target-local.
    pub(crate) async fn dispatch(
        &self,
        store: &Store,
        identity: &ServerIdentity,
        protector: &DeliveryProtector,
        candidates: &[ConnectDevice],
        current: impl Fn(Uuid) -> Option<ConversationActivity> + Sync,
    ) {
        let ActivityEvent::Changed { activity, notify: Some(_), .. } = self.event else {
            return;
        };
        let Some(old) = self.previous else { return };
        let owner = store.db.owner;
        let server = identity.server_id;
        if owner.is_nil()
            || old.id != activity.id
            || old.revision >= activity.revision
            || !(self.issued_at..self.expires_at).contains(&now())
        {
            return;
        }
        let Some(relay) = identity.push_relay() else { return };
        let mut seen = HashSet::new();
        let targets = candidates.iter().filter(|d| d.push && seen.insert(d.session));
        let (relay, current) = (&relay, &current);
        join_all(targets.map(|target| async move {
            let delivery = Delivery::new(self.issued_at, self.expires_at);
            let session = target.session;
            let fingerprint = &target.fingerprint;
            let mut bound = None;
            loop {
                if !(delivery.issued_at..delivery.expires_at).contains(&now()) {
                    return;
                }
                let result = {
                    let Ok(Some(active)) = store.connect_device(session, fingerprint).await else { return };
                    if !active.push {
                        return;
                    }
                    // This second lookup also checks live push permission and
                    // authenticates the sealed key against the complete binding.
                    let Ok(Some(record)) =
                        store.load_connect_delivery(session, fingerprint, server, protector).await
                    else {
                        return;
                    };
                    if *bound.get_or_insert(record.device_id) != record.device_id {
                        return;
                    }
                    let Some(latest) = current(activity.id) else { return };
                    let Some(event) =
                        delivery.map((server, owner), Some(&active), Some(old), &latest, self.event, now())
                    else {
                        return;
                    };
                    let Ok(key) = DevicePushKey::new(server, owner, session, &record.push_key.0) else {
                        return;
                    };
                    let binding = Binding { server, session, device: record.device_id };
                    if !identity.registration_allows_push() {
                        return;
                    }
                    relay.send(binding, &active, &key, &event).await
                };
                let Some(delay) = retry_delay(result, now(), delivery.expires_at) else { return };
                tokio::time::sleep(delay).await;
            }
        }))
        .await;
    }
}

fn retry_delay(result: Result<(), Failure>, now: u64, expires: u64) -> Option<Duration> {
    let Err(Failure::RetryAfter(seconds)) = result else { return None };
    (seconds > 0 && now.checked_add(seconds)? < expires).then(|| Duration::from_secs(seconds))
}

#[cfg(test)]
mod tests {
    use super::*;
    use unum_proto::client::{ActivityNotification, ConversationState};

    #[test]
    fn retry_is_explicit_and_strictly_before_expiry() {
        let delay = |s| retry_delay(Err(Failure::RetryAfter(s)), 10, 15);
        assert_eq!(delay(4), Some(Duration::from_secs(4)));
        for s in [0, 5, 6, u64::MAX] {
            assert_eq!(delay(s), None);
        }
        for result in
            [Ok(()), Err(Failure::Uncertain), Err(Failure::Denied), Err(Failure::Gone), Err(Failure::Expired)]
        {
            assert_eq!(retry_delay(result, 10, 15), None);
        }
    }

    #[test]
    fn retry_requires_unchanged_activity_and_live_permission() {
        let old = ConversationActivity {
            id: Uuid::new_v4(),
            revision: 1,
            state: ConversationState::Running,
            ..Default::default()
        };
        let activity = ConversationActivity { revision: 2, state: ConversationState::Waiting, ..old };
        let event = ActivityEvent::Changed {
            activity,
            notify: Some(ActivityNotification::Waiting),
            elapsed_ms: None,
        };
        let mut device = ConnectDevice {
            session: Uuid::new_v4(),
            fingerprint: String::new(),
            name: String::new(),
            push: true,
            remote: false,
        };
        let owner = Uuid::new_v4();
        let server = Uuid::new_v4();
        let map = |d: &Delivery, active: &ConnectDevice, latest: &ConversationActivity| {
            d.map((server, owner), Some(active), Some(&old), latest, &event, 11)
        };
        let first = Delivery::new(10, 15);
        let sent = map(&first, &device, &activity).unwrap();
        assert_eq!(map(&first, &device, &activity).unwrap(), sent);
        assert!(map(&first, &device, &ConversationActivity { revision: 3, ..activity }).is_none());
        device.push = false;
        assert!(map(&first, &device, &activity).is_none());
        device.push = true;
        device.session = Uuid::new_v4();
        let other = map(&Delivery::new(10, 15), &device, &activity).unwrap();
        assert_ne!(other.event_id, sent.event_id);
        assert_ne!(other.session_id, sent.session_id);
    }
}
