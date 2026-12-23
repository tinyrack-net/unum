//! Offline render transport. Not a DeviceTool: only an approved capsule capture
//! may send a frontend, and only that view's sandbox may answer its requests.
use super::*;
use anyhow::ensure;
use std::future::Future;

#[derive(Default)]
pub(super) struct Offer {
    epoch: Option<Uuid>,
    active: Option<Active>,
}
struct Active {
    id: Uuid,
    events: mpsc::Sender<Event>,
    awaiting_reply: bool,
    calls: usize,
}
enum Event {
    Request(String),
    Result(String, Value),
}
pub(crate) struct CaptureTarget {
    conn: Uuid,
    epoch: Uuid,
    pub name: String,
}

impl Conn {
    pub(super) fn cancel_capture(&mut self) {
        if let Some(active) = self.capture.active.take() {
            let _ = self.tx.try_send(CoreToDevice::Cancel { id: active.id });
        }
    }
    fn active(&mut self, id: Uuid) -> Option<&mut Active> {
        self.capture.active.as_mut().filter(|a| a.id == id)
    }
}

impl Devices {
    pub(crate) fn capture_available(&self, conn: Uuid, enabled: bool) {
        let mut registry = self.registry();
        let Some(c) = registry.conns.get_mut(&(self.owner, conn)) else { return };
        if !enabled {
            c.capture.epoch = None;
            c.cancel_capture();
        } else if matches!(c.platform.as_str(), "windows" | "linux" | "macos") {
            c.capture.epoch.get_or_insert_with(Uuid::new_v4);
        }
    }

    pub(crate) fn capture_target(&self, session: Option<Uuid>) -> Option<CaptureTarget> {
        let registry = self.registry();
        let eligible =
            registry.owned(self.owner).filter(|(_, c)| c.capture.epoch.is_some() && !c.tx.is_closed());
        let local = eligible.clone().any(|(_, c)| Some(c.session) == session);
        let mut choices = eligible.filter(|(_, c)| !local || Some(c.session) == session);
        let (&conn, c) = choices.next()?;
        if choices.next().is_some() {
            return None;
        }
        Some(CaptureTarget { conn, epoch: c.capture.epoch?, name: c.name.clone() })
    }

    // Suppress queued payloads if consent or the turn ended before the writer caught up.
    pub(crate) fn may_send_capture(&self, conn: Uuid, msg: &CoreToDevice) -> bool {
        match msg {
            CoreToDevice::CaptureStart { id, .. } | CoreToDevice::CaptureReply { id, .. } => self
                .registry()
                .conns
                .get(&(self.owner, conn))
                .and_then(|c| c.capture.active.as_ref())
                .is_some_and(|a| a.id == *id),
            _ => true,
        }
    }

    pub(crate) fn capture_request(&self, conn: Uuid, id: Uuid, packet: String) {
        let mut registry = self.registry();
        let Some(c) = registry.conns.get_mut(&(self.owner, conn)) else { return };
        let Some(a) = c.active(id) else { return };
        if a.awaiting_reply
            || a.calls >= 8
            || packet.len() > 280_000
            || a.events.try_send(Event::Request(packet)).is_err()
        {
            c.cancel_capture();
            return;
        }
        a.calls += 1;
        a.awaiting_reply = true;
    }

    pub(crate) fn capture_result(&self, conn: Uuid, id: Uuid, ok: bool, jpeg: String, info: Value) {
        let mut registry = self.registry();
        let Some(c) = registry.conns.get_mut(&(self.owner, conn)) else { return };
        let Some(a) = c.active(id) else { return };
        if ok && !a.awaiting_reply && info.is_object() && jpeg.len() <= MAX_JPEG_BASE64 {
            let _ = a.events.try_send(Event::Result(jpeg, info));
        }
        c.capture.active = None;
    }

    pub(crate) async fn capture<F, Fut>(
        &self,
        target: &CaptureTarget,
        bundle: Value,
        size: (u32, u32),
        dark: bool,
        mut respond: F,
    ) -> Result<(String, Value)>
    where
        F: FnMut(String) -> Fut + Send,
        Fut: Future<Output = Result<String>> + Send,
    {
        ensure!(bundle["internet"] == false, "offline capture only");
        let (width, height) = size;
        let conn = target.conn;
        let id = Uuid::new_v4();
        let (events, mut rx) = mpsc::channel(1);
        {
            let mut registry = self.registry();
            let c = registry
                .conns
                .get_mut(&(self.owner, conn))
                .filter(|c| c.capture.epoch == Some(target.epoch))
                .context("approved desktop no longer available")?;
            ensure!(c.capture.active.is_none(), "desktop capture busy");
            c.tx.try_send(CoreToDevice::CaptureStart { id, bundle, width, height, dark })
                .map_err(|_| anyhow::anyhow!("desktop unavailable"))?;
            c.capture.active = Some(Active { id, events, awaiting_reply: false, calls: 0 });
        }
        let _guard = Cancel { devices: self, conn, id };
        tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                match rx.recv().await.context("desktop capture failed or revoked")? {
                    Event::Result(jpeg, info) => {
                        ensure!(info.to_string().len() <= 128 * 1024, "desktop diagnostics too large");
                        return Ok((jpeg, info));
                    }
                    Event::Request(packet) => {
                        let reply = tokio::select! {
                            biased;
                            _ = rx.recv() => bail!("desktop capture interrupted"),
                            r = respond(packet) => r?,
                        };
                        let mut registry = self.registry();
                        let c = registry.conns.get_mut(&(self.owner, conn)).context("desktop offline")?;
                        c.active(id).context("capture revoked")?.awaiting_reply = false;
                        c.tx.try_send(CoreToDevice::CaptureReply { id, reply })
                            .map_err(|_| anyhow::anyhow!("desktop unavailable"))?;
                    }
                }
            }
        })
        .await
        .context("desktop capture timed out")?
    }
}

pub(crate) const MAX_CAPTURE_BYTES: usize = 8 * 1024 * 1024;
const MAX_JPEG_BASE64: usize = MAX_CAPTURE_BYTES.div_ceil(3) * 4;

struct Cancel<'a> {
    devices: &'a Devices,
    conn: Uuid,
    id: Uuid,
}
impl Drop for Cancel<'_> {
    fn drop(&mut self) {
        if let Some(c) = self.devices.registry().conns.get_mut(&(self.devices.owner, self.conn))
            && c.active(self.id).is_some()
        {
            c.cancel_capture();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn connect(d: &Devices, session: Uuid, platform: &str) -> (Uuid, mpsc::Receiver<CoreToDevice>) {
        let (tx, rx) = mpsc::channel(8);
        let id = d.connect((session, "PC"), platform.into(), String::new(), None, vec![], tx);
        (id, rx)
    }
    fn start(d: &Devices, target: CaptureTarget) -> tokio::task::JoinHandle<Result<(String, Value)>> {
        let d = d.clone();
        tokio::spawn(async move {
            d.capture(&target, json!({"internet":false}), (390, 844), true, |packet| async move {
                ensure!(packet == "packet");
                Ok("[200,\"text/plain\",\"ok\"]".into())
            })
            .await
        })
    }
    async fn next(rx: &mut mpsc::Receiver<CoreToDevice>) -> Uuid {
        let CoreToDevice::CaptureStart { id, bundle, width: 390, height: 844, dark: true } =
            rx.recv().await.unwrap()
        else {
            panic!()
        };
        assert_eq!(bundle, json!({"internet":false}));
        id
    }

    #[tokio::test]
    async fn same_session_and_device_name_do_not_share_capture_or_connections() {
        let a = Devices::default();
        let b = a.scoped(Uuid::new_v4());
        let session = Uuid::new_v4();
        let (id, mut rx) = connect(&a, session, "linux");
        a.capture_available(id, true);
        assert!(b.capture_target(Some(session)).is_none());
        b.capture_available(id, false);
        let pin = a.capture_target(None).unwrap();
        assert!(start(&b, pin).await.unwrap().is_err());
        assert!(rx.try_recv().is_err());
        let (second, other) = connect(&b, session, "linux");
        assert_eq!(b.online()[0].name, "PC");
        b.disconnect(id);
        a.drop_session(session);
        assert!(rx.is_closed() && !other.is_closed());
        a.suspend();
        assert_eq!(b.online()[0].id, second);
        assert!(connect(&a, session, "linux").1.is_closed());
        b.clear();
        assert!(other.is_closed());
    }

    #[tokio::test]
    async fn opt_in_is_local_unambiguous_and_not_a_tool() {
        let d = Devices::default();
        let me = Uuid::new_v4();
        let (a, _a) = connect(&d, me, "windows");
        let (b, _b) = connect(&d, Uuid::new_v4(), "linux");
        let (web, _web) = connect(&d, me, "web");
        d.capture_available(web, true);
        d.set_tools(
            a,
            ["capture", "capsule_capture", "capture_start"]
                .map(|name| DeviceTool {
                    name: name.into(),
                    description: String::new(),
                    parameters: json!({}),
                })
                .to_vec(),
        );
        assert!(d.capture_target(Some(me)).is_none());
        d.capture_available(b, true);
        assert_eq!(d.capture_target(Some(me)).unwrap().conn, b);
        d.capture_available(a, true);
        assert!(d.capture_target(None).is_none());
        let pin = d.capture_target(Some(me)).unwrap();
        assert_eq!(pin.conn, a);
        assert_eq!(pin.name, "PC");
        assert_eq!(d.prepare(&Policy::default()).len(), 1);
        assert!(d.call("device_capsule_capture", &json!({"device":"PC"}), &Policy::default()).await.is_err());
        d.capture_available(a, false);
        d.capture_available(a, true);
        assert!(start(&d, pin).await.unwrap().is_err());
        let pin = d.capture_target(Some(me)).unwrap();
        d.disconnect(a);
        let (new, _new) = connect(&d, me, "macos");
        d.capture_available(new, true);
        assert!(start(&d, pin).await.unwrap().is_err());
        let (duplicate, _dup) = connect(&d, me, "linux");
        d.capture_available(duplicate, true);
        assert!(d.capture_target(Some(me)).is_none());
    }

    #[tokio::test]
    async fn only_pinned_connection_can_request_or_complete() {
        let d = Devices::default();
        let (a, mut rx) = connect(&d, Uuid::new_v4(), "linux");
        let (b, _other) = connect(&d, Uuid::new_v4(), "linux");
        d.capture_available(a, true);
        let task = start(&d, d.capture_target(None).unwrap());
        let id = next(&mut rx).await;
        d.capture_request(b, id, "wrong".into());
        d.capture_result(b, id, false, String::new(), json!({}));
        d.result(a, id, false, "not a tool".into());
        for _ in 0..8 {
            d.capture_request(a, id, "packet".into());
            assert!(
                matches!(rx.recv().await,Some(CoreToDevice::CaptureReply{id:call,reply}) if call==id && reply=="[200,\"text/plain\",\"ok\"]")
            );
        }
        d.capture_result(a, id, true, "jpeg".into(), json!({"text":"untrusted"}));
        assert_eq!(task.await.unwrap().unwrap(), ("jpeg".into(), json!({"text":"untrusted"})));
        assert!(rx.try_recv().is_err());
    }

    #[tokio::test]
    async fn invalid_or_failed_results_never_become_diagnostics() {
        let d = Devices::default();
        let (a, mut rx) = connect(&d, Uuid::new_v4(), "macos");
        d.capture_available(a, true);
        for (ok, info) in [
            (false, json!({"text":"spoof"})),
            (true, json!([])),
            (true, json!({"text":"x".repeat(128*1024)})),
        ] {
            let task = start(&d, d.capture_target(None).unwrap());
            let id = next(&mut rx).await;
            d.capture_result(a, id, ok, "jpeg".into(), info);
            assert!(task.await.unwrap().is_err());
        }
    }

    #[tokio::test(start_paused = true)]
    async fn cancellation_revocation_overlap_and_timeout_end_the_view() {
        let d = Devices::default();
        let session = Uuid::new_v4();
        let (conn, mut rx) = connect(&d, session, "linux");
        for cause in ["stop", "timeout", "overlap", "disabled", "signout"] {
            d.capture_available(conn, true);
            let task = start(&d, d.capture_target(None).unwrap());
            let id = next(&mut rx).await;
            match cause {
                "stop" => task.abort(),
                "timeout" => tokio::time::advance(Duration::from_secs(11)).await,
                "overlap" => {
                    d.capture_request(conn, id, "packet".into());
                    d.capture_request(conn, id, "packet".into());
                }
                "disabled" => d.capture_available(conn, false),
                _ => d.drop_session(session),
            }
            assert!(!matches!(task.await, Ok(Ok(_))));
            assert!(matches!(rx.recv().await,Some(CoreToDevice::Cancel{id:call}) if call==id));
        }
    }
}
