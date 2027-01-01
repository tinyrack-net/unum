//! One invitation per authenticated mTLS stream. Never log frames or propagate
//! decoder, transport or database diagnostics across the pairing boundary.
use std::time::Duration;

use anyhow::{Result, anyhow, ensure};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::time::timeout;
use uuid::Uuid;

use super::{ServerIdentity, push, relay};
use crate::store::{Session, Store, now};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};

use unum_proto::connect::{
    CONNECT_PAIR_FRAME_BYTES, ConnectPairRequest as Request, ConnectPairResponse as Response,
};

const IO_LIMIT: Duration = Duration::from_secs(10);

async fn read<S: AsyncRead + Unpin>(io: &mut BufReader<S>) -> Result<Request> {
    let mut frame = Vec::new();
    io.take(CONNECT_PAIR_FRAME_BYTES as u64).read_until(b'\n', &mut frame).await?;
    ensure!(frame.pop() == Some(b'\n'), "missing terminator");
    serde_json::from_slice(&frame).map_err(|_| anyhow!("invalid frame"))
}

async fn write<S: AsyncWrite + Unpin>(io: &mut S, reply: Response) -> Result<()> {
    let mut frame = serde_json::to_vec(&reply)?;
    frame.push(b'\n');
    ensure!(frame.len() <= CONNECT_PAIR_FRAME_BYTES, "invalid reply");
    io.write_all(&frame).await?;
    io.flush().await?;
    Ok(())
}

/// Provision only the permissions approved on the stored device. Neither the
/// mobile client nor the relay can choose the account or supply a destination.
async fn provision(
    identity: &ServerIdentity,
    store: &Store,
    session: &Session,
    fingerprint: &str,
    token: String,
) -> Result<Response> {
    let owner = store.scoped(session.owner);
    let device =
        owner.connect_device(session.id, fingerprint).await?.ok_or_else(|| anyhow!("device not active"))?;
    let mut remote = None;
    let mut push = None;
    if device.remote {
        let handoff = relay::enroll::after_pair(identity, store, session, fingerprint)
            .await
            .map_err(|_| anyhow!("remote enrollment failed"))?;
        handoff
            .deliver_once(async |device_id, refresh| {
                remote = Some(unum_proto::connect::RemoteHandoff { device_id, refresh: refresh.to_owned() });
                Ok(())
            })
            .await?;
    }
    if device.push {
        let handoff = push::enroll::after_pair(identity, store, session, fingerprint)
            .await
            .map_err(|_| anyhow!("push enrollment failed"))?;
        handoff
            .deliver_once(async |device_id, key, refresh| {
                push = Some(unum_proto::connect::PushHandoff {
                    device_id,
                    refresh: refresh.to_owned(),
                    key: URL_SAFE_NO_PAD.encode(key),
                });
                Ok(())
            })
            .await?;
    }
    let current =
        owner.connect_device(session.id, fingerprint).await?.ok_or_else(|| anyhow!("device revoked"))?;
    ensure!(current.push == push.is_some() && current.remote == remote.is_some(), "grants changed");
    let relay_origin = if remote.is_some() || push.is_some() {
        let origin = identity
            .relay_origin()
            .filter(|s| super::valid_origin(s))
            .ok_or_else(|| anyhow!("missing relay origin"))?;
        Some(origin.trim_end_matches('/').to_owned())
    } else {
        None
    };
    Ok(Response::Paired {
        session_id: session.id,
        account_id: session.owner,
        token,
        remote,
        push: push.map(Box::new),
        relay_origin,
        direct_origin: identity.direct_url.as_deref().map(|value| value.trim_end_matches('/').to_owned()),
    })
}

/// `fingerprint` must come from verification of this exact TLS connection.
/// No resume or retry, including after a failed final write.
pub(crate) async fn serve<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    store: &Store,
    fingerprint: &str,
    identity: &ServerIdentity,
    expected_invite: Option<Uuid>,
) -> Result<()> {
    let mut io = BufReader::new(stream);
    let result =
        timeout(Duration::from_secs(310), exchange(&mut io, store, fingerprint, identity, expected_invite))
            .await;
    let Ok(Ok((session, token, expires, lease))) = result else {
        let _ = timeout(IO_LIMIT, write(io.get_mut(), Response::Error {})).await;
        let _ = timeout(IO_LIMIT, io.get_mut().shutdown()).await;
        anyhow::bail!("pairing failed");
    };
    // Keep enrollment alive if the owning socket is cancelled during an outbound
    // request. A dropped receiver cannot claim the result of this attempt.
    let (tx, rx) = tokio::sync::oneshot::channel();
    let (ack, accepted) = tokio::sync::oneshot::channel();
    let relay = identity.active_relay();
    let identity = identity.clone();
    let store = store.clone();
    let fingerprint = fingerprint.to_owned();
    let enrollment = async move {
        let _lease = lease;
        let result = provision(&identity, &store, &session, &fingerprint, token).await;
        if let Ok(reply) = result
            && now() < expires
            && tx.send(reply).is_ok()
            && accepted.await.is_ok()
        {
            return;
        }
        let owner = store.scoped(session.owner);
        let _ = owner.delete_session(session.id).await;
        let _ = relay::enroll::revoke_pending(&identity, &owner).await;
        let _ = push::enroll::revoke_pending(&identity, &owner).await;
    };
    if let Some(relay) = relay {
        relay.spawn(enrollment);
    } else {
        tokio::spawn(enrollment);
    }
    let reply = rx.await.unwrap_or(Response::Error {});
    let paired = matches!(reply, Response::Paired { .. });
    let sent = timeout(IO_LIMIT, write(io.get_mut(), reply)).await;
    if paired && matches!(sent, Ok(Ok(()))) {
        let _ = ack.send(());
    } else {
        drop(ack);
    }
    let _ = timeout(IO_LIMIT, io.get_mut().shutdown()).await;
    ensure!(paired && matches!(sent, Ok(Ok(()))), "pairing failed");
    Ok(())
}

async fn exchange<S: AsyncRead + AsyncWrite + Unpin>(
    io: &mut BufReader<S>,
    store: &Store,
    fingerprint: &str,
    identity: &ServerIdentity,
    expected_invite: Option<Uuid>,
) -> Result<(Session, String, u64, Option<tokio::sync::OwnedRwLockReadGuard<()>>)> {
    let Request::Claim { server_id: target, invite_id, secret, name } = timeout(IO_LIMIT, read(io)).await??
    else {
        anyhow::bail!("claim required");
    };
    ensure!(
        target == identity.server_id
            && expected_invite.is_none_or(|id| id == invite_id)
            && !name.chars().any(char::is_control)
            && name.chars().count() <= 80,
        "invalid claim"
    );
    ensure!(store.claim_connect_invite(invite_id, &secret, &name, fingerprint).await?, "claim refused");
    let mut first = true;
    loop {
        let (expires, approved) = store
            .connect_claim_status(invite_id, &secret, fingerprint)
            .await?
            .ok_or_else(|| anyhow!("claim unavailable"))?;
        ensure!(expires > now(), "expired");
        let reply = if first {
            first = false;
            Response::Claimed {}
        } else if approved {
            // Never wait for a writer which may itself be draining this socket.
            let lease =
                identity.registration.as_ref().map(|c| c.enrollment.clone().try_read_owned()).transpose()?;
            ensure!(!identity.push_only(), "pairing disabled");
            let (session, token) = store
                .consume_connect_invite(invite_id, &secret, fingerprint)
                .await?
                .ok_or_else(|| anyhow!("claim unavailable"))?;
            return Ok((session, token, expires, lease));
        } else {
            Response::Pending {}
        };
        let pending = matches!(reply, Response::Pending {});
        timeout(IO_LIMIT, write(io.get_mut(), reply)).await??;
        let remaining = Duration::from_secs(expires.saturating_sub(now()));
        ensure!(
            matches!(timeout(IO_LIMIT.min(remaining), read(io)).await??, Request::Poll {}),
            "poll required"
        );
        // Bound repeated database reads even if a peer pipelines polls.
        if pending {
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{db::Db, store::connect::IssuedInvite};
    use tokio::io::{DuplexStream, duplex};

    struct Fixture {
        store: Store,
        actor: Uuid,
        invite: IssuedInvite,
        server: Uuid,
        fingerprint: String,
        _dir: tempfile::TempDir,
    }

    impl Fixture {
        async fn new() -> Result<Self> {
            let dir = tempfile::tempdir()?;
            let db = Db::connect(&unum_test_db::for_path(&dir.path().join("pair.db")).await?).await?;
            let store = Store::new(db);
            let actor = store.create_session("desktop", None).await?.0.id;
            let invite = store.issue_connect_invite(actor, now() + 300, false, false).await?.unwrap();
            Ok(Self { store, actor, invite, server: Uuid::new_v4(), fingerprint: "A".repeat(43), _dir: dir })
        }

        fn open(&self) -> (BufReader<DuplexStream>, tokio::task::JoinHandle<Result<()>>) {
            let (client, peer) = duplex(16384);
            let (store, fp, id) = (self.store.clone(), self.fingerprint.clone(), self.server);
            let task = tokio::spawn(async move {
                let mut identity = crate::connect::test_identity()?;
                identity.server_id = id;
                serve(peer, &store, &fp, &identity, None).await
            });
            (BufReader::new(client), task)
        }

        fn claim(&self) -> serde_json::Value {
            serde_json::json!({"type":"claim","server_id":self.server,"invite_id":self.invite.id,
                "secret":self.invite.secret,"name":"phone"})
        }

        async fn reject(&self, bytes: &[u8]) -> Result<()> {
            let (mut client, task) = self.open();
            client.get_mut().write_all(bytes).await?;
            client.get_mut().shutdown().await?;
            let error = timeout(Duration::from_secs(3), task).await??.unwrap_err();
            assert_eq!(error.to_string(), "pairing failed");
            assert!(!format!("{error:?}").contains(&self.invite.secret));
            assert!(matches!(receive(&mut client).await?, Response::Error {}));
            assert!(client.fill_buf().await?.is_empty());
            Ok(())
        }
    }

    const POLL: &[u8] = b"{\"type\":\"poll\"}\n";

    async fn receive(client: &mut BufReader<DuplexStream>) -> Result<Response> {
        let mut line = Vec::new();
        timeout(Duration::from_secs(3), client.read_until(b'\n', &mut line)).await??;
        assert_eq!(line.last(), Some(&b'\n'));
        serde_json::from_slice(&line).map_err(|_| anyhow!("bad reply"))
    }

    #[tokio::test]
    async fn only_explicit_approval_returns_one_bound_session() -> Result<()> {
        let f = Fixture::new().await?;
        let (mut client, task) = f.open();
        let claim = format!("{}\n", f.claim());
        client.get_mut().write_all(claim.as_bytes()).await?;
        assert!(matches!(receive(&mut client).await?, Response::Claimed {}));
        f.reject(claim.as_bytes()).await?;
        let id = f.invite.id;
        assert!(!f.store.approve_connect_invite(f.actor, id, &"E".repeat(43)).await?);
        client.get_mut().write_all(POLL).await?;
        assert!(matches!(receive(&mut client).await?, Response::Pending {}));
        assert_eq!(f.store.sessions().await.len(), 1);
        assert!(f.store.approve_connect_invite(f.actor, id, &f.fingerprint).await?);
        client.get_mut().write_all(&POLL.repeat(2)).await?;
        let Response::Paired { session_id, account_id, token, .. } = receive(&mut client).await? else {
            panic!("not paired")
        };
        timeout(Duration::from_secs(3), task).await???;
        assert!(client.fill_buf().await?.is_empty());
        let session = f.store.resolve(&token).await?.unwrap();
        assert_eq!(session.id, session_id);
        assert_eq!(session.owner, account_id);
        assert!(f.store.connect_device(session_id, &f.fingerprint).await?.is_some());
        f.reject(claim.as_bytes()).await?;
        assert_eq!(f.store.sessions().await.len(), 2);
        Ok(())
    }

    #[tokio::test]
    async fn rejects_untrusted_identity_wrong_target_and_bad_frames_before_claim() -> Result<()> {
        let f = Fixture::new().await?;
        let mut wrong = f.claim();
        wrong["server_id"] = Uuid::new_v4().to_string().into();
        let mut forged = f.claim();
        forged["fingerprint"] = f.fingerprint.clone().into();
        let mut bad = f.claim();
        bad["secret"] = "E".repeat(43).into();
        let mut spoofed = f.claim();
        spoofed["account_id"] = Uuid::new_v4().to_string().into();
        for value in [wrong, forged, bad, spoofed] {
            f.reject(format!("{value}\n").as_bytes()).await?;
        }
        f.reject(POLL).await?;
        f.reject(f.claim().to_string().as_bytes()).await?;
        f.reject(format!("{}{}\n", " ".repeat(CONNECT_PAIR_FRAME_BYTES), f.claim()).as_bytes()).await?;
        assert!(f.store.connect_invite(f.actor, f.invite.id).await?.unwrap().fingerprint.is_none());
        Ok(())
    }

    #[tokio::test]
    async fn cancellation_expiry_and_invalid_second_frames_are_terminal() -> Result<()> {
        for case in ["cancel", "expire", "spoof", "reclaim"] {
            let f = Fixture::new().await?;
            let (mut client, task) = f.open();
            let claim = format!("{}\n", f.claim());
            client.get_mut().write_all(claim.as_bytes()).await?;
            assert!(matches!(receive(&mut client).await?, Response::Claimed {}));
            assert!(f.store.approve_connect_invite(f.actor, f.invite.id, &f.fingerprint).await?);
            let frame: &[u8] = match case {
                "cancel" => {
                    assert!(f.store.cancel_connect_invite(f.actor, f.invite.id).await?);
                    POLL
                }
                "expire" => {
                    sqlx::query("UPDATE connect_invites SET expires_at=1 WHERE id=$1")
                        .bind(f.invite.id.to_string())
                        .execute(&f.store.db.pool)
                        .await?;
                    POLL
                }
                "spoof" => b"{\"type\":\"poll\",\"fingerprint\":\"fake\"}\n",
                _ => claim.as_bytes(),
            };
            client.get_mut().write_all(frame).await?;
            assert!(matches!(receive(&mut client).await?, Response::Error {}));
            assert!(timeout(Duration::from_secs(3), task).await??.is_err());
            assert_eq!(f.store.sessions().await.len(), 1);
        }
        Ok(())
    }
}
