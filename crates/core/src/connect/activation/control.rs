//! Device consent is bound to the authenticated session, never a request argument.
use super::{Active, ServerIdentity};
use crate::{connect::push::enroll, store::Store};
use tokio::sync::oneshot;
use unum_proto::connect::stream::{Frame, Kind, PUSH_ID};
use uuid::Uuid;

macro_rules! live {
    () => {
        " WHERE owner_id=$1 AND session_id=$2 AND fingerprint=$3
 AND EXISTS (SELECT 1 FROM sessions s JOIN accounts a ON a.id=s.owner_id
 WHERE s.id=connect_devices.session_id AND s.owner_id=connect_devices.owner_id AND a.status='active')"
    };
}

impl Store {
    pub(in crate::connect) async fn connect_push_allowed(&self, id: Uuid, fp: &str) -> anyhow::Result<bool> {
        Ok(sqlx::query(concat!(
            "SELECT session_id FROM connect_devices",
            live!(),
            " AND remote=1 AND push_blocked=0"
        ))
        .bind(self.db.owner.to_string())
        .bind(id.to_string())
        .bind(fp)
        .fetch_optional(&self.db.pool)
        .await?
        .is_some())
    }
}

struct Device {
    store: Store,
    id: Uuid,
    fp: String,
    epoch: Uuid,
}
impl Device {
    // Only explicit enable may claim a fresh epoch. An interrupted handoff
    // (including a process crash) needs disable first, never a bearer replay.
    async fn change(&self, enable: bool, expected: Option<Uuid>) -> anyhow::Result<bool> {
        let sql = match (enable, expected) {
            (true, _) => concat!(
                "UPDATE connect_devices SET push=1,push_epoch=$4",
                live!(),
                " AND remote=1 AND push=0 AND push_blocked=0"
            ),
            (false, None) => concat!("UPDATE connect_devices SET push=0,push_epoch=$4", live!()),
            (false, Some(_)) => {
                "UPDATE connect_devices SET push=0,push_epoch=$4
                WHERE owner_id=$1 AND session_id=$2 AND fingerprint=$3 AND push_epoch=$5 AND push=1"
            }
        };
        let mut query = sqlx::query(sql)
            .bind(self.store.db.owner.to_string())
            .bind(self.id.to_string())
            .bind(&self.fp)
            .bind(if enable { self.epoch } else { Uuid::new_v4() }.to_string());
        if let Some(expected) = expected {
            query = query.bind(expected.to_string());
        }
        let changed = query.execute(&self.store.db.pool).await?.rows_affected() == 1;
        if changed && !enable {
            self.store.revocations.send_replace(());
        }
        Ok(changed)
    }
    async fn rollback(&self) -> anyhow::Result<bool> {
        self.change(false, Some(self.epoch)).await
    }
    async fn current(&self) -> bool {
        matches!(
            sqlx::query(concat!(
                "SELECT session_id FROM connect_devices",
                live!(),
                " AND remote=1 AND push=1 AND push_blocked=0 AND push_epoch=$4"
            ))
            .bind(self.store.db.owner.to_string())
            .bind(self.id.to_string())
            .bind(&self.fp)
            .bind(self.epoch.to_string())
            .fetch_optional(&self.store.db.pool)
            .await,
            Ok(Some(_))
        )
    }
}

pub(super) struct Reply {
    pub frame: Frame,
    pub ack: Option<oneshot::Sender<()>>,
}
fn reply(payload: &[u8]) -> Reply {
    Reply { frame: Frame { kind: Kind::PushReply, id: PUSH_ID, payload: payload.to_vec() }, ack: None }
}

// One server process owns this store. Keep a session reserved across the
// outbound POST, insert and write acknowledgement (even on mux cancellation).
struct Reservation(Uuid);
static BUSY: std::sync::LazyLock<std::sync::Mutex<std::collections::HashSet<Uuid>>> =
    std::sync::LazyLock::new(Default::default);
impl Drop for Reservation {
    fn drop(&mut self) {
        BUSY.lock().unwrap().remove(&self.0);
    }
}

pub(super) async fn control(active: &Active, identity: &ServerIdentity, enable: bool) -> Reply {
    // Older clients may withdraw consent, but must never receive a central
    // registration credential. New opt-ins use the typed notifications API.
    if enable {
        return reply(b"unavailable");
    }
    legacy_control(active, identity, false).await
}

async fn legacy_control(active: &Active, identity: &ServerIdentity, enable: bool) -> Reply {
    if !active.permitted().await.unwrap_or(false) {
        return reply(b"denied");
    }
    let device = Device {
        store: active.scope.store.clone(),
        id: active.session.id,
        fp: active.fingerprint.clone(),
        epoch: Uuid::new_v4(),
    };
    if !BUSY.lock().unwrap().insert(device.id) {
        return reply(b"denied");
    }
    let guard = Reservation(device.id);
    if !enable {
        return match device.change(false, None).await {
            Ok(true) => reply(b"disabled"),
            Ok(false) => reply(b"denied"),
            Err(_) => reply(b"unavailable"),
        };
    }
    if !identity.post_pair_push_enabled() {
        return reply(b"unavailable");
    }
    let Some(relay) = identity.active_relay() else { return reply(b"unavailable") };
    let (send, recv) = oneshot::channel();
    let server = identity.clone();
    relay.spawn(async move {
        let _guard = guard;
        match device.change(true, None).await {
            Ok(true) => (),
            Ok(false) => {
                let _ = send.send(reply(b"denied"));
                return;
            }
            Err(_) => {
                let _ = send.send(reply(b"unavailable"));
                return;
            }
        }
        let result = enroll::post_pair(&server, &device.store, device.id, &device.fp).await;
        let denied = matches!(result, Err(enroll::Failure::Denied));
        let (ack, accepted) = oneshot::channel();
        if let Ok(handoff) = result
            && device.current().await
            && !send.is_closed()
        {
            let mut response = reply(&[]);
            let _ = handoff
                .deliver_once(async |id, key, refresh| {
                    response.frame.payload.extend(id.as_bytes());
                    response.frame.payload.extend(refresh.as_bytes());
                    response.frame.payload.extend(key);
                    Ok(())
                })
                .await;
            response.ack = Some(ack);
            if send.send(response).is_ok() && accepted.await.is_ok() {
                return;
            }
        } else {
            let _ = device.rollback().await;
            let _ = send.send(if denied { reply(b"denied") } else { reply(b"unavailable") });
            return;
        }
        let _ = device.rollback().await;
    });
    let Ok(response) = recv.await else { return reply(b"unavailable") };
    if response.ack.is_some()
        && (!active.permitted().await.unwrap_or(false)
            || !matches!(active.scope.store.connect_device(active.session.id,&active.fingerprint).await, Ok(Some(d)) if d.push && d.remote))
    {
        return reply(b"denied");
    }
    response
}

#[cfg(test)]
mod tests {
    use super::super::read::tests::fixture;
    use super::*;
    use crate::store::connect::delivery::DeliveryProtector;
    use unum_proto::connect::PatchConnectDevice;

    #[tokio::test]
    async fn consent_is_scoped_and_administrator_withdrawal_is_sticky() -> anyhow::Result<()> {
        let (_app, active) = fixture().await?;
        let store = &active.scope.store;
        let id = active.session.id;
        let fp = &active.fingerprint;
        let actor = store.create_session("desktop", None).await?.0.id;
        let d = Device { store: store.clone(), id, fp: fp.clone(), epoch: Uuid::new_v4() };
        assert!(!d.change(true, None).await?);
        sqlx::query("UPDATE connect_devices SET remote=1 WHERE session_id=$1")
            .bind(id.to_string())
            .execute(&store.db.pool)
            .await?;
        assert!(!store.scoped(Uuid::new_v4()).connect_push_allowed(id, fp).await?);
        assert!(!store.connect_push_allowed(id, "wrong").await?);
        assert!(store.connect_push_allowed(id, fp).await?);
        assert!(d.change(true, None).await?);
        assert!(!d.change(true, None).await?);
        assert!(d.rollback().await?);
        assert!(store.connect_push_allowed(id, fp).await?);
        assert!(store.patch_connect_device(actor, id, PatchConnectDevice::Push(())).await?);
        assert!(d.change(false, None).await?);
        assert!(!store.connect_push_allowed(id, fp).await?);
        assert!(!d.change(true, None).await?);
        assert!(store.connect_device(id, fp).await?.unwrap().remote);
        Ok(())
    }

    #[tokio::test]
    async fn synthetic_native_handoff_replay_and_disable_keep_remote() -> anyhow::Result<()> {
        use axum::{
            Json, Router,
            http::StatusCode,
            routing::{post, put},
        };
        let (_app, active) = fixture().await?;
        let store = &active.scope.store;
        let id = active.session.id;
        let fp = &active.fingerprint;
        sqlx::query("UPDATE connect_devices SET remote=1 WHERE session_id=$1")
            .bind(id.to_string())
            .execute(&store.db.pool)
            .await?;
        let mut identity = crate::connect::test_identity()?;
        let server = identity.server_id;
        let remote = Uuid::new_v4();
        assert!(store.save_connect_remote(id, fp, server, remote).await?);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        identity.mock_relay(listener.local_addr()?, &"f".repeat(64))?;
        identity.protection = Some(DeliveryProtector::new(&[1; 32])?.into());
        let device = Uuid::new_v4();
        let path = format!("/v1/servers/{server}/devices");
        let mock = Router::new()
            .route(
                &path,
                post(move || async move {
                    (
                        StatusCode::CREATED,
                        Json(serde_json::json!({"deviceId":device,"refreshBearer":"a".repeat(64)})),
                    )
                }),
            )
            .route(&format!("{path}/{device}/grants/push"), put(|| async { StatusCode::NO_CONTENT }));
        let server_task = tokio::spawn(async move { axum::serve(listener, mock).await.unwrap() });
        let result = legacy_control(&active, &identity, true).await;
        assert_eq!(result.frame.encode()?.len(), 121);
        let bytes = &result.frame.payload;
        assert!(bytes[..16] == *device.as_bytes() && bytes[16..80] == [b'a'; 64]);
        let stored = store
            .load_connect_delivery(id, fp, server, identity.delivery_protector().unwrap())
            .await?
            .unwrap();
        assert!(bytes[80..] == stored.push_key.0);
        assert_eq!(legacy_control(&active, &identity, true).await.frame.payload, b"denied");
        result.ack.unwrap().send(()).unwrap();
        tokio::task::yield_now().await;
        assert_eq!(legacy_control(&active, &identity, true).await.frame.payload, b"denied");
        assert_eq!(
            control(&active, &crate::connect::test_identity()?, false).await.frame.payload,
            b"disabled"
        );
        assert_eq!(store.pending_connect_revocations(server).await?, vec![device]);
        assert!(store.connect_remote_active(server, id, remote).await?);
        assert!(store.connect_push_allowed(id, fp).await?);
        server_task.abort();
        Ok(())
    }
}
