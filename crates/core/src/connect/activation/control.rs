//! Device consent is bound to the authenticated session, never a request argument.
use super::Active;
use unum_proto::connect::stream::{Frame, Kind, PUSH_ID};
use uuid::Uuid;

fn reply(payload: &[u8]) -> Frame {
    Frame { kind: Kind::PushReply, id: PUSH_ID, payload: payload.to_vec() }
}

pub(super) async fn control(active: &Active, command: impl AsRef<[u8]>) -> Frame {
    // Native controls can only withdraw consent. Opt-ins use /api/connect/notifications.
    if command.as_ref() != b"disable" {
        return reply(b"unavailable");
    }
    if !active.permitted().await.unwrap_or(false) {
        return reply(b"denied");
    }
    let store = &active.scope.store;
    // A new epoch distinguishes user withdrawal from an administrator block.
    // Never clear an existing block or change the remote grant.
    let result = sqlx::query(
        "UPDATE connect_devices SET push=0,push_epoch=$4
         WHERE owner_id=$1 AND session_id=$2 AND fingerprint=$3
         AND EXISTS (SELECT 1 FROM sessions s JOIN accounts a ON a.id=s.owner_id
         WHERE s.id=connect_devices.session_id AND s.owner_id=connect_devices.owner_id AND a.status='active')",
    )
    .bind(store.db.owner.to_string())
    .bind(active.session.id.to_string())
    .bind(&active.fingerprint)
    .bind(Uuid::new_v4().to_string())
    .execute(&store.db.pool)
    .await;
    match result {
        Ok(update) if update.rows_affected() == 1 => {
            store.revocations.send_replace(());
            reply(b"disabled")
        }
        Ok(_) => reply(b"denied"),
        Err(_) => reply(b"unavailable"),
    }
}

#[cfg(test)]
mod tests {
    use super::super::read::tests::fixture;
    use super::*;
    use crate::store::connect::delivery::{ConnectDelivery, DeliveryProtector, PushKey};
    use unum_proto::connect::PatchConnectDevice;

    #[tokio::test]
    async fn native_enable_rejected_and_withdrawal_preserves_remote_and_admin_block() -> anyhow::Result<()> {
        let (_app, mut active) = fixture().await?;
        let store = &active.scope.store;
        let id = active.session.id;
        let fp = active.fingerprint.clone();
        sqlx::query("UPDATE connect_devices SET remote=1 WHERE session_id=$1")
            .bind(id.to_string())
            .execute(&store.db.pool)
            .await?;
        let server = Uuid::new_v4();
        let remote = Uuid::new_v4();
        assert!(store.save_connect_remote(id, &fp, server, remote).await?);
        assert_eq!(control(&active, b"enable").await.payload, b"unavailable");
        assert!(!store.connect_device(id, &fp).await?.unwrap().push);

        // Existing paired device with an encrypted delivery key.
        sqlx::query("UPDATE connect_devices SET push=1 WHERE session_id=$1")
            .bind(id.to_string())
            .execute(&store.db.pool)
            .await?;
        let delivery = ConnectDelivery { device_id: Uuid::new_v4(), push_key: PushKey([7; 32]) };
        let protector = DeliveryProtector::new(&[1; 32])?;
        assert!(store.save_connect_delivery(id, &fp, server, &delivery, &protector).await?);
        active.fingerprint = "B".repeat(43);
        assert_eq!(control(&active, b"disable").await.payload, b"denied");
        active.fingerprint = fp.clone();
        assert_eq!(control(&active, b"enable").await.payload, b"unavailable");
        let stored = store.load_connect_delivery(id, &fp, server, &protector).await?.unwrap();
        assert!(stored.push_key.0 == delivery.push_key.0);
        let changes = store.revocations.subscribe();
        assert_eq!(control(&active, b"disable").await.payload, b"disabled");
        assert!(changes.has_changed()?);
        assert_eq!(store.pending_connect_revocations(server).await?, vec![delivery.device_id]);
        let blocked = async || {
            sqlx::query_scalar::<_, i64>("SELECT push_blocked FROM connect_devices WHERE session_id=$1")
                .bind(id.to_string())
                .fetch_one(&store.db.pool)
                .await
        };
        assert_eq!(blocked().await?, 0);
        let actor = store.create_session("desktop", None).await?.0.id;
        assert!(store.patch_connect_device(actor, id, PatchConnectDevice::Push(())).await?);
        assert_eq!(control(&active, b"disable").await.payload, b"disabled");
        assert_eq!(control(&active, b"enable").await.payload, b"unavailable");
        assert_eq!(blocked().await?, 1);
        assert!(!store.connect_device(id, &fp).await?.unwrap().push);
        assert!(store.connect_remote_active(server, id, remote).await?);
        Ok(())
    }
}
