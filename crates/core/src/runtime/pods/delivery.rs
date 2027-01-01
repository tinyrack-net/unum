//! Session-bound, demand-driven delivery. Never queue a second read or hold the
//! registry lock over a body poll or database operation.
use super::Changed;
use crate::{
    UserScope,
    runtime::{access, transport},
};
use anyhow::{Context, Result, ensure};
use axum::body::{Body, BodyDataStream, Bytes};
use base64::{Engine, engine::general_purpose::STANDARD};
use futures::TryStreamExt;
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::time::{Instant, sleep, timeout, timeout_at};
use unum_proto::{
    pods::{PodStreamReply, PodStreamRequest},
    runtime::pipe::CHUNK,
};
use uuid::Uuid;

#[derive(Default)]
pub(crate) struct Deliveries {
    state: Mutex<State>,
}
#[derive(Default)]
struct State {
    reaping: bool,
    open: HashMap<Uuid, Slot>,
}

struct Slot {
    owner: Uuid,
    session: Uuid,
    // Keep the scope for accounting while a pull owns the delivery.
    delivery: Option<Delivery>,
}

pub(crate) enum Source {
    Local(Body),
    Network { body: Body, started: Instant, seconds: u64 },
}
impl From<Body> for Source {
    fn from(body: Body) -> Self {
        Self::Local(body)
    }
}

struct Delivery {
    transfer: Option<(Instant, u64)>,
    id: String,
    revision: i64,
    generation: i64,
    policy_revision: u64,
    access_revision: i64,
    part: u64,
    idle_since: Instant,
    body: BodyDataStream,
    pending: Bytes,
}

// A dropped HTTP future must not strand a busy slot or retry a partial read.
struct Lease<'a> {
    registry: &'a Deliveries,
    stream: Uuid,
    armed: bool,
}
impl Drop for Lease<'_> {
    fn drop(&mut self) {
        if self.armed {
            self.registry.discard(self.stream);
        }
    }
}

async fn live_session(app: &UserScope, session: Uuid) -> Result<()> {
    let active: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM sessions WHERE owner_id=$1 AND id=$2")
        .bind(app.owner.to_string())
        .bind(session.to_string())
        .fetch_one(&app.store.db.pool)
        .await?;
    ensure!(active == 1, Changed);
    Ok(())
}
impl Delivery {
    fn matches(&self, id: &str, req: &PodStreamRequest) -> bool {
        self.id == id && self.revision == req.revision && self.part == req.part
    }

    async fn check(&mut self, app: &UserScope) -> Result<()> {
        let r = &app.runtime;
        r.check_internet(&self.id, self.revision, self.generation).await.map_err(|_| Changed)?;
        ensure!(r.db.policy().await?.revision == self.policy_revision, Changed);
        access::check_stamp(&r.db, &self.id, self.access_revision, Some(self.generation)).await?;
        r.check_scope(app)
    }

    async fn read(&mut self, cancel: bool, seconds: u64) -> Result<PodStreamReply> {
        let end = PodStreamReply { done: true, chunk: String::new() };
        if cancel {
            return Ok(end);
        }
        if self.pending.is_empty() {
            // Empty frames are not progress. Do not charge database checks or
            // the consumer's think time against upstream read idle.
            let next = timeout(Duration::from_secs(seconds), async {
                while let Some(bytes) = self.body.try_next().await? {
                    if !bytes.is_empty() {
                        return Ok::<_, axum::Error>(Some(bytes));
                    }
                    tokio::task::yield_now().await;
                }
                Ok(None)
            })
            .await
            .map_err(|_| body_timeout(seconds))??;
            let Some(bytes) = next else { return Ok(end) };
            self.pending = bytes;
        }
        let bytes = self.pending.split_to(CHUNK.min(self.pending.len()));
        Ok(PodStreamReply { done: false, chunk: STANDARD.encode(bytes) })
    }
}

pub(super) fn body_timeout(seconds: u64) -> unum_proto::runtime::RuntimeFault {
    transport::fetch_fault("FETCH_BODY_TIMEOUT", None, seconds * 1000, "ms")
}

impl State {
    fn count(&self, owner: Uuid, session: Uuid) -> u64 {
        self.open.values().filter(|s| s.owner == owner && s.session == session).count() as u64
    }

    fn expire(&mut self, seconds: u64) {
        self.open.retain(|_, slot| {
            slot.delivery.as_ref().is_none_or(|d| {
                d.idle_since.elapsed() < Duration::from_secs(seconds)
                    && d.transfer.is_none_or(|(deadline, _)| Instant::now() < deadline)
            })
        });
    }
}
impl Deliveries {
    pub(crate) fn revoke(&self, owner: Uuid, session: Uuid) {
        self.state.lock().unwrap().open.retain(|_, slot| slot.owner != owner || slot.session != session);
    }
    pub(crate) fn discard(&self, stream: Uuid) {
        self.state.lock().unwrap().open.remove(&stream);
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) async fn insert(
        self: &Arc<Self>,
        app: &UserScope,
        session: Uuid,
        id: &str,
        revision: i64,
        generation: i64,
        policy_revision: u64,
        access_revision: i64,
        body: impl Into<Source>,
    ) -> Result<Uuid> {
        // Reserve before commit. The supplied generation may not yet be visible.
        app.runtime.check_scope(app)?;
        live_session(app, session).await?;
        let control = &app.runtime.control;
        let policy = control.policy();
        let mut state = self.state.lock().unwrap();
        state.expire(policy.bridge_idle_seconds);
        let count = state.count(app.owner, session);
        if count >= policy.fetch_streams {
            let fault =
                transport::fetch_fault("FETCH_STREAM_LIMIT", Some(count + 1), policy.fetch_streams, "count");
            control.report(&fault);
            return Err(fault.into());
        }
        let stream = Uuid::new_v4();
        let (body, started, seconds) = match body.into() {
            Source::Local(body) => (body, Instant::now(), policy.transfer_seconds),
            Source::Network { body, started, seconds } => (body, started, seconds),
        };
        let transfer = (seconds != 0).then(|| (started + Duration::from_secs(seconds), seconds));
        if let Some((deadline, seconds)) = transfer {
            ensure!(Instant::now() < deadline, body_timeout(seconds));
        }
        let delivery = Delivery {
            transfer,
            id: id.into(),
            revision,
            generation,
            policy_revision,
            access_revision,
            part: 0,
            idle_since: Instant::now(),
            body: body.into_data_stream(),
            pending: Bytes::new(),
        };
        state.open.insert(stream, Slot { owner: app.owner, session, delivery: Some(delivery) });
        if !state.reaping {
            state.reaping = true;
            let registry = Arc::downgrade(self);
            let control = control.clone();
            tokio::spawn(async move {
                loop {
                    sleep(Duration::from_secs(1)).await;
                    let Some(registry) = registry.upgrade() else { break };
                    let mut state = registry.state.lock().unwrap();
                    state.expire(control.policy().bridge_idle_seconds);
                    if state.open.is_empty() {
                        state.reaping = false;
                        break;
                    }
                }
            });
        }
        Ok(stream)
    }

    pub(crate) async fn pull(
        &self,
        app: &UserScope,
        session: Uuid,
        id: &str,
        request: PodStreamRequest,
    ) -> Result<PodStreamReply> {
        app.runtime.check_scope(app)?;
        let policy = app.runtime.control.policy();
        let stream = request.stream;
        let mut delivery = {
            let mut state = self.state.lock().unwrap();
            let slot = state.open.get_mut(&stream).context(Changed)?;
            ensure!(slot.owner == app.owner && slot.session == session, Changed);
            let d = slot.delivery.as_ref().context(Changed)?;
            ensure!(d.matches(id, &request), Changed);
            slot.delivery.take().context(Changed)?
        };
        let mut lease = Lease { registry: self, stream, armed: true };
        ensure!(delivery.idle_since.elapsed() < Duration::from_secs(policy.bridge_idle_seconds), Changed);
        let transfer = delivery.transfer;
        let pull = async {
            let mut changes = app.store.revocations.subscribe();
            live_session(app, session).await?;
            delivery.check(app).await?;
            let reply = {
                let read = delivery.read(request.cancel, policy.read_idle_seconds);
                tokio::pin!(read);
                loop {
                    tokio::select! {biased;
                        changed=changes.changed()=>{changed.map_err(|_|Changed)?;live_session(app,session).await?;}
                        result=&mut read=>break result?,
                    }
                }
            };
            delivery.check(app).await?;
            live_session(app, session).await?;
            ensure!(delivery.matches(id, &request), Changed);
            Ok::<_, anyhow::Error>(reply)
        };
        let reply = if let Some((deadline, seconds)) = transfer {
            ensure!(Instant::now() < deadline, body_timeout(seconds));
            let reply = timeout_at(deadline, pull).await.map_err(|_| body_timeout(seconds))??;
            ensure!(Instant::now() < deadline, body_timeout(seconds));
            reply
        } else {
            pull.await?
        };
        let mut state = self.state.lock().unwrap();
        let slot = state.open.get_mut(&stream).context(Changed)?;
        ensure!(slot.owner == app.owner && slot.session == session && slot.delivery.is_none(), Changed);
        if reply.done {
            state.open.remove(&stream);
        } else {
            delivery.part = delivery.part.checked_add(1).context(Changed)?;
            delivery.idle_since = Instant::now();
            slot.delivery = Some(delivery);
        }
        lease.armed = false;
        Ok(reply)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_app::TestApp;
    use unum_proto::{pods::PodSource, runtime::ResourcePolicy};

    async fn site() -> Result<TestApp> {
        let test = TestApp::new().await?;
        test.app
            .runtime
            .put_pod(
                PodSource {
                    id: "site".into(),
                    title: "Site".into(),
                    description: None,
                    icon: None,
                    color: None,
                    revision: 0,
                    code: String::new(),
                    files: [
                        ("server.js".into(), "export default {}".into()),
                        ("public/app.html".into(), "<main/>".into()),
                        ("public/app.js".into(), "// site".into()),
                        ("public/app.css".into(), String::new()),
                    ]
                    .into(),
                },
                false,
            )
            .await?;
        Ok(test)
    }

    async fn start(
        registry: &Arc<Deliveries>,
        app: &UserScope,
        session: Uuid,
        body: Body,
    ) -> Result<PodStreamRequest> {
        let policy = app.store.policy().await?;
        let stamp = access::load(app, "site").await?.revision;
        let stream = registry.insert(app, session, "site", 1, 0, policy.revision, stamp, body).await?;
        Ok(PodStreamRequest { stream, revision: 1, part: 0, cancel: false })
    }

    #[tokio::test]
    async fn revoked_session_interrupts_pending_read_without_waiting_for_upstream() -> Result<()> {
        let test = site().await?;
        let app = &test.app;
        let session = app.store.create_session("closed", None).await?.0.id;
        let registry = Arc::new(Deliveries::default());
        let (tx, rx) = tokio::sync::oneshot::channel();
        let body = Body::from_stream(futures::stream::once(async move {
            let _ = tx.send(());
            std::future::pending::<std::io::Result<Bytes>>().await
        }));
        let request = start(&registry, app, session, body).await?;
        let pull = registry.pull(app, session, "site", request);
        tokio::pin!(pull);
        tokio::select! {ready=rx=>ready?,result=&mut pull=>anyhow::bail!("unexpected result {result:?}")};
        assert!(app.store.delete_session(session).await?);
        assert!(timeout(Duration::from_secs(2), pull).await?.unwrap_err().is::<Changed>());
        assert!(registry.state.lock().unwrap().open.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn binding_order_and_explicit_eof() -> Result<()> {
        let test = site().await?;
        let app = &test.app;
        let registry = Arc::new(Deliveries::default());
        let session = app.store.create_session("fixture", None).await?.0.id;
        let mut req = start(&registry, app, session, Body::from(vec![42; CHUNK + 1])).await?;
        let cancel = PodStreamRequest { cancel: true, ..req.clone() };
        assert!(registry.pull(app, Uuid::new_v4(), "site", cancel.clone()).await.is_err());
        assert!(registry.pull(app, session, "other", cancel.clone()).await.is_err());
        assert!(
            registry.pull(app, session, "site", PodStreamRequest { revision: 2, ..cancel }).await.is_err()
        );
        for size in [CHUNK, 1] {
            let reply = registry.pull(app, session, "site", req.clone()).await?;
            assert!(!reply.done);
            assert_eq!(STANDARD.decode(reply.chunk)?, vec![42; size]);
            assert!(registry.pull(app, session, "site", req.clone()).await.is_err());
            req.part += 1;
        }
        let end = registry.pull(app, session, "site", req.clone()).await?;
        assert!(end.done && end.chunk.is_empty());
        assert!(registry.pull(app, session, "site", req).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn busy_read_counts_against_capacity_and_rechecks_generation() -> Result<()> {
        let test = site().await?;
        let app = &test.app;
        app.runtime.control.apply(1, ResourcePolicy { fetch_streams: 1, ..Default::default() });
        let registry = Arc::new(Deliveries::default());
        let session = app.store.create_session("fixture", None).await?.0.id;
        let (tx, rx) = tokio::sync::oneshot::channel();
        let (send, wait) = tokio::sync::oneshot::channel();
        let body = Body::from_stream(futures::stream::once(async move {
            let _ = tx.send(());
            wait.await.map(|()| Bytes::from_static(b"stale"))
        }));
        let req = start(&registry, app, session, body).await?;
        let pull = registry.pull(app, session, "site", req.clone());
        tokio::pin!(pull);
        tokio::select! {
            result = &mut pull => anyhow::bail!("unexpected early result: {result:?}"),
            ready = rx => ready?,
        }
        assert!(registry.pull(app, session, "site", req).await.is_err());
        assert!(start(&registry, app, session, Body::empty()).await.is_err());
        let other = app.store.create_session("second", None).await?.0.id;
        let cursor = start(&registry, app, other, Body::empty()).await?;
        assert_eq!(registry.state.lock().unwrap().count(Uuid::new_v4(), session), 0);
        assert!(registry.pull(app, other, "site", cursor).await?.done);
        sqlx::query("UPDATE capsule_projects SET generation=1 WHERE owner_id=$1 AND id='site'")
            .bind(app.owner.to_string())
            .execute(&app.runtime.db.pool)
            .await?;
        send.send(()).unwrap();
        assert!(pull.await.unwrap_err().is::<Changed>());
        assert!(registry.state.lock().unwrap().open.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn stale_policy_or_access_rejects_even_eof() -> Result<()> {
        let test = site().await?;
        let app = &test.app;
        let session = app.store.create_session("fixture", None).await?.0.id;
        let registry = Arc::new(Deliveries::default());
        let req = start(&registry, app, session, Body::empty()).await?;
        app.store.set_policy(app.store.policy().await?).await?;
        assert!(registry.pull(app, session, "site", req).await.unwrap_err().is::<Changed>());
        let policy = app.store.policy().await?;
        let stamp = access::load(app, "site").await?.revision;
        let stream =
            registry.insert(app, session, "site", 1, 0, policy.revision, stamp + 1, Body::empty()).await?;
        let req = PodStreamRequest { stream, revision: 1, part: 0, cancel: false };
        assert!(registry.pull(app, session, "site", req).await.unwrap_err().is::<Changed>());
        assert!(registry.state.lock().unwrap().open.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn cancel_discard_and_lowered_idle_limit_release_slots() -> Result<()> {
        let test = site().await?;
        let app = &test.app;
        let session = app.store.create_session("fixture", None).await?.0.id;
        let registry = Arc::new(Deliveries::default());
        let mut req = start(&registry, app, session, Body::from("unused")).await?;
        req.cancel = true;
        assert!(registry.pull(app, session, "site", req).await?.done);
        let req = start(&registry, app, session, Body::empty()).await?;
        registry.discard(req.stream);
        assert!(registry.pull(app, session, "site", req).await.is_err());
        let expired = start(&registry, app, session, Body::empty()).await?;
        app.runtime
            .control
            .apply(1, ResourcePolicy { fetch_streams: 1, bridge_idle_seconds: 1, ..Default::default() });
        tokio::time::pause();
        tokio::task::yield_now().await;
        tokio::time::advance(Duration::from_secs(2)).await;
        tokio::task::yield_now().await;
        tokio::time::resume();
        assert!(registry.state.lock().unwrap().open.is_empty());
        assert!(registry.pull(app, session, "site", expired).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn stalled_read_and_abandoned_pull_release_busy_slots() -> Result<()> {
        let test = site().await?;
        let app = &test.app;
        let session = app.store.create_session("fixture", None).await?.0.id;
        let registry = Arc::new(Deliveries::default());
        app.runtime.control.apply(
            1,
            ResourcePolicy {
                fetch_streams: 1,
                fetch_seconds: 1,
                read_idle_seconds: 5,
                bridge_idle_seconds: 2,
                ..Default::default()
            },
        );
        for abandon in [true, false] {
            let (tx, rx) = tokio::sync::oneshot::channel();
            let body = Body::from_stream(futures::stream::once(async move {
                let _ = tx.send(());
                futures::future::pending::<std::io::Result<Bytes>>().await
            }));
            let req = start(&registry, app, session, body).await?;
            let mut pull = Box::pin(registry.pull(app, session, "site", req));
            tokio::select! {
                result = &mut pull => anyhow::bail!("unexpected early result: {result:?}"),
                ready = rx => ready?,
            }
            tokio::time::pause();
            tokio::time::advance(Duration::from_secs(3)).await;
            assert!(futures::poll!(&mut pull).is_pending());
            assert_eq!(registry.state.lock().unwrap().count(app.owner, session), 1);
            if abandon {
                drop(pull);
            } else {
                tokio::time::advance(Duration::from_secs(3)).await;
                let error = pull.await.unwrap_err();
                assert_eq!(error.downcast_ref::<unum_proto::runtime::RuntimeFault>(), Some(&body_timeout(5)));
            }
            tokio::time::resume();
            assert!(registry.state.lock().unwrap().open.is_empty());
        }
        Ok(())
    }

    #[tokio::test]
    async fn pending_bytes_precede_failure_and_do_not_reset_transfer() -> Result<()> {
        let test = site().await?;
        let app = &test.app;
        let session = app.store.create_session("fixture", None).await?.0.id;
        let registry = Arc::new(Deliveries::default());
        for seconds in [0, 10] {
            app.runtime.control.apply(1, ResourcePolicy { transfer_seconds: seconds, ..Default::default() });
            let body = Body::from_stream(futures::stream::iter([
                Ok(Bytes::new()),
                Ok(Bytes::from(vec![17; CHUNK + 3])),
                Err(std::io::Error::other("interrupted")),
            ]));
            let mut req = start(&registry, app, session, body).await?;
            let first = registry.pull(app, session, "site", req.clone()).await?;
            assert_eq!(STANDARD.decode(first.chunk)?, vec![17; CHUNK]);
            req.part += 1;
            if seconds == 0 {
                // More than both fetch and read idle, but not bridge idle.
                registry
                    .state
                    .lock()
                    .unwrap()
                    .open
                    .get_mut(&req.stream)
                    .unwrap()
                    .delivery
                    .as_mut()
                    .unwrap()
                    .idle_since -= Duration::from_secs(45);
                let rest = registry.pull(app, session, "site", req.clone()).await?;
                assert_eq!(STANDARD.decode(rest.chunk)?, vec![17; 3]);
                req.part += 1;
                let err = registry.pull(app, session, "site", req).await.unwrap_err();
                assert!(err.is::<axum::Error>());
            } else {
                {
                    let mut state = registry.state.lock().unwrap();
                    let d = state.open.get_mut(&req.stream).unwrap().delivery.as_mut().unwrap();
                    d.transfer.as_mut().unwrap().0 = Instant::now();
                }
                let err = registry.pull(app, session, "site", req).await.unwrap_err();
                assert_eq!(
                    err.downcast_ref::<unum_proto::runtime::RuntimeFault>(),
                    Some(&body_timeout(seconds))
                );
            }
            assert!(registry.state.lock().unwrap().open.is_empty());
        }
        Ok(())
    }
}
