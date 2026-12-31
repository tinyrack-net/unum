//! Live activity mapping, enrollment, and bounded push dispatch.
pub(crate) mod broker;
pub(in crate::connect) mod dispatch;
pub(in crate::connect) mod enroll;
pub(crate) mod jwe;
pub(crate) mod listener;

use unum_proto::{
    client::{ActivityEvent, ActivityNotification, ConversationActivity, ConversationState, TurnOutcome},
    connect::ConnectPushEvent,
};
use uuid::Uuid;

use crate::store::connect::ConnectDevice;

/// Allocate once per logical delivery. Retries retain this ID and original deadline.
pub(crate) struct Delivery {
    event_id: Uuid,
    issued_at: u64,
    expires_at: u64,
}

impl Delivery {
    pub(crate) fn new(issued_at: u64, expires_at: u64) -> Self {
        Self { event_id: Uuid::new_v4(), issued_at, expires_at }
    }

    /// `active` is the account's currently active session record, never an invite.
    /// `previous` is the pre-change stream baseline; `current` is the latest known state.
    pub(crate) fn map(
        &self,
        server_id: Uuid,
        account_id: Uuid,
        active: Option<&ConnectDevice>,
        previous: Option<&ConversationActivity>,
        current: &ConversationActivity,
        change: &ActivityEvent,
        now: u64,
    ) -> Option<ConnectPushEvent> {
        let device = active.filter(|d| d.push)?;
        self.map_session(server_id, account_id, device.session, previous, current, change, now)
    }

    fn map_session(
        &self,
        server_id: Uuid,
        account_id: Uuid,
        session_id: Uuid,
        previous: Option<&ConversationActivity>,
        current: &ConversationActivity,
        change: &ActivityEvent,
        now: u64,
    ) -> Option<ConnectPushEvent> {
        let ActivityEvent::Changed { activity, notify: Some(event), elapsed_ms } = change else {
            return None;
        };
        let old = previous?;
        if !(self.issued_at..self.expires_at).contains(&now)
            || activity != current
            || old.id != activity.id
            || old.revision >= activity.revision
        {
            return None;
        }
        let new_unread = activity.result_seq > activity.read_seq && activity.result_seq > old.result_seq;
        let eligible = match event {
            ActivityNotification::Completed => new_unread && activity.outcome == Some(TurnOutcome::Completed),
            ActivityNotification::Failed => new_unread && activity.outcome == Some(TurnOutcome::Failed),
            ActivityNotification::Waiting => {
                activity.state == ConversationState::Waiting && old.state != ConversationState::Waiting
            }
        };
        eligible.then_some(ConnectPushEvent {
            v: 1,
            event_id: self.event_id,
            server_id,
            account_id,
            session_id,
            conversation_id: activity.id,
            revision: activity.revision,
            event: *event,
            elapsed_ms: *elapsed_ms,
            issued_at: self.issued_at,
            expires_at: self.expires_at,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ActivityNotification::*;
    use unum_proto::client::ResourceVersions;

    fn make_device() -> ConnectDevice {
        ConnectDevice {
            session: Uuid::new_v4(),
            push: true,
            remote: false,
            name: "private".into(),
            fingerprint: "private".into(),
        }
    }
    fn baseline() -> ConversationActivity {
        ConversationActivity {
            id: Uuid::new_v4(),
            revision: 5,
            state: ConversationState::Running,
            ..Default::default()
        }
    }
    fn changed(activity: ConversationActivity, event: ActivityNotification) -> ActivityEvent {
        ActivityEvent::Changed { activity, notify: Some(event), elapsed_ms: Some(1234) }
    }

    #[test]
    fn unread_results_are_content_free_and_retry_stable() {
        let old = baseline();
        let device = make_device();
        let server = Uuid::new_v4();
        let owner = Uuid::new_v4();
        for (event, outcome, name) in
            [(Completed, TurnOutcome::Completed, "completed"), (Failed, TurnOutcome::Failed, "failed")]
        {
            let delivery = Delivery::new(1700000000, 1700000060);
            let a = ConversationActivity {
                revision: 6,
                state: ConversationState::Idle,
                result_seq: 1,
                outcome: Some(outcome),
                ..old
            };
            let send = |activity, now| {
                delivery.map(
                    server,
                    owner,
                    Some(&device),
                    Some(&old),
                    &activity,
                    &changed(activity, event),
                    now,
                )
            };
            let first = send(a, 1700000000).unwrap();
            assert_eq!(send(a, 1700000059), Some(first.clone()));
            assert_eq!(first.event_id.get_version(), Some(uuid::Version::Random));
            assert_eq!(
                serde_json::to_value(&first).unwrap(),
                serde_json::json!({"v":1,"event_id":first.event_id,"server_id":server,"account_id":owner,"session_id":device.session,"conversation_id":a.id,"revision":6,"event":name,"elapsed_ms":1234,"issued_at":1700000000,"expires_at":1700000060})
            );
            assert!(send(a, 1700000060).is_none());
            assert!(send(ConversationActivity { read_seq: 1, ..a }, 1700000001).is_none());
            assert!(send(ConversationActivity { outcome: None, ..a }, 1700000001).is_none());
        }
    }

    #[test]
    fn waiting_requires_live_transition_and_active_approved_device() {
        let old = baseline();
        let device = make_device();
        let delivery = Delivery::new(10, 20);
        let a = ConversationActivity { revision: 6, state: ConversationState::Waiting, ..old };
        let event = changed(a, Waiting);
        let send = |target: Option<&ConnectDevice>,
                    previous: Option<&ConversationActivity>,
                    current: &ConversationActivity,
                    e: &ActivityEvent| {
            delivery.map(Uuid::new_v4(), Uuid::new_v4(), target, previous, current, e, 11)
        };
        let target = Some(&device);
        let prev = Some(&old);
        assert_eq!(send(target, prev, &a, &event).unwrap().event, Waiting);
        assert!(send(None, prev, &a, &event).is_none());
        assert!(send(Some(&ConnectDevice { push: false, ..make_device() }), prev, &a, &event).is_none());
        let running = ConversationActivity { revision: 7, ..old };
        assert!(send(target, prev, &running, &changed(running, Waiting)).is_none());
        assert!(send(target, prev, &running, &event).is_none());
        assert!(send(target, None, &a, &event).is_none());
        assert!(send(target, Some(&a), &a, &event).is_none());
        assert!(
            send(target, prev, &a, &ActivityEvent::Changed { activity: a, notify: None, elapsed_ms: None })
                .is_none()
        );
        let resources = ResourceVersions {
            instance_id: Uuid::new_v4(),
            projects: 0,
            conversations: 0,
            collections: Default::default(),
            file_conversation: None,
        };
        assert!(
            send(target, prev, &a, &ActivityEvent::Snapshot { activities: vec![a], resources }).is_none()
        );
    }
}
