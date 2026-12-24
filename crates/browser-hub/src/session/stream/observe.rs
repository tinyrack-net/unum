//! One screencast per tab. Never forward CDP's buffered pixels: they have
//! no loader id and may predate a navigation or a private input operation.
use super::*;
use crypto_box::SecretKey;
use std::sync::Arc;
use tokio::sync::watch;
use unum_proto::browser::Screenshot;

struct Picture {
    width: u32,
    height: u32,
    jpeg: Vec<u8>,
}

type Latest = Option<Arc<Picture>>;

pub(in crate::session) struct Observers {
    pictures: watch::Sender<Latest>,
    ended: watch::Sender<bool>,
    refresh: Arc<Notify>,
}

impl Session {
    /// Caller holds busy. Bound both sides of the capture to the same safe
    /// document. Never touch the idle timer, viewport or control lease.
    pub(in crate::session) async fn passive_capture(&self, quality: u32) -> Result<Screenshot> {
        let before = self.passive_document().await?;
        let shot = self.capture(quality).await?;
        ensure!(before == self.passive_document().await?, "page changed");
        Ok(shot)
    }

    async fn passive_document(&self) -> Result<(String, String)> {
        let cdp = &self.shared.cdp;
        let tree = cdp.call("Page.getFrameTree", json!({})).await?;
        let frame = &tree["frameTree"]["frame"];
        let loader = frame["loaderId"].as_str().context("no document")?;
        let url = frame["url"].as_str().context("no address")?;
        ensure!(
            !loader.is_empty()
                && origin_of(url).is_some()
                && !crate::session::sensitive(url)
                && !self.private_documents.lock().unwrap().contains(loader),
            "protected document"
        );
        let world = cdp
            .call("Page.createIsolatedWorld", json!({"frameId":frame["id"],"worldName":"unum-observe"}))
            .await?;
        let context = world["executionContextId"].as_i64().context("no isolated world")?;
        let safe = r#"![...document.querySelectorAll('*')].some(e=>e.shadowRoot||e.matches('iframe,frame,object,embed,canvas,video,textarea,[contenteditable],input[type=password],input[type=file],[autocomplete~=one-time-code],[autocomplete^=cc-],[data-unum-filled]')||(e.matches('input:not([type=hidden])')&&e.value))"#;
        let check = cdp
            .call("Runtime.evaluate", json!({"contextId":context,"returnByValue":true,"expression":safe}))
            .await?;
        ensure!(check["result"]["value"] == true, "protected content");
        Ok((loader.to_owned(), url.to_owned()))
    }

    pub(in crate::session) fn hide_observed_page(&self) {
        if let Some(active) = self.observers.lock().unwrap().as_ref() {
            active.pictures.send_replace(None);
        }
    }

    /// Called under busy, before granting control (also on normal cleanup).
    pub(in crate::session) async fn stop_observing(&self) {
        let stopped = self.observers.lock().unwrap().take().is_some();
        if stopped {
            let _ = self.shared.cdp.call("Page.stopScreencast", json!({})).await;
        }
    }

    async fn subscribe(self: &Arc<Self>) -> Option<(watch::Receiver<Latest>, watch::Receiver<bool>)> {
        let _busy = self.busy.lock().await;
        if *self.closed.borrow() || self.viewer.lock().await.is_some() {
            return None;
        }
        let mut state = self.observers.lock().unwrap();
        if let Some(active) = state.as_ref()
            && active.pictures.receiver_count() > 0
        {
            // Do not replay a cached picture to a new observer.
            let rx = active.pictures.subscribe();
            active.refresh.notify_one();
            return Some((rx, active.ended.subscribe()));
        }
        let (pictures, rx) = watch::channel(None);
        let (ended, done) = watch::channel(false);
        let refresh = Arc::new(Notify::new());
        *state = Some(Observers { pictures: pictures.clone(), ended, refresh: refresh.clone() });
        let session = self.clone();
        tokio::spawn(async move {
            let failed = session.cast(&pictures, &refresh).await.is_err();
            let _busy = session.busy.lock().await;
            if session.owns_cast(&pictures) {
                if failed && let Some(active) = session.observers.lock().unwrap().as_ref() {
                    active.ended.send_replace(true);
                }
                session.stop_observing().await;
            }
        });
        Some((rx, done))
    }

    fn owns_cast(&self, pictures: &watch::Sender<Latest>) -> bool {
        self.observers.lock().unwrap().as_ref().is_some_and(|o| o.pictures.same_channel(pictures))
    }

    async fn cast(&self, pictures: &watch::Sender<Latest>, refresh: &Notify) -> Result<()> {
        let cdp = &self.shared.cdp;
        let mut events = cdp.events();
        {
            let _busy = self.busy.lock().await;
            ensure!(self.owns_cast(pictures) && !*self.closed.borrow(), "ended");
            let _ = cdp.call("Page.stopScreencast", json!({})).await;
            cdp.call("Page.startScreencast", json!({"format":"jpeg","quality":72})).await?;
        }
        let mut last = Value::Null;
        loop {
            let event = tokio::select! {
                _ = pictures.closed() => return Ok(()),
                _ = self.wait_closed() => return Ok(()),
                _ = refresh.notified() => json!({"method":"refresh"}),
                event = events.recv() => event?,
            };
            let params = &event["params"];
            let frame = match event["method"].as_str() {
                Some("Page.screencastFrame") => true,
                Some(
                    "refresh"
                    | "Page.frameNavigated"
                    | "Page.navigatedWithinDocument"
                    | "Page.loadEventFired",
                ) => false,
                _ => continue,
            };
            let _busy = self.busy.lock().await;
            ensure!(self.owns_cast(pictures) && !*self.closed.borrow(), "ended");
            // Ignore identical echoes produced by captureScreenshot itself.
            if !frame || params["data"] != last {
                last = if frame { params["data"].clone() } else { Value::Null };
                let capture = async {
                    let (width, height) = self.viewport().await?;
                    let shot = self.passive_capture(72).await?;
                    Ok::<_, anyhow::Error>(Picture {
                        width,
                        height,
                        jpeg: STANDARD.decode(shot.jpeg_base64)?,
                    })
                };
                pictures.send_replace(capture.await.ok().map(Arc::new));
            }
            if frame {
                cdp.call("Page.screencastFrameAck", json!({"sessionId":params["sessionId"]})).await?;
            }
        }
    }

    pub async fn observe(
        self: &Arc<Self>,
        mut input: mpsc::Receiver<Vec<u8>>,
        out: mpsc::Sender<Vec<u8>>,
    ) -> Result<()> {
        let secret = SecretKey::generate(&mut OsRng);
        out.send(secret.public_key().as_bytes().to_vec()).await?;
        let hello =
            tokio::time::timeout(Duration::from_secs(10), input.recv()).await?.context("viewer closed")?;
        ensure!(hello.len() > 32, "invalid hello");
        let key: [u8; 32] = hello[..32].try_into()?;
        let channel =
            Channel { seal: SalsaBox::new(&PublicKey::from(key), &secret), seq: AtomicU64::new(0), out };
        let first = channel.open(&hello[32..])?;
        ensure!(matches!(first.input, StreamInput::Watch), "read only");
        let Some((pictures, mut ended)) = self.subscribe().await else { return Ok(()) };
        tokio::select! {biased;
            _ = self.wait_closed()=>Ok(()),
            _ = self.shared.cdp.closed()=>Ok(()),
            _ = ended.changed()=> if *ended.borrow() {Err(anyhow!("cast interrupted"))} else {Ok(())},
            result = relay(&channel,pictures,input,first.seq)=>result,
        }
    }
}

/// One outstanding picture per socket; slow decoders skip directly to the
/// newest picture. This path has no capability to call Session::apply.
async fn relay(
    channel: &Channel,
    mut pictures: watch::Receiver<Latest>,
    mut input: mpsc::Receiver<Vec<u8>>,
    mut last: u64,
) -> Result<()> {
    let mut pending = false;
    let mut next = None;
    let mut hidden = false;
    loop {
        tokio::select! {
            bytes = input.recv() => {
                let Some(bytes) = bytes else { return Ok(()) };
                let command = channel.open(&bytes)?;
                ensure!(pending && command.seq > last && matches!(command.input, StreamInput::Ack),
                    "invalid acknowledgement");
                last = command.seq;
                pending = false;
            }
            changed = pictures.changed() => {
                changed?;
                next = pictures.borrow_and_update().clone();
                if next.is_none() && !hidden {
                    channel.send(&StreamEvent::Protected { seq: channel.next() }, &[]).await?;
                    hidden = true;
                }
            }
        }
        if !pending
            && !pictures.has_changed()?
            && let Some(pic) = next.take()
        {
            let frame = StreamEvent::Frame {
                seq: channel.next(),
                width: pic.width,
                height: pic.height,
                sharp: false,
            };
            channel.send(&frame, &pic.jpeg).await?;
            pending = true;
            hidden = false;
        }
    }
}

#[cfg(test)]
mod tests;
