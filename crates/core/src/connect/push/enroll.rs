//! Pairing and authenticated post-pair provisioning. Drive enrollment to completion even on disconnect;
//! discard the handoff if the original authenticated channel is no longer live.
#![allow(dead_code)] // Session dispatch and revocation scheduling are separate.

use crate::{
    connect::{
        ServerIdentity,
        relay::push::{Binding, Failure as Remote, PushRelay, Registration},
    },
    store::{
        Store,
        connect::{
            ConnectDevice,
            delivery::{ConnectDelivery, DeliveryProtector, PushKey},
        },
    },
};
use rand::{RngCore, rngs::OsRng};
use uuid::Uuid;

#[derive(Debug)]
pub(in crate::connect) enum Failure {
    Disabled,
    Denied,
    AlreadyRegistered,
    Local,
    Relay(Remote),
    CleanupPending,
    // Neither remote deletion nor durable queuing could be confirmed.
    CleanupRequired { server: Uuid, device: Uuid },
}

#[must_use]
pub(in crate::connect) struct Handoff {
    device: Uuid,
    key: PushKey,
    refresh: String,
}

impl Handoff {
    /// Only for the writer on the original authenticated stream. No replay API.
    pub(in crate::connect) async fn deliver_once(
        self,
        write: impl AsyncFnOnce(Uuid, &[u8; 32], &str) -> std::io::Result<()>,
    ) -> std::io::Result<()> {
        write(self.device, &self.key.0, &self.refresh).await
    }
}

trait Central {
    async fn register(&self, active: &ConnectDevice) -> Result<Registration, Remote>;
    async fn remove(&self, binding: Binding) -> Result<(), Remote>;
}

impl Central for PushRelay<'_> {
    async fn register(&self, active: &ConnectDevice) -> Result<Registration, Remote> {
        PushRelay::register(self, active).await
    }
    async fn remove(&self, binding: Binding) -> Result<(), Remote> {
        PushRelay::remove(self, binding).await
    }
}

/// Only after an explicit, session-bound post-pair consent transition.
pub(in crate::connect) async fn post_pair(
    identity: &ServerIdentity,
    store: &Store,
    session: Uuid,
    fingerprint: &str,
) -> Result<Handoff, Failure> {
    let relay = identity.push_relay().ok_or(Failure::Disabled)?;
    let protector = identity.delivery_protector().ok_or(Failure::Disabled)?;
    if !store.connect_push_allowed(session, fingerprint).await.map_err(|_| Failure::Local)? {
        return Err(Failure::Denied);
    }
    register(&relay, identity.server_id, store, protector, session, fingerprint).await
}

/// Initial enrollment is allowed only on the verified stream that consumed the invitation.
pub(in crate::connect) async fn after_pair(
    identity: &ServerIdentity,
    store: &Store,
    session: &crate::store::Session,
    fingerprint: &str,
) -> Result<Handoff, Failure> {
    let protector = identity.delivery_protector().ok_or(Failure::Disabled)?;
    let relay = identity.push_relay().ok_or(Failure::Disabled)?;
    register(&relay, identity.server_id, &store.scoped(session.owner), protector, session.id, fingerprint)
        .await
}

async fn register(
    relay: &impl Central,
    server: Uuid,
    store: &Store,
    protector: &DeliveryProtector,
    session: Uuid,
    fingerprint: &str,
) -> Result<Handoff, Failure> {
    if server.is_nil() || session.is_nil() {
        return Err(Failure::Denied);
    }
    let active = store
        .connect_device(session, fingerprint)
        .await
        .map_err(|_| Failure::Local)?
        .filter(|d| d.push)
        .ok_or(Failure::Denied)?;
    if store
        .load_connect_delivery(session, fingerprint, server, protector)
        .await
        .map_err(|_| Failure::Local)?
        .is_some()
    {
        return Err(Failure::AlreadyRegistered);
    }
    let mut key = PushKey([0; 32]);
    OsRng.try_fill_bytes(&mut key.0).map_err(|_| Failure::Local)?;
    let registration = match relay.register(&active).await {
        Ok(r) => r,
        // The adapter already attempted deletion. Do not repeat it inline.
        Err(Remote::CleanupRequired(device)) => return Err(queue(store, server, device).await),
        Err(e) => return Err(Failure::Relay(e)),
    };
    let b = registration.binding;
    if b.server != server || b.session != session || b.device.is_nil() {
        return Err(Failure::Relay(Remote::Invalid));
    }
    if registration.refresh_bearer.len() != 64
        || !registration.refresh_bearer.bytes().all(|b| matches!(b,b'0'..=b'9'|b'a'..=b'f'))
    {
        if removed(relay.remove(b).await) {
            return Err(Failure::Relay(Remote::Invalid));
        }
        return Err(queue(store, server, b.device).await);
    }
    let delivery = ConnectDelivery { device_id: b.device, push_key: key };
    // The insert transaction is authoritative even if permission changed during POST.
    let failure = match store.save_connect_delivery(session, fingerprint, server, &delivery, protector).await
    {
        Ok(true) => {
            return Ok(Handoff {
                device: b.device,
                key: delivery.push_key,
                refresh: registration.refresh_bearer,
            });
        }
        Ok(false) => Failure::Denied,
        Err(_) => Failure::Local,
    };
    if removed(relay.remove(b).await) {
        return Err(failure);
    }
    Err(queue(store, server, b.device).await)
}

fn removed(result: Result<(), Remote>) -> bool {
    matches!(result, Ok(()) | Err(Remote::Missing | Remote::Gone))
}

// A failed insert rolls back the target too. The store exposes read/ack only;
// reserve a target without a delivery using the existing 0055 queue contract.
async fn queue(store: &Store, server: Uuid, device: Uuid) -> Failure {
    let result = sqlx::query(
        "INSERT INTO connect_delivery_targets(owner_id,server_id,device_id)
        VALUES ($1,$2,$3) ON CONFLICT DO NOTHING",
    )
    .bind(store.db.owner.to_string())
    .bind(server.to_string())
    .bind(device.to_string())
    .execute(&store.db.pool)
    .await;
    if result.is_ok_and(|r| r.rows_affected() == 1) {
        Failure::CleanupPending
    } else {
        Failure::CleanupRequired { server, device }
    }
}

/// One owner-scoped pass after withdrawal/logout or failed compensation.
/// Stop at the first failure (including RetryAfter); never consume an uncertain DELETE.
pub(in crate::connect) async fn revoke_pending(
    identity: &ServerIdentity,
    store: &Store,
) -> Result<usize, Failure> {
    drain(&identity.push_relay().ok_or(Failure::Disabled)?, identity.server_id, store).await
}

async fn drain(relay: &impl Central, server: Uuid, store: &Store) -> Result<usize, Failure> {
    let mut count = 0;
    for device in store.pending_connect_revocations(server).await.map_err(|_| Failure::Local)? {
        // No session survives logout. DELETE is scoped by server and device only.
        let binding = Binding { server, device, session: Uuid::nil() };
        match relay.remove(binding).await {
            Ok(()) | Err(Remote::Missing | Remote::Gone) => (),
            Err(e) => return Err(Failure::Relay(e)),
        }
        if store.ack_connect_revocation(server, device).await.map_err(|_| Failure::Local)? {
            count += 1;
        }
    }
    Ok(count)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::Db;
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    use std::cell::Cell;

    struct Mock {
        server: Uuid,
        device: Uuid,
        calls: Cell<usize>,
        deletes: Cell<usize>,
        remove_error: Cell<Option<Remote>>,
        withdraw: Option<Store>,
        setup_failed: bool,
    }

    impl Central for Mock {
        async fn register(&self, active: &ConnectDevice) -> Result<Registration, Remote> {
            assert!(active.push);
            self.calls.set(self.calls.get() + 1);
            if self.setup_failed {
                return Err(Remote::CleanupRequired(self.device));
            }
            if let Some(store) = &self.withdraw {
                assert!(store.delete_session(active.session).await.unwrap());
            }
            Ok(Registration {
                binding: Binding { server: self.server, session: active.session, device: self.device },
                refresh_bearer: self.device.simple().to_string().repeat(2),
            })
        }
        async fn remove(&self, b: Binding) -> Result<(), Remote> {
            assert_eq!((b.server, b.device), (self.server, self.device));
            self.deletes.set(self.deletes.get() + 1);
            self.remove_error.take().map_or(Ok(()), Err)
        }
    }

    struct Fixture {
        store: Store,
        session: Uuid,
        fp: String,
        protector: DeliveryProtector,
        relay: Mock,
        _dir: tempfile::TempDir,
    }

    impl Fixture {
        async fn new() -> anyhow::Result<Self> {
            let dir = tempfile::tempdir()?;
            let store =
                Store::new(Db::connect(&unum_test_db::for_path(&dir.path().join("enroll.db")).await?).await?);
            let session = store.create_session("phone", None).await?.0.id;
            let fp = URL_SAFE_NO_PAD.encode([3; 32]);
            assert!(store.register_connect_device(session, &fp, true, false).await?);
            Ok(Self {
                store,
                session,
                fp,
                protector: DeliveryProtector::new(&[4; 32])?,
                relay: Mock {
                    server: Uuid::new_v4(),
                    device: Uuid::new_v4(),
                    calls: Cell::new(0),
                    deletes: Cell::new(0),
                    remove_error: Cell::new(None),
                    withdraw: None,
                    setup_failed: false,
                },
                _dir: dir,
            })
        }
        async fn attempt(&self) -> Result<Handoff, Failure> {
            register(&self.relay, self.relay.server, &self.store, &self.protector, self.session, &self.fp)
                .await
        }
    }

    #[tokio::test]
    async fn sealed_once_and_logout_queues_removal() -> anyhow::Result<()> {
        let f = Fixture::new().await?;
        let server = f.relay.server;
        let handoff = f.attempt().await.unwrap();
        let stored = f.store.load_connect_delivery(f.session, &f.fp, server, &f.protector).await?.unwrap();
        handoff
            .deliver_once(async |id, key, refresh| {
                assert_eq!(id, stored.device_id);
                assert!(key == &stored.push_key.0 && key != &[4; 32]);
                assert!(refresh == id.simple().to_string().repeat(2));
                Ok(())
            })
            .await?;
        assert!(
            f.store
                .load_connect_delivery(f.session, &f.fp, server, &DeliveryProtector::new(&[5; 32])?)
                .await
                .is_err()
        );
        assert!(matches!(f.attempt().await, Err(Failure::AlreadyRegistered)));
        assert_eq!(f.relay.calls.get(), 1);
        assert_eq!(drain(&f.relay, server, &f.store).await.unwrap(), 0);
        assert!(f.store.delete_session(f.session).await?);
        assert_eq!(drain(&f.relay, server, &f.store).await.unwrap(), 1);
        assert_eq!(f.relay.deletes.get(), 1);
        Ok(())
    }

    #[tokio::test]
    async fn wrong_owner_pin_or_permission_never_calls_central() -> anyhow::Result<()> {
        let mut f = Fixture::new().await?;
        let other = f.store.scoped(Uuid::new_v4());
        assert!(matches!(
            register(&f.relay, f.relay.server, &other, &f.protector, f.session, &f.fp).await,
            Err(Failure::Denied)
        ));
        let fp = std::mem::replace(&mut f.fp, URL_SAFE_NO_PAD.encode([8; 32]));
        assert!(matches!(f.attempt().await, Err(Failure::Denied)));
        f.fp = fp;
        let actor = f.store.create_session("desktop", None).await?.0.id;
        assert!(f.store.set_connect_permissions(actor, f.session, false, false).await?);
        assert!(matches!(f.attempt().await, Err(Failure::Denied)));
        assert_eq!(f.relay.calls.get(), 0);
        Ok(())
    }

    #[tokio::test]
    async fn logout_during_registration_compensates() -> anyhow::Result<()> {
        let mut f = Fixture::new().await?;
        f.relay.withdraw = Some(f.store.clone());
        assert!(matches!(f.attempt().await, Err(Failure::Denied)));
        assert_eq!(f.relay.deletes.get(), 1);
        assert!(f.store.pending_connect_revocations(f.relay.server).await?.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn failed_compensation_and_setup_cleanup_survive_until_confirmed() -> anyhow::Result<()> {
        for setup_failed in [false, true] {
            let mut f = Fixture::new().await?;
            let server = f.relay.server;
            f.relay.setup_failed = setup_failed;
            if !setup_failed {
                f.relay.withdraw = Some(f.store.clone());
                f.relay.remove_error.set(Some(Remote::Uncertain));
            }
            assert!(matches!(f.attempt().await, Err(Failure::CleanupPending)));
            assert_eq!(f.relay.deletes.get(), usize::from(!setup_failed));
            f.relay.remove_error.set(Some(Remote::RetryAfter(5)));
            assert!(matches!(
                drain(&f.relay, server, &f.store).await,
                Err(Failure::Relay(Remote::RetryAfter(5)))
            ));
            assert_eq!(f.store.pending_connect_revocations(server).await?, vec![f.relay.device]);
            f.relay.remove_error.set(Some(Remote::Missing));
            assert_eq!(drain(&f.relay, server, &f.store).await.unwrap(), 1);
            assert!(f.store.pending_connect_revocations(server).await?.is_empty());
        }
        Ok(())
    }
}
