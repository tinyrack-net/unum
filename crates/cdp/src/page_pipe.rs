//! Private page-only CDP. A trusted host supplies one isolated page and destroys
//! it on EOF. There is no browser target, handshake or multiplexing.
use super::*;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};

pub(super) const LIMIT: usize = 64 * 1024 * 1024;

pub(super) struct Pipe(pub(super) tokio::task::AbortHandle);
impl Drop for Pipe {
    fn drop(&mut self) {
        self.0.abort();
    }
}

impl BrowserContext {
    /// The context, not cloned page handles, owns both halves of the connection.
    pub fn open_page_pipe<T: AsyncRead + AsyncWrite + Unpin + Send + 'static>(io: T) -> (Self, Cdp) {
        let (tx, mut rx) = mpsc::channel::<Command>(128);
        let pending = Pending::default();
        let replies = pending.clone();
        let (events, _) = broadcast::channel(256);
        let weak = events.downgrade();
        let dialogs = Dialogs::default();
        let tracker = dialogs.clone();
        let task = tokio::spawn(async move {
            let (read, mut write) = tokio::io::split(io);
            let reader = async {
                let mut input = BufReader::new(read);
                let mut iframe = None::<String>;
                while let Ok(message) = read_frame(&mut input, LIMIT).await {
                    // A capsule's sandboxed srcdoc may live in a separate renderer.
                    if let Some(id) = message.get("sessionId") {
                        if iframe.is_some() && id.as_str() == iframe.as_deref() {
                            dispatch(&replies, &events, &tracker, message);
                        }
                        continue;
                    }
                    match message["method"].as_str() {
                        Some("Target.attachedToTarget")
                            if message["params"]["targetInfo"]["type"] == "iframe" =>
                        {
                            iframe = message["params"]["sessionId"].as_str().map(str::to_owned);
                        }
                        Some("Target.detachedFromTarget") => iframe = None,
                        _ => (),
                    }
                    if matches!(
                        message["method"].as_str(),
                        Some("Inspector.detached" | "Inspector.targetCrashed" | "Target.targetCrashed")
                    ) {
                        break;
                    }
                    dispatch(&replies, &events, &tracker, message);
                }
            };
            let writer = async {
                while let Some(cmd) = rx.recv().await {
                    if !cmd.current(&replies) {
                        continue;
                    }
                    let mut msg = cmd.text;
                    msg.push('\0');
                    write.write_all(msg.as_bytes()).await?;
                    write.flush().await?;
                }
                Ok::<_, std::io::Error>(())
            };
            tokio::select! { _ = reader => (), _ = writer => () }
        });
        let page = Cdp {
            dialogs,
            tx: Outbound::Page(tx, task.abort_handle()),
            pending,
            next: Arc::new(AtomicU64::new(1)),
            events: weak,
        };
        (Self { browser: page.clone(), kind: ContextKind::Page(Pipe(task.abort_handle())) }, page)
    }
}

async fn read_frame(input: &mut (impl tokio::io::AsyncBufRead + Unpin), limit: usize) -> Result<Value> {
    let mut frame = Vec::new();
    input.take(limit as u64).read_until(0, &mut frame).await?;
    anyhow::ensure!(frame.pop() == Some(0), "truncated or oversized page frame");
    let v: Value = serde_json::from_slice(&frame)?;
    anyhow::ensure!(v["id"].is_u64() || v["method"].is_string(), "invalid page frame");
    Ok(v)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::{io::duplex, time::timeout};

    #[tokio::test]
    async fn page_routes_only_untagged_messages_and_owns_eof() -> Result<()> {
        timeout(Duration::from_secs(3), async {
            let (io, peer) = duplex(16);
            let (context, page) = BrowserContext::open_page_pipe(io);
            let mut events = page.events();
            let mut peer = BufReader::new(peer);
            let fake = async {
                let call = read_frame(&mut peer, 1024).await?;
                assert_eq!(call, json!({"id":1,"method":"Storage.getCookies","params":{}}));
                for message in [
                    json!({"sessionId":"other","id":1,"result":{}}),
                    json!({"sessionId":"other","method":"foreign"}),
                    json!({"method":"ready"}),
                    json!({"id":1,"result":{"cookies":[{"name":"fixture"}]}}),
                ] {
                    peer.write_all(format!("{message}\0").as_bytes()).await?;
                }
                Ok::<_, anyhow::Error>(())
            };
            let (result, ()) = tokio::try_join!(context.cookies(), fake)?;
            assert_eq!(result, json!({"cookies":[{"name":"fixture"}]}));
            assert_eq!(events.recv().await?["method"], "ready");
            context.dispose().await?;
            assert_eq!(peer.read(&mut [0]).await?, 0);
            assert!(events.recv().await.is_err());
            assert!(page.disconnected());
            Ok(())
        })
        .await?
    }

    #[tokio::test]
    async fn iframe_reply_cannot_be_replaced_by_a_parent_reply() -> Result<()> {
        let (io, mut peer) = duplex(1024);
        let (_context, page) = BrowserContext::open_page_pipe(io);
        let mock = async {
            let cmd = read_frame(&mut BufReader::new(&mut peer), 1024).await?;
            assert_eq!(cmd["sessionId"], "frame");
            for message in [
                json!({"method":"Target.attachedToTarget","params":{"targetInfo":{"type":"iframe"},"sessionId":"frame"}}),
                json!({"id":cmd["id"],"result":{"wrong":true}}),
                json!({"id":cmd["id"],"sessionId":"frame","result":{"ok":true}}),
            ] {
                peer.write_all(format!("{message}\0").as_bytes()).await?;
            }
            Ok::<_, anyhow::Error>(())
        };
        let (result, ()) = timeout(Duration::from_secs(2), async {
            tokio::try_join!(page.child_call("frame", "Runtime.enable", json!({})), mock)
        })
        .await??;
        assert_eq!(result, json!({"ok":true}));
        Ok(())
    }

    #[tokio::test]
    async fn invalid_or_crashed_host_fails_inflight_calls() -> Result<()> {
        for input in ["", "bad\0", "{}", "{\"method\":\"Inspector.targetCrashed\"}\0"] {
            let (io, mut peer) = duplex(256);
            let (_context, page) = BrowserContext::open_page_pipe(io);
            let mock = async {
                read_frame(&mut BufReader::new(&mut peer), 256).await?;
                peer.write_all(input.as_bytes()).await?;
                peer.shutdown().await?;
                Ok::<_, anyhow::Error>(())
            };
            let (result, fake) = timeout(Duration::from_secs(2), async {
                tokio::join!(page.call("Page.enable", json!({})), mock)
            })
            .await?;
            fake?;
            assert!(result.is_err());
            assert!(page.pending.lock().unwrap().is_empty());
        }
        assert!(read_frame(&mut &b"{\"id\":1}\0"[..], 8).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn blocked_writer_is_cancelled_on_timeout_and_context_drop() -> Result<()> {
        let (io, _peer) = duplex(1);
        let (context, page) = BrowserContext::open_page_pipe(io);
        assert!(page.call_timeout("Page.enable", json!({}), Duration::from_millis(20)).await.is_err());
        timeout(Duration::from_secs(1), page.closed()).await?;
        drop(context);
        let (io, mut peer) = duplex(1);
        let (context, page) = BrowserContext::open_page_pipe(io);
        drop(context);
        assert_eq!(timeout(Duration::from_secs(1), peer.read(&mut [0])).await??, 0);
        assert!(page.disconnected());
        Ok(())
    }
}
