//! A response belongs to exactly one disposable worker, not its shared tool
//! budget. No producer task or read-ahead queue. Dropping the host closes all
//! outstanding responses, including on wall timeout and worker termination.
use super::{
    exchange::Reply,
    outgoing::{Destination, Sink},
    transport,
};
use anyhow::{Result, ensure};
use axum::body::{Body, BodyDataStream, Bytes};
use futures::TryStreamExt;
use serde_json::json;
use std::{collections::BTreeMap, time::Duration};
use tokio::time::{Instant, timeout_at};
use unum_proto::runtime::{Fetch, ResourcePolicy, RuntimeFault};
use vault::{Http, Vault};

pub(super) use unum_proto::runtime::pipe::CHUNK;
#[derive(Default)]
pub(super) struct Streams {
    next: u64,
    pub(super) external_write: bool,
    open: BTreeMap<u64, Incoming>,
    pub(super) sinks: BTreeMap<u64, Sink>,
    pub(super) staged: Vec<unum_proto::client::Attachment>,
    pub(super) pushed: Option<Bytes>,
}
struct Incoming {
    body: BodyDataStream,
    pending: Bytes,
    deadline: Option<Instant>,
    ms: u64,
    read: bool,
    policy: ResourcePolicy,
}
fn fault(code: &str) -> RuntimeFault {
    RuntimeFault { code: code.into(), actual: None, limit: None, unit: None }
}
impl Streams {
    pub(super) fn capacity(&self, limit: u64) -> Result<()> {
        if (self.open.len() + self.sinks.len()) as u64 >= limit {
            return Err(transport::fetch_fault(
                "FETCH_STREAM_LIMIT",
                Some((self.open.len() + self.sinks.len()) as u64 + 1),
                limit,
                "count",
            )
            .into());
        }
        Ok(())
    }
    fn insert(
        &mut self,
        body: Body,
        deadline: Option<Instant>,
        ms: u64,
        read: bool,
        policy: ResourcePolicy,
    ) -> u64 {
        self.next += 1;
        self.open.insert(
            self.next,
            Incoming { body: body.into_data_stream(), pending: Bytes::new(), deadline, ms, read, policy },
        );
        self.next
    }
    pub(super) fn save(
        &mut self,
        id: u64,
        name: String,
        store: crate::attachments::Attachments,
        policy: ResourcePolicy,
    ) -> Result<Reply> {
        self.capacity(policy.fetch_streams)?;
        ensure!(id > 0 && !self.sinks.contains_key(&id), "invalid file stream");
        self.sinks.insert(id, Sink::file(store, name, policy));
        Ok(Reply::Data(json!({})))
    }
    pub(super) async fn push(&mut self, id: u64, length: usize) -> Result<Reply> {
        let bytes = self.pushed.take().ok_or_else(|| fault("WORKER_PROTOCOL_ERROR"))?;
        ensure!(bytes.len() == length && length <= CHUNK, "invalid push length");
        self.sinks.get_mut(&id).ok_or_else(|| fault("FETCH_STREAM_CLOSED"))?.push(bytes).await
    }
    pub(super) async fn finish(&mut self, id: u64, cancel: bool) -> Result<Reply> {
        let sink = self.sinks.remove(&id).ok_or_else(|| fault("FETCH_STREAM_CLOSED"))?;
        match sink.finish(cancel).await? {
            None => Ok(Reply::Data(json!({}))),
            Some(Destination::File(file)) => {
                let value = json!({"id":file.id,"name":file.name,"size":file.size,"type":file.mime});
                self.staged.push(file);
                Ok(Reply::Data(value))
            }
            Some(Destination::Network(head, body, deadline, ms, policy)) => {
                let mut value = json!(head);
                if !matches!(head.status, 204 | 205 | 304) {
                    value["stream"] = json!(self.insert(body, deadline, ms, false, policy));
                }
                Ok(Reply::Data(value))
            }
        }
    }
    pub(super) async fn start(
        &mut self,
        vault: &Vault,
        f: &Fetch,
        scope: impl Fn(&reqwest::Url) -> bool,
        policy: ResourcePolicy,
        approval_ms: u64,
    ) -> Result<Reply> {
        ensure!(matches!(f.redirect.as_str(), "" | "manual" | "error" | "follow"), "invalid redirect mode");
        // Reject before sending anything, especially a non-idempotent request.
        self.capacity(policy.fetch_streams)?;
        if let Some(id) = f.upload {
            ensure!(id > 0 && !self.sinks.contains_key(&id), "invalid upload stream");
            ensure!(
                !matches!(f.method.as_str(), "GET" | "HEAD")
                    && f.body.is_none()
                    && f.secret_body.is_none()
                    && f.sign.is_none(),
                "invalid upload request"
            );
            self.external_write = true;
            self.sinks.insert(id, Sink::upload(vault.clone(), f.clone(), policy).await?);
            return Ok(Reply::Data(json!({"upload":id,"approval_ms":approval_ms})));
        }
        self.external_write |= !matches!(f.method.as_str(), "GET" | "HEAD");
        let total = Http::transfer_ms(f.timeout_ms, policy);
        let ms = Http::timeout_ms(total, policy);
        let start = Instant::now();
        let headers = start + Duration::from_millis(ms);
        let deadline = total.and_then(|v| start.checked_add(Duration::from_millis(v)));
        let mut hop = f.clone();
        for i in 0..=transport::MAX_REDIRECTS {
            let (mut head, body) = timeout_at(headers, async {
                if hop.uses_secrets() {
                    Http::authenticated(vault).stream(&hop, policy).await
                } else {
                    Http.stream(&hop, policy).await
                }
            })
            .await
            .map_err(|_| {
                if total == Some(ms) {
                    transport::fetch_fault("FETCH_TRANSFER_TIMEOUT", None, ms, "ms")
                } else {
                    transport::timeout_fault(ms)
                }
            })?
            .map_err(|e| transport::vault_error(e, ms, policy))?;
            if let Some(dest) =
                transport::next(&hop, head.status, head.headers.get("location").map(String::as_str), &scope)?
            {
                hop.url = dest;
                continue;
            }
            head.redirected = i != 0;
            let mut value = json!(head);
            if f.method != "HEAD" && !matches!(head.status, 204 | 205 | 304) {
                let id = self.insert(body, deadline, total.unwrap_or(0), f.method == "GET", policy);
                value["stream"] = json!(id);
            }
            if approval_ms != 0 {
                value["approval_ms"] = json!(approval_ms);
            }
            return Ok(Reply::Data(value));
        }
        Err(transport::redirect_fault().into())
    }
    pub(super) async fn read_frame(&mut self, id: u64, cancel: bool) -> Result<Reply> {
        let read = self.open.get(&id).is_some_and(|s| s.read);
        transport::recover(self.pull(id, cancel).await, read, true, 0)
    }
    pub(super) async fn pull(&mut self, id: u64, cancel: bool) -> Result<Reply> {
        let mut stream = self.open.remove(&id).ok_or_else(|| fault("FETCH_STREAM_CLOSED"))?;
        let done = || Reply::Data(json!({"done":true,"chunk":""}));
        if cancel {
            return Ok(done());
        }
        // No idle timer while the consumer is doing work. Empty upstream
        // chunks are not progress. An explicit overall deadline still wins.
        let idle_ms = stream.policy.read_idle_seconds * 1000;
        let idle = Instant::now() + Duration::from_millis(idle_ms);
        let deadline = stream.deadline.map_or(idle, |end| end.min(idle));
        let expired = || {
            if stream.deadline.is_some_and(|end| end <= idle) {
                transport::fetch_fault("FETCH_TRANSFER_TIMEOUT", None, stream.ms, "ms")
            } else {
                transport::fetch_fault("FETCH_READ_IDLE", None, idle_ms, "ms")
            }
        };
        while stream.pending.is_empty() {
            if Instant::now() >= deadline {
                return Err(expired().into());
            }
            let part =
                timeout_at(deadline, stream.body.try_next()).await.map_err(|_| expired())?.map_err(|e| {
                    // A rejected Vault chunk is not a recoverable network failure.
                    let e = anyhow::Error::new(e);
                    e.chain()
                        .find_map(|cause| cause.downcast_ref::<vault::ApiError>())
                        .and_then(|cause| cause.fetch_fault(stream.ms, stream.policy))
                        .unwrap_or_else(|| fault("FETCH_STREAM_FAILED"))
                })?;
            let Some(bytes) = part else {
                return Ok(done());
            };
            stream.pending = bytes;
        }
        if Instant::now() >= deadline {
            return Err(expired().into());
        }
        let chunk = stream.pending.split_to(CHUNK.min(stream.pending.len()));
        self.open.insert(id, stream);
        Ok(Reply::Binary(chunk))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test(start_paused = true)]
    async fn idle_only_runs_while_waiting_for_bytes() -> Result<()> {
        let policy = ResourcePolicy { read_idle_seconds: 1, fetch_seconds: 1, ..Default::default() };
        let mut streams = Streams::default();
        let body = Body::from_stream(futures::stream::unfold(0, |n| async move {
            tokio::time::sleep(Duration::from_millis(if n < 3 { 750 } else { 1500 })).await;
            Some((Ok::<_, std::io::Error>(Bytes::from_static(b"x")), n + 1))
        }));
        let id = streams.insert(body, None, 0, true, policy);
        for _ in 0..3 {
            tokio::time::advance(Duration::from_secs(3)).await;
            assert!(matches!(streams.pull(id, false).await?, Reply::Binary(_)));
        }
        let Reply::Data(failure) = streams.read_frame(id, false).await? else { panic!() };
        assert_eq!(failure["fetch_error"]["code"], "FETCH_READ_IDLE");
        assert!(streams.open.is_empty());
        Ok(())
    }
    #[tokio::test]
    async fn split_cancel_isolate_and_expire() -> Result<()> {
        let mut streams = Streams::default();
        let end = Some(Instant::now() + Duration::from_secs(10));
        let id = streams.insert(Body::from(vec![42u8; CHUNK * 2 + 1]), end, 10000, true, Default::default());
        assert!(Streams::default().pull(id, false).await.is_err());
        assert_eq!(streams.capacity(1).unwrap_err().downcast::<RuntimeFault>()?.code, "FETCH_STREAM_LIMIT");
        for expected in [CHUNK, CHUNK, 1] {
            let Reply::Binary(v) = streams.pull(id, false).await? else { panic!() };
            assert_eq!(v, vec![42; expected]);
        }
        let Reply::Data(v) = streams.pull(id, false).await? else { panic!() };
        assert_eq!(v["done"], true);
        streams.capacity(1)?;
        let second = streams.insert(Body::empty(), end, 10000, true, Default::default());
        assert_ne!(id, second);
        streams.pull(second, true).await?;
        assert!(streams.pull(second, false).await.is_err());
        let expired = streams.insert(Body::from("late"), Some(Instant::now()), 1, true, Default::default());
        assert_eq!(
            streams.pull(expired, false).await.err().unwrap().downcast::<RuntimeFault>()?.code,
            "FETCH_TRANSFER_TIMEOUT"
        );
        let broken = Body::from_stream(futures::stream::iter([Err::<Bytes, _>(std::io::Error::other(
            "private upstream text",
        ))]));
        let id = streams.insert(broken, end, 10000, true, Default::default());
        let err = streams.pull(id, false).await.err().unwrap();
        assert!(!err.to_string().contains("private"));
        assert_eq!(err.downcast::<RuntimeFault>()?.code, "FETCH_STREAM_FAILED");
        assert!(streams.open.is_empty());
        Ok(())
    }
}
