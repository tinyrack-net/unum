//! Retry durable central DELETEs. Only the existing session/permission paths
//! may detach a binding; the worker never acts as an authenticated session.
use super::{ServerIdentity, push, relay};
use crate::store::Store;
use std::{sync::Arc, time::Duration};
use tokio::{task::JoinHandle, time::sleep};
use uuid::Uuid;

const RETRY: Duration = Duration::from_secs(60);

pub(crate) struct Cleanup(JoinHandle<()>);

impl Cleanup {
    pub(super) async fn shutdown(mut self) {
        self.0.abort();
        let _ = (&mut self.0).await;
    }
}

impl Drop for Cleanup {
    fn drop(&mut self) {
        self.0.abort();
    }
}

pub(super) fn start(store: &Store, identity: Option<&Arc<ServerIdentity>>, queue: Queue) -> Option<Cleanup> {
    let identity = identity?;
    identity.active_relay()?;
    let identity = identity.clone();
    let store = store.clone();
    Some(Cleanup(tokio::spawn(async move {
        queue.run(&store, &identity).await;
    })))
}

#[derive(Clone, Copy)]
pub(super) enum Queue {
    Push,
    Remote,
}

impl Queue {
    async fn run(self, store: &Store, identity: &ServerIdentity) {
        loop {
            self.sweep(store, identity).await;
            sleep(RETRY).await;
        }
    }

    async fn sweep(self, store: &Store, identity: &ServerIdentity) {
        // Discover only orphan target owners, including owners without live sessions.
        // The scoped drains recheck eligibility and ack only confirmed absence.
        let sql = match self {
            Self::Push => {
                "SELECT DISTINCT t.owner_id FROM connect_delivery_targets t
                WHERE t.server_id=$1 AND NOT EXISTS (SELECT 1 FROM connect_deliveries d
                    WHERE d.server_id=t.server_id AND d.device_id=t.device_id)"
            }
            Self::Remote => {
                "SELECT DISTINCT t.owner_id FROM connect_remote_targets t
                WHERE t.server_id=$1 AND NOT EXISTS (SELECT 1 FROM connect_remotes r
                    WHERE r.server_id=t.server_id AND r.device_id=t.device_id)"
            }
        };
        let Ok(owners) = sqlx::query_scalar::<_, String>(sql)
            .bind(identity.server_id.to_string())
            .fetch_all(&store.db.pool)
            .await
        else {
            return;
        };
        for owner in owners {
            let Ok(owner) = owner.parse::<Uuid>() else { continue };
            let scoped = store.scoped(owner);
            match self {
                Self::Push => {
                    let _ = push::enroll::revoke_pending(identity, &scoped).await;
                }
                Self::Remote => {
                    let _ = relay::enroll::revoke_pending(identity, &scoped).await;
                }
            }
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        connect::test_identity,
        db::Db,
        store::connect::delivery::{ConnectDelivery, DeliveryProtector, PushKey},
    };
    use axum::{
        Router,
        http::{StatusCode, Uri},
        routing::delete,
    };
    use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};

    #[tokio::test]
    async fn startup_retries_only_orphans_and_keeps_queues_independent() -> anyhow::Result<()> {
        let dir = tempfile::tempdir()?;
        let store =
            Store::new(Db::connect(&unum_test_db::for_path(&dir.path().join("cleanup.db")).await?).await?);
        let mut identity = test_identity()?.with_test_push_key()?;
        assert!(start(&store, None, Queue::Remote).is_none());
        assert!(start(&store, Some(&Arc::new(identity.clone())), Queue::Remote).is_none());
        let server = identity.server_id;
        let remote = Uuid::new_v4();
        let push = ConnectDelivery { device_id: Uuid::new_v4(), push_key: PushKey([2; 32]) };
        let id = store.create_session("phone", None).await?.0.id;
        let fp = "A".repeat(43);
        assert!(store.register_connect_device(id, &fp, true, true).await?);
        assert!(store.save_connect_remote(id, &fp, server, remote).await?);
        assert!(
            store.save_connect_delivery(id, &fp, server, &push, &DeliveryProtector::new(&[1; 32])?).await?
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        identity.loopback_relay_transport(
            listener.local_addr()?.port(),
            &Uuid::new_v4().simple().to_string().repeat(2),
        )?;
        let push_path = format!("/v1/servers/{server}/devices/{}", push.device_id);
        let remote_path = format!("/v1/servers/{server}/devices/{remote}");
        let calls = Arc::new(AtomicUsize::new(0));
        let attempts = calls.clone();
        let router = Router::new().fallback_service(delete(move |uri: Uri| {
            let status = if uri.path() == push_path {
                if attempts.fetch_add(1, SeqCst) == 0 {
                    StatusCode::SERVICE_UNAVAILABLE
                } else {
                    StatusCode::GONE
                }
            } else if uri.path() == remote_path {
                StatusCode::NOT_FOUND
            } else {
                StatusCode::FORBIDDEN
            };
            async move { status }
        }));
        let mock = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        let root = store.scoped(Uuid::new_v4());
        Queue::Push.sweep(&root, &identity).await;
        assert_eq!(calls.load(SeqCst), 0);
        assert!(store.delete_session(id).await?);
        let identity = Arc::new(identity);
        let worker = [Queue::Push, Queue::Remote].map(|queue| start(&root, Some(&identity), queue).unwrap());
        tokio::time::timeout(Duration::from_secs(5), async {
            while calls.load(SeqCst) == 0
                || !store.pending_connect_remote_revocations(server).await?.is_empty()
            {
                sleep(Duration::from_millis(10)).await;
            }
            Ok::<_, anyhow::Error>(())
        })
        .await??;
        drop(worker);
        assert_eq!(store.pending_connect_revocations(server).await?, vec![push.device_id]);
        Queue::Push.sweep(&root, &identity).await;
        Queue::Push.sweep(&root, &identity).await;
        assert!(store.pending_connect_revocations(server).await?.is_empty());
        assert_eq!(calls.load(SeqCst), 2);
        mock.abort();
        Ok(())
    }
}
