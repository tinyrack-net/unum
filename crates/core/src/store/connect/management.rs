//! Device management is scoped to a live direct login, not a paired bearer.
use super::*;
use unum_proto::connect::PatchConnectDevice;

pub(crate) struct DeviceListing {
    pub session: Uuid,
    pub name: String,
    pub fingerprint: String,
    pub push: bool,
    pub remote: bool,
    pub created_at: u64,
    pub last_seen: u64,
    pub platform: Option<String>,
}

impl DeviceListing {
    pub(super) fn from_row(row: AnyRow) -> Result<Self> {
        let created_at = row.try_get::<i64, _>("created_at")?.try_into()?;
        let last_seen = row.try_get::<i64, _>("last_seen")?.try_into()?;
        let platform = row.try_get("platform")?;
        let ConnectDevice { session, name, fingerprint, push, remote } = device(row)?;
        Ok(Self { session, name, fingerprint, push, remote, created_at, last_seen, platform })
    }
}

// Authorize as part of the write, including for requests racing logout. Never
// derive a grant from a previous read: concurrent withdrawals must commute.
macro_rules! direct_actor {
    () => {
        " AND EXISTS (SELECT 1 FROM sessions actor JOIN accounts a ON a.id=actor.owner_id
            WHERE actor.owner_id=$1 AND actor.id=$3 AND a.status='active'
            AND NOT EXISTS (SELECT 1 FROM connect_devices paired WHERE paired.session_id=actor.id))"
    };
}

impl Store {
    pub(crate) async fn patch_connect_device(
        &self,
        actor: Uuid,
        session: Uuid,
        patch: PatchConnectDevice,
    ) -> Result<bool> {
        let owner = self.db.owner.to_string();
        let target = session.to_string();
        let actor = actor.to_string();
        let statement = match patch {
            PatchConnectDevice::Name(name) => {
                let Some(name) = connect_device_name(&name) else { return Ok(false) };
                let result = sqlx::query(concat!(
                    "UPDATE sessions SET name=$4 WHERE owner_id=$1 AND id=$2
                    AND EXISTS (SELECT 1 FROM connect_devices d WHERE d.owner_id=$1 AND d.session_id=$2)",
                    direct_actor!()
                ))
                .bind(owner)
                .bind(target)
                .bind(actor)
                .bind(name)
                .execute(&self.db.pool)
                .await?;
                if result.rows_affected() == 0 {
                    return Ok(false);
                }
                self.db.changed("sessions");
                return Ok(true);
            }
            // Only the corresponding UPDATE OF trigger should detach its central target.
            PatchConnectDevice::Push(()) => concat!(
                "UPDATE connect_devices SET push=0 WHERE owner_id=$1 AND session_id=$2",
                direct_actor!()
            ),
            PatchConnectDevice::Remote(()) => concat!(
                "UPDATE connect_devices SET remote=0 WHERE owner_id=$1 AND session_id=$2",
                direct_actor!()
            ),
        };
        let result =
            sqlx::query(statement).bind(owner).bind(target).bind(actor).execute(&self.db.pool).await?;
        if result.rows_affected() == 0 {
            return Ok(false);
        }
        // Wake active transports for a fresh grant check; direct paths stay live.
        self.revocations.send_replace(());
        Ok(true)
    }
}
