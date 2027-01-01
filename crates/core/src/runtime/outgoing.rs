//! Worker -> Core. An explicit Finish is the only successful EOF. Losing a
//! worker must not turn a truncated request into an apparently valid upload.
use super::{Reply, streams::Streams, transport};
use anyhow::{Result, ensure};
use axum::body::{Body, Bytes};
use std::time::Duration;
use tokio::{sync::mpsc, task::JoinHandle, time::Instant};
use unum_proto::{
    client::Attachment,
    runtime::{Fetch, FetchResult, ResourcePolicy, RuntimeFault},
};
use vault::{Http, Vault};

enum Packet {
    Data(Bytes),
    End,
}
fn channel() -> (mpsc::Sender<Packet>, impl futures::Stream<Item = std::io::Result<Bytes>> + Send + 'static) {
    let (tx, rx) = mpsc::channel(1);
    (
        tx,
        futures::stream::unfold(Some(rx), |rx| async move {
            let mut rx = rx?;
            match rx.recv().await {
                Some(Packet::End) => None,
                Some(Packet::Data(bytes)) => Some((Ok(bytes), Some(rx))),
                None => Some((Err(std::io::Error::other("source interrupted")), None)),
            }
        }),
    )
}
pub(super) enum Destination {
    Network(FetchResult, Body, Option<Instant>, u64, ResourcePolicy),
    File(Attachment),
}
pub(super) struct Sink {
    sender: mpsc::Sender<Packet>,
    job: JoinHandle<Result<Destination>>,
    network: bool,
    policy: ResourcePolicy,
    deadline: Option<Instant>,
    total: u64,
}
impl Drop for Sink {
    fn drop(&mut self) {
        self.job.abort();
    }
}
fn failure(network: bool) -> anyhow::Error {
    let f = RuntimeFault {
        code: if network { "FETCH_UPLOAD_UNKNOWN" } else { "FILE_STREAM_FAILED" }.into(),
        actual: None,
        limit: None,
        unit: None,
    };
    if network { anyhow::Error::new(f).context(transport::UnknownWrite) } else { f.into() }
}
impl Sink {
    pub(super) fn file(store: crate::attachments::Attachments, name: String, policy: ResourcePolicy) -> Self {
        let (sender, stream) = channel();
        let job = tokio::spawn(async move {
            store
                .stage_stream(&name, Body::from_stream(stream))
                .await
                .map(Destination::File)
                .map_err(|e| if e.is::<RuntimeFault>() { e } else { failure(false) })
        });
        Self { sender, job, network: false, policy, deadline: None, total: 0 }
    }
    pub(super) async fn upload(vault: Vault, req: Fetch, policy: ResourcePolicy) -> Result<Self> {
        let authenticated = req.uses_secrets();
        let transfer = Http::transfer_ms(req.timeout_ms, policy);
        let total = transfer.unwrap_or(0);
        let deadline = transfer.and_then(|ms| Instant::now().checked_add(Duration::from_millis(ms)));
        let (ready, opened) = tokio::sync::oneshot::channel();
        let (sender, stream) = channel();
        let job = tokio::spawn(async move {
            let ms = Http::timeout_ms(req.timeout_ms, policy);

            let body = reqwest::Body::wrap_stream(stream);
            let result = if req.uses_secrets() {
                Http::authenticated(&vault).upload_ready(&req, policy, body, ready).await
            } else {
                Http.upload(&req, policy, body).await
            };
            let (head, body) =
                result.map_err(|e| transport::direct_error(transport::vault_error(e, ms, policy), &req))?;
            transport::next(&req, head.status, head.headers.get("location").map(String::as_str), |_| false)?;
            Ok(Destination::Network(head, body, deadline, total, policy))
        });
        let mut sink = Self { sender, job, network: true, policy, deadline, total };
        if authenticated && opened.await.is_err() {
            return Err(match (&mut sink.job).await {
                Ok(Err(e)) => e,
                _ => failure(true),
            });
        }
        Ok(sink)
    }
    fn bound(&self, headers: bool) -> (Instant, anyhow::Error) {
        let ms = if headers { self.policy.fetch_seconds } else { self.policy.write_idle_seconds } * 1000;
        let idle = Instant::now() + Duration::from_millis(ms);
        let (deadline, code, limit) = match self.deadline {
            Some(d) if d <= idle => (d, "FETCH_TRANSFER_TIMEOUT", self.total),
            _ => (idle, if headers { "FETCH_TIMEOUT" } else { "FETCH_WRITE_IDLE" }, ms),
        };
        let error = if self.network {
            anyhow::Error::new(transport::fetch_fault(code, None, limit, "ms"))
                .context(transport::UnknownWrite)
        } else {
            failure(false)
        };
        (deadline, error)
    }
    async fn send(&self, packet: Packet) -> Result<bool> {
        let (deadline, error) = self.bound(false);
        if Instant::now() >= deadline {
            return Err(error);
        }
        Ok(tokio::time::timeout_at(deadline, self.sender.send(packet)).await.map_err(|_| error)?.is_ok())
    }
    pub(super) async fn push(&mut self, data: Bytes) -> Result<Reply> {
        if !self.send(Packet::Data(data)).await? {
            let (end, error) = self.bound(self.network);
            return Err(match tokio::time::timeout_at(end, &mut self.job).await.map_err(|_| error)? {
                Ok(Err(e)) => e,
                _ => failure(self.network),
            });
        }
        Ok(Reply::Data(serde_json::json!({})))
    }
    pub(super) async fn finish(mut self, cancel: bool) -> Result<Option<Destination>> {
        if cancel {
            ensure!(!self.network, failure(true));
            return Ok(None);
        }
        self.send(Packet::End).await?;
        let (deadline, error) = self.bound(self.network);
        tokio::time::timeout_at(deadline, &mut self.job)
            .await
            .map_err(|_| error)?
            .map_err(|_| failure(self.network))?
            .map(Some)
    }
}
impl Streams {
    pub(super) fn ensure_finished(&self) -> Result<()> {
        if !self.sinks.is_empty() {
            return Err(failure(self.sinks.values().any(|s| s.network)));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test(start_paused = true)]
    async fn blocked_upload_has_no_automatic_replay() -> Result<()> {
        let (sender, _rx) = mpsc::channel(1);
        let mut sink = Sink {
            sender,
            job: tokio::spawn(std::future::pending()),
            network: true,
            policy: ResourcePolicy { write_idle_seconds: 1, ..Default::default() },
            deadline: None,
            total: 0,
        };
        sink.push(Bytes::from_static(b"one")).await?;
        let error = sink.push(Bytes::from_static(b"two")).await.unwrap_err();
        assert!(error.is::<transport::UnknownWrite>());
        assert_eq!(error.downcast_ref::<RuntimeFault>().unwrap().code, "FETCH_WRITE_IDLE");
        Ok(())
    }
}
