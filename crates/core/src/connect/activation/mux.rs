//! Authenticated application channels, strictly increasing request IDs. Every job is scoped to this TLS stream.
use super::{Active, ServerIdentity, control};
use anyhow::{Result, ensure};
use axum::http::header;
use futures::{
    StreamExt,
    future::{AbortHandle, Abortable},
    stream::FuturesUnordered,
};
use std::{collections::HashMap, time::Duration};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::mpsc,
    time::timeout,
};
use unum_proto::connect::{
    http::{ChannelRequest, NotificationRequest, ReadRequest, ReadResponse},
    stream::{Decoder, Frame, Kind},
};

const CHUNK: usize = 16 * 1024 - 9;
const CONCURRENT: usize = 32;
const REQUEST_TIMEOUT: Duration = Duration::from_secs(120);
const IDLE: Duration = Duration::from_secs(15);

async fn respond(response: axum::response::Response, id: u32, tx: &mpsc::Sender<Frame>) -> Result<()> {
    let headers = response.headers();
    let value = |name: header::HeaderName| headers.get(name)?.to_str().ok().map(str::to_owned);
    let info = ReadResponse {
        status: response.status().as_u16(),
        content_length: value(header::CONTENT_LENGTH).and_then(|s| s.parse().ok()),
        content_type: value(header::CONTENT_TYPE),
        content_range: value(header::CONTENT_RANGE),
        accept_ranges: value(header::ACCEPT_RANGES),
    };
    tx.send(Frame { kind: Kind::Response, id, payload: serde_json::to_vec(&info)? }).await?;
    let mut body = response.into_body().into_data_stream();
    while let Some(bytes) = body.next().await {
        for chunk in bytes?.chunks(CHUNK) {
            tx.send(Frame { kind: Kind::Data, id, payload: chunk.to_vec() }).await?;
        }
    }
    Ok(())
}

struct Pending {
    abort: AbortHandle,
    input: Option<mpsc::Sender<String>>,
    opened: bool,
    upload: Option<Upload>,
}

struct Upload {
    sender: mpsc::Sender<Frame>,
    credit: bool,
}

enum Job {
    Read(ReadRequest),
    Notifications(NotificationRequest),
    Socket(String, mpsc::Receiver<String>),
    Upload(String, usize, mpsc::Receiver<Frame>),
    Discard(uuid::Uuid),
    Busy,
}

impl Pending {
    fn open(abort: AbortHandle, request: ChannelRequest, busy: bool) -> (Self, Job) {
        let mut channel = Self { abort, input: None, opened: false, upload: None };
        let job = match request {
            ChannelRequest::Notifications(r) => Job::Notifications(r),
            ChannelRequest::Read(r) => Job::Read(r),
            ChannelRequest::Socket(r) => {
                let (tx, rx) = mpsc::channel(8);
                channel.input = Some(tx);
                Job::Socket(r.socket, rx)
            }
            ChannelRequest::Discard { discard } => Job::Discard(discard),
            ChannelRequest::Upload { .. } if busy => Job::Busy,
            ChannelRequest::Upload { upload, length } => {
                let (sender, rx) = mpsc::channel(1);
                channel.upload = Some(Upload { sender, credit: false });
                Job::Upload(upload, length, rx)
            }
        };
        (channel, job)
    }
}

impl Job {
    async fn run(self, active: &Active, id: u32, tx: &mpsc::Sender<Frame>) -> Result<()> {
        match self {
            Self::Socket(path, rx) => socket(active, &path, id, rx, tx).await,
            Self::Busy => anyhow::bail!("upload busy"),
            Self::Upload(name, length, rx) => {
                timeout(REQUEST_TIMEOUT, receive_upload(active, name, length, id, rx, tx)).await?
            }
            Self::Notifications(r) => {
                timeout(REQUEST_TIMEOUT, async { respond(active.notifications(r).await, id, tx).await })
                    .await?
            }
            Self::Read(r) => {
                timeout(REQUEST_TIMEOUT, async {
                    respond(active.read(&r.path, r.range.as_deref()).await, id, tx).await
                })
                .await?
            }
            Self::Discard(file) => {
                timeout(REQUEST_TIMEOUT, async { respond(active.discard(file).await, id, tx).await }).await?
            }
        }
    }
}

async fn receive_upload(
    active: &Active,
    name: String,
    length: usize,
    id: u32,
    mut input: mpsc::Receiver<Frame>,
    tx: &mpsc::Sender<Frame>,
) -> Result<()> {
    ensure!(length <= unum_proto::client::MAX_FILE_BYTES, "file too large");
    ensure!(active.permitted().await.unwrap_or(false), "session unavailable");
    // Grow only as bytes arrive, never beyond the declared length.
    let mut data = Vec::new();
    loop {
        tx.send(Frame { kind: Kind::Binary, id, payload: Vec::new() }).await?;
        let Some(frame) = timeout(IDLE, input.recv()).await? else { anyhow::bail!("upload closed") };
        if frame.kind == Kind::Finish {
            ensure!(data.len() == length, "short upload");
            break;
        }
        let size = frame.payload.len();
        ensure!(size > 0 && size <= length - data.len(), "invalid upload chunk");
        if data.capacity() - data.len() < size {
            let target = length.min((data.len() + size).max(data.capacity() * 2));
            data.try_reserve_exact(target - data.len())?;
        }
        data.extend_from_slice(&frame.payload);
    }
    drop(input);
    respond(active.upload(name, data).await, id, tx).await
}

async fn socket(
    active: &Active,
    path: &str,
    id: u32,
    input: mpsc::Receiver<String>,
    tx: &mpsc::Sender<Frame>,
) -> Result<()> {
    ensure!(active.permitted().await.unwrap_or(false), "session unavailable");
    let (sink, mut messages) = mpsc::channel::<String>(8);
    let service =
        crate::api::serve_connect_stream(active.scope.clone(), active.session.id, path, input, sink);
    tokio::pin!(service);
    let forward = async {
        tx.send(Frame { kind: Kind::Response, id, payload: br#"{"status":101}"#.to_vec() }).await?;
        while let Some(text) = messages.recv().await {
            ensure!(text.len() <= unum_proto::connect::stream::MAX_PAYLOAD, "message too large");
            tx.send(Frame { kind: Kind::Text, id, payload: text.into_bytes() }).await?;
        }
        Ok::<(), anyhow::Error>(())
    };
    tokio::pin!(forward);
    tokio::select! {
        biased;
        result=&mut service=>{result?;forward.await},
        result=&mut forward=>{result?;service.await},
    }
}

fn parse_open(payload: &[u8]) -> Result<ChannelRequest> {
    ensure!(
        payload.len() <= 8192 && payload.iter().find(|b| !b.is_ascii_whitespace()) == Some(&b'{'),
        "bad open"
    );
    let request: ChannelRequest = serde_json::from_slice(payload).map_err(|_| anyhow::anyhow!("bad open"))?;
    ensure!(payload.len() <= 4096 || matches!(request, ChannelRequest::Notifications(_)), "bad open");
    Ok(request)
}

pub(super) async fn serve<S: AsyncRead + AsyncWrite + Unpin>(
    active: &Active,
    identity: &ServerIdentity,
    stream: &mut S,
) -> Result<()> {
    let mut decoder = Decoder::default();
    let mut buf = [0; 16384];
    let mut last = 0;
    let mut pending = HashMap::<u32, Pending>::new();
    let (out, mut responses) = mpsc::channel::<Frame>(16);
    let mut jobs = FuturesUnordered::new();
    let mut native = FuturesUnordered::new();
    loop {
        tokio::select! {
            n=stream.read(&mut buf)=>{
                let n=n?;
                if n==0 {decoder.finish()?;return Ok(());}
                for frame in decoder.feed(&buf[..n])? {
                    let id=frame.id;
                    match frame.kind {
                        Kind::PushRequest => {
                            ensure!(native.is_empty(),"overlapping control requests");
                            native.push(control::control(active,identity,frame.payload==b"enable"));
                        }
                        Kind::Open => {
                            ensure!(id>last && pending.len()<CONCURRENT && jobs.len()<CONCURRENT,"bad open");
                            last=id;
                            let request=parse_open(&frame.payload)?;
                            let (handle,registration)=AbortHandle::new_pair();
                            let busy=pending.values().any(|c| c.upload.is_some());
                            let (channel,job)=Pending::open(handle,request,busy);
                            pending.insert(id,channel);
                            let tx=out.clone();
                            jobs.push(Abortable::new(async move {
                                let success=job.run(active,id,&tx).await.is_ok();
                                let kind=if success {Kind::Finish} else {Kind::Failure};
                                let _=tx.send(Frame{kind,id,payload:Vec::new()}).await;
                            },registration));
                        }
                        Kind::Data | Kind::Finish => {
                            let Some(upload)=pending.get_mut(&id).and_then(|c| c.upload.as_mut()) else {
                                anyhow::bail!("not an upload");
                            };
                            ensure!(std::mem::take(&mut upload.credit), "missing upload credit");
                            // A timeout may have closed the receiver while a credited frame was in flight.
                            let _ = upload.sender.try_send(frame);
                        }
                        Kind::Text => {
                            let channel=pending.get(&id).filter(|c|c.opened).and_then(|c|c.input.as_ref());
                            let Some(sender)=channel else {anyhow::bail!("not an open socket")};
                            let text=String::from_utf8(frame.payload).map_err(|_|anyhow::anyhow!("invalid text"))?;
                            sender.try_send(text).map_err(|_|anyhow::anyhow!("channel unavailable"))?;
                        }
                        Kind::Cancel if id<=last => {
                            if let Some(channel)=pending.remove(&id){channel.abort.abort();}
                        }
                        _=>anyhow::bail!("unexpected frame"),
                    }
                }
            }
            Some(control::Reply{frame,ack})=native.next(),if !native.is_empty()=>{
                let bytes=frame.encode()?;
                timeout(Duration::from_secs(10),async {stream.write_all(&bytes).await?;stream.flush().await}).await??;
                if let Some(ack)=ack{let _=ack.send(());}
            }
            Some(frame)=responses.recv()=>{
                let Some(channel)=pending.get_mut(&frame.id) else {continue};
                // Only a credit actually written on this stream enables the next input.
                if frame.kind==Kind::Binary {
                    let Some(upload)=channel.upload.as_mut() else {anyhow::bail!("not an upload")};
                    if upload.sender.is_closed() {continue;}
                    upload.credit=true;
                }
                if frame.kind==Kind::Response {channel.opened=true;}
                if matches!(frame.kind,Kind::Finish|Kind::Failure){pending.remove(&frame.id);}
                let bytes=frame.encode()?;
                timeout(Duration::from_secs(10),async {stream.write_all(&bytes).await?;stream.flush().await}).await??;
            }
            _=jobs.next(),if !jobs.is_empty()=>{}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::super::read::tests::fixture;
    use super::*;
    use Kind::*;
    use tokio::io::{DuplexStream, duplex};
    use unum_proto::client::{Attachment, MAX_FILE_BYTES};

    struct Client(DuplexStream);

    impl Client {
        async fn send(&mut self, id: u32, kind: Kind, payload: &[u8]) -> Result<()> {
            self.0.write_all(&Frame { id, kind, payload: payload.to_vec() }.encode()?).await?;
            Ok(())
        }
        async fn upload(&mut self, id: u32, length: usize) -> Result<()> {
            self.send(id, Open, format!(r#"{{"upload":"x&name=y.txt","length":{length}}}"#).as_bytes()).await
        }
        async fn recv(&mut self, id: u32) -> Result<Frame> {
            let mut decoder = Decoder::default();
            loop {
                let b = self.0.read_u8().await?;
                if let Some(frame) = decoder.feed(&[b])?.pop() {
                    assert_eq!(frame.id, id);
                    return Ok(frame);
                }
            }
        }
        async fn empty(&mut self, id: u32, kind: Kind) -> Result<()> {
            assert_eq!(self.recv(id).await?, Frame { id, kind, payload: vec![] });
            Ok(())
        }
        async fn response(&mut self, id: u32, status: u16) -> Result<Vec<u8>> {
            let head = self.recv(id).await?;
            assert_eq!(head.kind, Response);
            assert_eq!(serde_json::from_slice::<ReadResponse>(&head.payload)?.status, status);
            let mut bytes = vec![];
            loop {
                let frame = self.recv(id).await?;
                if frame.kind == Finish {
                    return Ok(bytes);
                }
                assert_eq!(frame.kind, Data);
                bytes.extend(frame.payload);
            }
        }
    }

    #[test]
    fn notifications_open_budget_is_not_shared() {
        for (text, limit) in [(r#"{"path":"/api/me"}"#, 4096), (r#"{"notifications":"get"}"#, 8192)] {
            let mut bytes = text.as_bytes().to_vec();
            bytes.resize(limit, b' ');
            assert!(parse_open(&bytes).is_ok());
            bytes.push(b' ');
            assert!(parse_open(&bytes).is_err());
        }
    }

    #[tokio::test]
    async fn notifications_check_active_device_on_each_open() -> Result<()> {
        let (_app, active) = fixture().await?;
        let identity = crate::connect::test_identity()?;
        let (mut server, client) = duplex(4096);
        let mut c = Client(client);
        let drive = async {
            c.send(1, Open, br#"{"notifications":"get"}"#).await?;
            c.response(1, 404).await?;
            c.send(2, Open, br#"{"notifications":"delete"}"#).await?;
            assert!(c.response(2, 204).await?.is_empty());
            sqlx::query("DELETE FROM connect_devices WHERE session_id=$1")
                .bind(active.session.id.to_string())
                .execute(&active.scope.store.db.pool)
                .await?;
            c.send(3, Open, br#"{"notifications":"delete"}"#).await?;
            c.response(3, 401).await?;
            Ok::<_, anyhow::Error>(())
        };
        tokio::select! {result=serve(&active,&identity,&mut server)=>panic!("early EOF {result:?}"), result=timeout(Duration::from_secs(5),drive)=>result?}
    }

    #[tokio::test]
    async fn credited_upload_multiplex_cancel_and_discard() -> Result<()> {
        let (_app, active) = fixture().await?;
        let identity = crate::connect::test_identity()?;
        let (mut server, client) = duplex(4096);
        let mut c = Client(client);
        let drive = async {
            c.upload(1, MAX_FILE_BYTES).await?;
            c.empty(1, Binary).await?;
            c.send(1, Data, b"partial").await?;
            c.empty(1, Binary).await?;
            c.upload(2, 1).await?;
            c.empty(2, Failure).await?;
            c.send(3, Open, br#"{"path":"/api/me"}"#).await?;
            c.response(3, 200).await?;
            c.send(1, Cancel, &[]).await?;
            c.upload(4, 65537).await?;
            c.empty(4, Binary).await?;
            c.send(4, Data, &vec![b'a'; 65536]).await?;
            c.empty(4, Binary).await?;
            c.send(4, Data, b"b").await?;
            c.empty(4, Binary).await?;
            c.send(4, Finish, &[]).await?;
            let file: Attachment = serde_json::from_slice(&c.response(4, 200).await?)?;
            assert_eq!(file.name, "x&name=y.txt");
            assert_eq!(file.size, 65537);
            let read = active.read(&format!("/api/attachments/{}", file.id), Some("bytes=65535-65536")).await;
            assert_eq!(axum::body::to_bytes(read.into_body(), 2).await?, "ab");
            c.send(5, Open, format!(r#"{{"discard":"{}"}}"#, file.id).as_bytes()).await?;
            assert!(c.response(5, 204).await?.is_empty());
            assert!(active.scope.attachments.find(file.id).await?.is_none());
            let files = &active.scope.attachments;
            let used = files.upload("used.txt", b"used".to_vec()).await?;
            let chat = active.scope.conversations.create("attachments", None).await?;
            files.claim(chat.id, &[used.id]).await?;
            c.send(6, Open, format!(r#"{{"discard":"{}"}}"#, used.id).as_bytes()).await?;
            assert!(c.response(6, 204).await?.is_empty());
            assert_eq!(files.get(chat.id, used.id).await?, used);
            c.upload(7, 0).await?;
            c.empty(7, Binary).await?;
            c.send(7, Finish, &[]).await?;
            c.response(7, 400).await?; // Existing handler rejects empty files.
            Ok::<_, anyhow::Error>(())
        };
        tokio::select! {result=serve(&active,&identity,&mut server)=>panic!("early EOF {result:?}"), result=timeout(Duration::from_secs(5),drive)=>result?}
    }

    #[tokio::test]
    async fn limits_expiry_and_final_permission_check() -> Result<()> {
        let (_app, active) = fixture().await?;
        let identity = crate::connect::test_identity()?;
        let (mut server, client) = duplex(4096);
        let mut c = Client(client);
        let drive = async {
            c.upload(1, MAX_FILE_BYTES + 1).await?;
            c.empty(1, Failure).await?;
            for (id, kind, bytes) in [(2, Data, &b"ab"[..]), (3, Data, b""), (4, Finish, b"")] {
                c.upload(id, 1).await?;
                c.empty(id, Binary).await?;
                c.send(id, kind, bytes).await?;
                c.empty(id, Failure).await?;
            }
            c.upload(5, 1).await?;
            c.empty(5, Binary).await?;
            tokio::time::pause();
            tokio::time::advance(IDLE + Duration::from_secs(1)).await;
            c.empty(5, Failure).await?;
            tokio::time::resume();
            c.upload(6, 1).await?;
            c.empty(6, Binary).await?;
            c.send(6, Data, b"a").await?;
            c.empty(6, Binary).await?;
            sqlx::query("DELETE FROM connect_devices WHERE session_id=$1")
                .bind(active.session.id.to_string())
                .execute(&active.scope.store.db.pool)
                .await?;
            c.send(6, Finish, &[]).await?;
            c.response(6, 401).await?;
            c.send(7, Open, br#"{"discard":"00000000-0000-0000-0000-000000000001"}"#).await?;
            c.response(7, 401).await?;
            let count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM attachments")
                .fetch_one(&active.scope.store.db.pool)
                .await?;
            assert_eq!(count, 0);
            Ok::<_, anyhow::Error>(())
        };
        tokio::select! {result=serve(&active,&identity,&mut server)=>panic!("early EOF {result:?}"), result=timeout(Duration::from_secs(25),drive)=>result?}
    }

    #[tokio::test]
    async fn no_pipelining_before_or_between_credits() -> Result<()> {
        let (_app, active) = fixture().await?;
        let identity = crate::connect::test_identity()?;
        for initial in [true, false] {
            let (mut server, client) = duplex(4096);
            let mut c = Client(client);
            let drive = async {
                c.upload(1, 2).await?;
                if !initial {
                    c.empty(1, Binary).await?;
                }
                let data = Frame { id: 1, kind: Data, payload: vec![1] }.encode()?;
                c.0.write_all(&data.repeat(2)).await?;
                Ok::<_, anyhow::Error>(())
            };
            let (result, sent) = timeout(Duration::from_secs(5), async {
                tokio::join!(serve(&active, &identity, &mut server), drive)
            })
            .await?;
            sent?;
            assert_eq!(result.unwrap_err().to_string(), "missing upload credit");
        }
        Ok(())
    }

    #[tokio::test]
    async fn native_control_is_serial_and_does_not_advance_application_ids() -> Result<()> {
        use unum_proto::connect::stream::PUSH_ID;
        let (_app, active) = fixture().await?;
        let identity = crate::connect::test_identity()?;
        let (mut server, client) = duplex(4096);
        let mut c = Client(client);
        let drive = async {
            for (request, expected) in [(&b"enable"[..], &b"unavailable"[..]), (b"disable", b"disabled")] {
                c.send(PUSH_ID, PushRequest, request).await?;
                assert_eq!(
                    c.recv(PUSH_ID).await?,
                    Frame { id: PUSH_ID, kind: PushReply, payload: expected.to_vec() }
                );
            }
            c.send(1, Open, br#"{"path":"/api/me"}"#).await?;
            c.response(1, 200).await?;
            let bytes = Frame { id: PUSH_ID, kind: PushRequest, payload: b"enable".to_vec() }.encode()?;
            c.0.write_all(&bytes.repeat(2)).await?;
            Ok::<_, anyhow::Error>(())
        };
        let (result, sent) = timeout(Duration::from_secs(5), async {
            tokio::join!(serve(&active, &identity, &mut server), drive)
        })
        .await?;
        sent?;
        assert_eq!(result.unwrap_err().to_string(), "overlapping control requests");
        Ok(())
    }
}
