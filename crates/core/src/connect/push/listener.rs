//! Live only. One owned task polls discovery, subscriptions and deliveries;
//! dropping a stream also drops every retry from its snapshot generation.
use super::{broker, dispatch::Change};
use crate::{
    chat::Conversations,
    connect::ServerIdentity,
    store::{
        Store,
        connect::{ConnectDevice, delivery::DeliveryProtector},
        now,
    },
};
use anyhow::Result;
use futures::{
    StreamExt,
    future::{AbortHandle, Abortable, abortable},
    stream::FuturesUnordered,
};
use sqlx::Row;
use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
    time::Duration,
};
use tokio::{
    sync::{Semaphore, broadcast},
    task::JoinHandle,
    time::{sleep, timeout},
};
use unum_proto::client::{ActivityEvent, ConversationActivity};
use uuid::Uuid;

const REFRESH: Duration = Duration::from_secs(5);
const TTL: Duration = Duration::from_secs(60);
const MAX_CHANGES: usize = 16;
const TARGET_BATCH: usize = 16;

#[must_use = "retain for the server lifetime"]
pub(crate) struct Listener(JoinHandle<()>);

impl Drop for Listener {
    fn drop(&mut self) {
        self.0.abort();
    }
}

impl Listener {
    pub(crate) async fn shutdown(mut self) {
        self.0.abort();
        let _ = (&mut self.0).await;
    }
}

/// Call once after recovery, with the live runtime manager and enrollment protector.
pub(crate) fn start(
    store: &Store,
    chats: &Conversations,
    identity: Arc<ServerIdentity>,
    protector: Arc<DeliveryProtector>,
) -> Option<Listener> {
    identity.active_relay()?;
    let chats = chats.scoped(store.db.owner);
    let store = store.clone();
    Some(Listener(tokio::spawn(async move {
        let maintenance = broker::maintain(&store, &identity);
        tokio::pin!(maintenance);
        let slots = Semaphore::new(MAX_CHANGES);
        let snapshots = Semaphore::new(4);
        let mut active = HashMap::<Uuid, AbortHandle>::new();
        let mut streams = FuturesUnordered::new();
        let mut tick = tokio::time::interval(REFRESH);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            // Keep consuming reads and removals even during a slow discovery query.
            let scan = async {
                tick.tick().await;
                timeout(REFRESH, owners(&store, identity.server_id)).await
            };
            tokio::pin!(scan);
            let wanted = loop {
                tokio::select! {
                    _ = &mut maintenance => return,
                    result = &mut scan => break result.ok().and_then(|r| r.ok()).unwrap_or_default(),
                    Some(done) = streams.next(), if !streams.is_empty() => {
                        if let Ok(id) = done { active.remove(&id); }
                    }
                }
            };
            active.retain(|id, handle| {
                if wanted.contains(id) {
                    return true;
                }
                handle.abort();
                false
            });
            for id in wanted {
                active.entry(id).or_insert_with(|| {
                    let owner = listen(store.scoped(id), &chats, &identity, &protector, &slots, &snapshots);
                    let (stream, handle) = abortable(async move {
                        owner.await;
                        id
                    });
                    streams.push(stream);
                    handle
                });
            }
        }
    })))
}

// Global discovery projects only owner IDs. Never carry registration material
// or authority from that scan into the per-change candidate query.
macro_rules! live {
    () => {
        " FROM connect_devices d
    JOIN sessions s ON s.id=d.session_id AND s.owner_id=d.owner_id
    JOIN accounts a ON a.id=s.owner_id AND a.status='active'
    JOIN connect_deliveries p ON p.owner_id=d.owner_id AND p.session_id=d.session_id
        AND p.fingerprint=d.fingerprint
    WHERE d.push=1 AND p.server_id=$1"
    };
}

async fn owners(store: &Store, server: Uuid) -> Result<HashSet<Uuid>> {
    let sql = concat!("SELECT DISTINCT d.owner_id", live!());
    let mut ids: HashSet<Uuid> = sqlx::query_scalar::<_, String>(sql)
        .bind(server.to_string())
        .fetch_all(&store.db.pool)
        .await?
        .into_iter()
        .map(|id| Ok(id.parse()?))
        .collect::<Result<_>>()?;
    ids.extend(broker::owners(store, server).await?);
    Ok(ids)
}

async fn candidates(store: &Store, server: Uuid) -> Result<Vec<ConnectDevice>> {
    let sql = concat!(
        "SELECT d.session_id,d.fingerprint,d.push,d.remote,s.name",
        live!(),
        " AND d.owner_id=$2 ORDER BY s.created_at DESC,s.id"
    );
    sqlx::query(sql)
        .bind(server.to_string())
        .bind(store.db.owner.to_string())
        .fetch_all(&store.db.pool)
        .await?
        .into_iter()
        .map(|row| {
            Ok(ConnectDevice {
                session: row.try_get::<String, _>("session_id")?.parse()?,
                fingerprint: row.try_get("fingerprint")?,
                name: row.try_get("name")?,
                push: row.try_get::<i64, _>("push")? != 0,
                remote: row.try_get::<i64, _>("remote")? != 0,
            })
        })
        .collect()
}

async fn listen(
    store: Store,
    chats: &Conversations,
    identity: &ServerIdentity,
    protector: &DeliveryProtector,
    slots: &Semaphore,
    snapshots: &Semaphore,
) {
    loop {
        let Ok(permit) = snapshots.acquire().await else { return };
        let Ok(targets) = candidates(&store, identity.server_id).await else { return };
        if targets.is_empty()
            && broker::candidates(&store, identity.server_id).await.map_or(true, |v| v.is_empty())
        {
            return;
        }
        let sidebar = chats.scoped(store.db.owner).sidebar;
        let Ok((ActivityEvent::Snapshot { activities, .. }, rx)) = sidebar.subscribe(false).await else {
            return;
        };
        drop(permit);
        consume(activities, rx, slots, |job| deliver(&store, identity, protector, job)).await;
        sleep(Duration::from_millis(250)).await;
    }
}

struct Job {
    previous: Option<ConversationActivity>,
    event: ActivityEvent,
    issued_at: u64,
    live: AbortHandle,
}

impl Job {
    // Only one generation of a conversation can be live. Invalidation is
    // synchronous, including when a silent change cannot get a worker slot.
    fn current(&self, id: Uuid) -> Option<ConversationActivity> {
        match &self.event {
            ActivityEvent::Changed { activity, .. } if activity.id == id && !self.live.is_aborted() => {
                Some(*activity)
            }
            _ => None,
        }
    }
}

async fn deliver(store: &Store, identity: &ServerIdentity, protector: &DeliveryProtector, job: Job) {
    let Ok(targets) = candidates(store, identity.server_id).await else { return };
    let change = Change {
        previous: job.previous.as_ref(),
        event: &job.event,
        issued_at: job.issued_at,
        expires_at: job.issued_at + TTL.as_secs(),
    };
    if let Ok(subscriptions) = broker::candidates(store, identity.server_id).await {
        for batch in subscriptions.chunks(TARGET_BATCH) {
            if job.live.is_aborted() || now() >= change.expires_at {
                return;
            }
            change.dispatch_subscriptions(store, identity, protector, batch, |id| job.current(id)).await;
        }
    }
    // A push-only identity has no v1 relay consent.
    if identity.push_only() {
        return;
    }
    // Limit concurrent work, not the number of enrolled devices.
    for batch in targets.chunks(TARGET_BATCH) {
        if job.live.is_aborted() || now() >= change.expires_at {
            break;
        }
        change.dispatch(store, identity, protector, batch, |id| job.current(id)).await;
    }
}

async fn consume<F: Future<Output = ()>>(
    activities: Vec<ConversationActivity>,
    mut rx: broadcast::Receiver<ActivityEvent>,
    slots: &Semaphore,
    dispatch: impl Fn(Job) -> F,
) {
    let mut baseline: HashMap<_, _> = activities.into_iter().map(|a| (a.id, a)).collect();
    let mut pending = HashMap::<Uuid, AbortHandle>::new();
    let mut jobs = FuturesUnordered::new();
    loop {
        tokio::select! {
            biased;
            event = rx.recv() => {
                let Ok(event) = event else { return }; // closed or lagged: discard generation
                let id = match &event {
                    ActivityEvent::Changed {activity,..} => activity.id,
                    ActivityEvent::Removed {id} => *id,
                    ActivityEvent::Snapshot {..} => return,
                    _ => continue,
                };
                if let Some(handle) = pending.remove(&id) { handle.abort(); }
                let ActivityEvent::Changed { activity, .. } = &event else {
                    baseline.remove(&id);
                    continue;
                };
                let previous = baseline.insert(id,*activity);
                // No queue or replay on overload. Advance the baseline regardless.
                let Ok(permit) = slots.try_acquire() else { continue };
                let (live, registration) = AbortHandle::new_pair();
                pending.insert(id, live.clone());
                let work = dispatch(Job { previous, event, issued_at: now(), live });
                let deadline = timeout(TTL,work);
                jobs.push(async move {
                    let _permit = permit;
                    Abortable::new(deadline, registration).await.ok().map(|_|id)
                });
            }
            Some(completed) = jobs.next(), if !jobs.is_empty() => {
                if let Some(id) = completed { pending.remove(&id); }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        db::Db,
        store::connect::delivery::{ConnectDelivery, PushKey},
    };
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    use unum_proto::client::ActivityNotification;

    #[tokio::test]
    async fn all_enrolled_devices_survive_batching() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let db = Db::connect(&unum_test_db::for_path(&dir.path().join("push-batch.db")).await?).await?;
        let store = Store::new(db);
        let server = Uuid::new_v4();
        let protector = DeliveryProtector::new(&rand::random())?;
        let mut expected = HashSet::new();
        for _ in 0..=TARGET_BATCH {
            let session = store.create_session("synthetic", None).await?.0.id;
            let fp = URL_SAFE_NO_PAD.encode(rand::random::<[u8; 32]>());
            assert!(store.register_connect_device(session, &fp, true, false).await?);
            let delivery = ConnectDelivery { device_id: Uuid::new_v4(), push_key: PushKey(rand::random()) };
            assert!(store.save_connect_delivery(session, &fp, server, &delivery, &protector).await?);
            expected.insert(session);
        }
        let targets = candidates(&store, server).await?;
        assert_eq!(targets.len(), expected.len());
        for batch in targets.chunks(TARGET_BATCH) {
            for device in batch {
                assert!(expected.remove(&device.session));
            }
        }
        assert!(expected.is_empty());
        store.db.pool.close().await;
        Ok(())
    }

    #[tokio::test]
    async fn only_live_enrolled_sessions_in_scope() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let db = Db::connect(&unum_test_db::for_path(&dir.path().join("listener.db")).await?).await?;
        let store = Store::new(db);
        let server = Uuid::new_v4();
        let session = store.create_session("synthetic", None).await?.0.id;
        let fp = URL_SAFE_NO_PAD.encode([3; 32]);
        assert!(store.register_connect_device(session, &fp, true, false).await?);
        assert!(owners(&store, server).await?.is_empty());
        let record = ConnectDelivery { device_id: Uuid::new_v4(), push_key: PushKey([2; 32]) };
        let protector = DeliveryProtector::new(&[1; 32])?;
        assert!(store.save_connect_delivery(session, &fp, server, &record, &protector).await?);
        assert_eq!(owners(&store, server).await?, HashSet::from([store.db.owner]));
        assert!(candidates(&store.scoped(Uuid::new_v4()), server).await?.is_empty());
        assert!(candidates(&store, Uuid::new_v4()).await?.is_empty());
        let devices = candidates(&store, server).await?;
        assert_eq!(devices.len(), 1);
        assert_eq!(devices[0].session, session);
        assert!(store.set_connect_permissions(session, session, false, false).await?);
        assert!(candidates(&store, server).await?.is_empty());
        assert!(owners(&store, server).await?.is_empty());
        store.db.pool.close().await;
        Ok(())
    }

    fn changed(activity: ConversationActivity) -> ActivityEvent {
        ActivityEvent::Changed { activity, notify: Some(ActivityNotification::Completed), elapsed_ms: None }
    }

    #[tokio::test]
    async fn snapshot_is_silent_and_read_and_removal_invalidate_pending_work() {
        let (tx, rx) = broadcast::channel(8);
        let slots = Semaphore::new(4);
        let id = Uuid::new_v4();
        let base = ConversationActivity { id, revision: 1, ..Default::default() };
        let result = ConversationActivity { revision: 2, result_seq: 1, ..base };
        let read = ConversationActivity { revision: 3, read_seq: 1, ..result };
        let (calls, mut seen) = tokio::sync::mpsc::unbounded_channel();
        let stream = consume(vec![base], rx, &slots, |job| {
            assert!(calls.send(job).is_ok());
            std::future::pending()
        });
        tokio::pin!(stream);
        assert!(futures::poll!(&mut stream).is_pending());
        assert!(seen.try_recv().is_err());
        tx.send(changed(result)).unwrap();
        assert!(futures::poll!(&mut stream).is_pending());
        let first = seen.try_recv().unwrap();
        assert_eq!(first.previous, Some(base));
        assert_eq!(first.current(id), Some(result));
        tx.send(ActivityEvent::Changed { activity: read, notify: None, elapsed_ms: None }).unwrap();
        assert!(futures::poll!(&mut stream).is_pending());
        assert_eq!(first.current(id), None);
        let silent = seen.try_recv().unwrap();
        assert_eq!(silent.previous, Some(result));
        tx.send(ActivityEvent::Removed { id }).unwrap();
        tx.send(changed(base)).unwrap();
        assert!(futures::poll!(&mut stream).is_pending());
        assert_eq!(silent.current(id), None);
        assert_eq!(seen.try_recv().unwrap().previous, None);
        drop(tx);
        stream.await;
        assert_eq!(slots.available_permits(), 4);
    }

    #[tokio::test]
    async fn overload_does_not_queue_and_lag_drops_generation() {
        let slots = Semaphore::new(1);
        let (tx, rx) = broadcast::channel(1);
        let a = ConversationActivity { id: Uuid::new_v4(), ..Default::default() };
        let b = ConversationActivity { id: Uuid::new_v4(), ..a };
        let calls = std::cell::Cell::new(0);
        let stream = consume(vec![], rx, &slots, |_| {
            calls.set(calls.get() + 1);
            std::future::pending()
        });
        tokio::pin!(stream);
        for activity in [a, b] {
            tx.send(changed(activity)).unwrap();
            assert!(futures::poll!(&mut stream).is_pending());
        }
        assert_eq!(calls.get(), 1);
        assert_eq!(slots.available_permits(), 0);
        tx.send(changed(a)).unwrap();
        tx.send(changed(b)).unwrap();
        assert!(futures::poll!(&mut stream).is_ready());
        assert_eq!(slots.available_permits(), 1);
        assert_eq!(calls.get(), 1);
    }
}
