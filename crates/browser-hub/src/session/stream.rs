//! Direct control: frames and input flow independently over one sealed channel.
//! Chromium holds back frames until they are acknowledged, so a slow client
//! skips to the current page instead of replaying old ones.
use super::Session;
use anyhow::{Context, Result, anyhow, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use crypto_box::{
    Nonce, PublicKey, SalsaBox,
    aead::{Aead, AeadCore, OsRng},
};
use serde_json::{Value, json};
use std::{
    sync::Mutex as StdMutex,
    sync::atomic::{AtomicU64, Ordering},
    time::{Duration, Instant},
};
use tokio::sync::{Notify, Semaphore, broadcast::error::RecvError, mpsc};
use unum_proto::browser::{PointerButton, PointerPhase, StreamCommand, StreamEvent, StreamInput};
use uuid::Uuid;

mod observe;
mod popups;
pub(super) use observe::Observers;

const IN_FLIGHT: usize = 2;
/// The screencast is one pixel per CSS pixel. Once the page rests, dense
/// screens get one full-resolution picture.
const REST: Duration = Duration::from_millis(220);
const SHARP_EVERY: Duration = Duration::from_millis(1000);
const SHARP_MAX: Duration = Duration::from_secs(8);
/// Capturing a picture makes Chromium repeat a few screencast frames.
const ECHO: Duration = Duration::from_millis(300);
/// Frames that keep coming for this long are movement, such as a video.
const MOVING: Duration = Duration::from_millis(800);
const MAX_INPUT: usize = 16 * 1024;

/// Follows focus through open shadow roots.
const ACTIVE: &str = "let a=document.activeElement; while(a&&a.shadowRoot&&a.shadowRoot.activeElement)a=a.shadowRoot.activeElement;";

/// What the user typed since focus last moved. Masking works on whole values,
/// never on single keystrokes.
#[derive(Default)]
struct Typed {
    run: String,
    /// Last run and field value added to the mask list.
    kept: String,
    field: String,
}

struct Channel {
    seal: SalsaBox,
    seq: AtomicU64,
    out: mpsc::Sender<Vec<u8>>,
}

impl Channel {
    fn next(&self) -> u64 {
        self.seq.fetch_add(1, Ordering::Relaxed) + 1
    }
    async fn send(&self, event: &StreamEvent, body: &[u8]) -> Result<()> {
        let header = serde_json::to_vec(event)?;
        let mut plain = Vec::with_capacity(4 + header.len() + body.len());
        plain.extend((header.len() as u32).to_be_bytes());
        plain.extend(&header);
        plain.extend(body);
        let nonce = SalsaBox::generate_nonce(&mut OsRng);
        let sealed =
            self.seal.encrypt(&nonce, plain.as_slice()).map_err(|_| anyhow!("could not protect frame"))?;
        self.out.send([nonce.as_slice(), &sealed].concat()).await.map_err(|_| anyhow!("viewer closed"))
    }
    fn open(&self, bytes: &[u8]) -> Result<StreamCommand> {
        ensure!((40..=MAX_INPUT).contains(&bytes.len()), "invalid input");
        let plain = self
            .seal
            .decrypt(Nonce::from_slice(&bytes[..24]), &bytes[24..])
            .map_err(|_| anyhow!("invalid input"))?;
        serde_json::from_slice(&plain).map_err(|_| anyhow!("invalid viewer action"))
    }
}

struct Live {
    standalone: bool,
    workers: std::sync::atomic::AtomicBool,
    popup: StdMutex<Option<popups::Offer>>,
    direct: bool,
    channel: Channel,
    frames: Semaphore,
    /// Focus, cursor or address may have changed.
    probe: Notify,
    deferred_resize: StdMutex<Option<(u32, u32, f64, bool)>>,
    size: StdMutex<(u32, u32, f64)>,
    point: StdMutex<(f64, f64)>,
    typed: StdMutex<Typed>,
    /// While Chromium captures a dense picture it misplaces pointer input, so
    /// the two take turns. True while a button or finger is down.
    pointer: tokio::sync::Mutex<bool>,
    /// Last input that can change the page, unlike hovering.
    acted: StdMutex<Instant>,
}

impl Session {
    /// Runs until the viewer leaves (false) or returns control (true).
    pub async fn stream(
        &self,
        device: Uuid,
        mut input: mpsc::Receiver<Vec<u8>>,
        out: mpsc::Sender<Vec<u8>>,
    ) -> Result<bool> {
        let hello =
            tokio::time::timeout(Duration::from_secs(10), input.recv()).await?.context("viewer closed")?;
        ensure!(hello.len() > 32, "invalid input");
        let key: [u8; 32] = hello[..32].try_into()?;
        let busy = self.busy.lock().await;
        let (live, mut turn, first) = {
            ensure!(!*self.closed.borrow(), "browser closed");
            let mut state = self.viewer.lock().await;
            let lease = state.as_mut().context("no active handoff")?;
            ensure!(self.idle_for() < super::HANDOFF_IDLE, "handoff expired");
            let channel = Channel {
                seal: SalsaBox::new(&PublicKey::from(key), &lease.key),
                seq: AtomicU64::new(0),
                out,
            };
            // Only a holder of the key can claim or replace the lease.
            let first = channel.open(&hello[32..])?;
            ensure!(matches!(first.input, StreamInput::Resize { .. }), "open the viewer first");
            if let Some((owner, used, seq, last)) = lease.owner {
                ensure!(
                    owner == device || last.elapsed() > Duration::from_secs(5),
                    "another device is controlling this page"
                );
                ensure!(used != key || first.seq > seq, "stale input");
            }
            lease.owner = Some((device, key, first.seq, Instant::now()));
            let (sender, turn) = tokio::sync::watch::channel(());
            lease.stream = Some(sender);
            let live = Live {
                popup: Default::default(),
                direct: lease.direct,
                standalone: lease.standalone,
                workers: Default::default(),
                channel,
                frames: Semaphore::new(IN_FLIGHT),
                probe: Notify::new(),
                deferred_resize: Default::default(),
                size: StdMutex::new((0, 0, 1.)),
                point: StdMutex::new((0., 0.)),
                typed: StdMutex::default(),
                pointer: Default::default(),
                acted: StdMutex::new(Instant::now()),
            };
            (live, turn, first)
        };
        self.touch();
        let result = async {
            // Subscribe before the first resize starts the screencast.
            let events = self.shared.cdp.events();
            let last = first.seq;
            let resized = self.apply(&live, first).await;
            drop(busy);
            resized?;
            tokio::select! { biased;
                _ = turn.changed() => Err(anyhow!("viewer opened elsewhere")),
                _ = self.wait_closed() => Err(anyhow!("browser closed")),
                r = self.push_dialogs(&live) => r.map(|()|false),
                r = self.read_input(&live, device, key, last, &mut input) => r,
                r = self.push_frames(&live, events) => r.map(|()| false),
                r = self.push_popups(&live) => r.map(|()| false),
                r = self.push_page(&live) => r.map(|()| false),
            }
        }
        .await;
        self.remember_typed(&live, true).await;
        // A newer connection owns the page and its screencast now.
        let _busy = self.busy.lock().await;
        if turn.has_changed().is_ok() {
            let _ = self.shared.cdp.call("Page.stopScreencast", json!({})).await;
        }
        result
    }

    // Independent of screencast ACKs and renderer probes. A reconnect always
    // receives the pending instance, even if it opened before the lease.
    async fn push_dialogs(&self, live: &Live) -> Result<()> {
        let mut changes = self.shared.dialogs.subscribe();
        let mut previous = None;
        loop {
            let (dialog, message) = {
                let state = changes.borrow_and_update();
                if self.disconnected() {
                    return Err(anyhow!("browser closed"));
                }
                let dialog = if state.pending { self.dialog_identity(&state) } else { None };
                (dialog, state.message.clone())
            };
            let next = dialog.as_ref().map(|d| d.id);
            if previous != next {
                let seq = live.channel.next();
                live.channel.send(&StreamEvent::Dialog { seq, dialog, message }, &[]).await?;
                previous = next;
                live.probe.notify_one();
            }
            changes.changed().await?;
        }
    }

    async fn read_input(
        &self,
        live: &Live,
        device: Uuid,
        key: [u8; 32],
        mut last: u64,
        input: &mut mpsc::Receiver<Vec<u8>>,
    ) -> Result<bool> {
        let mut queued = None;
        loop {
            let command = match queued.take() {
                Some(command) => command,
                None => match input.recv().await {
                    Some(bytes) => live.channel.open(&bytes)?,
                    None => return Ok(false),
                },
            };
            // Only the newest of several waiting hover positions matters.
            if matches!(command.input, StreamInput::Pointer { phase: PointerPhase::Move, .. })
                && let Ok(bytes) = input.try_recv()
            {
                let next = live.channel.open(&bytes)?;
                let newer = matches!(next.input, StreamInput::Pointer { phase: PointerPhase::Move, .. });
                queued = Some(next);
                if newer {
                    continue;
                }
            }
            ensure!(command.seq > last, "stale input");
            last = command.seq;
            let _busy = self.busy.lock().await;
            ensure!(!*self.closed.borrow(), "browser closed");
            {
                let mut state = self.viewer.lock().await;
                let lease = state.as_mut().context("no active handoff")?;
                ensure!(
                    lease.stream.is_some()
                        && lease.owner.is_some_and(|o| o.1 == key && o.0 == device && o.2 < last),
                    "viewer opened elsewhere"
                );
                lease.owner = Some((device, key, last, Instant::now()));
            }
            ensure!(self.idle_for() < super::HANDOFF_IDLE, "handoff expired");
            if matches!(command.input, StreamInput::Return) {
                ensure!(!live.direct, "not a handoff");
                if self.dialog().is_none() {
                    match self.hand_back(live).await {
                        Ok(true) => return Ok(true),
                        Err(e) if self.dialog().is_none() => return Err(e),
                        _ => (),
                    }
                }
                drop(_busy);
                live.channel.send(&StreamEvent::ReturnRefused { seq: live.channel.next() }, &[]).await?;
                continue;
            }
            if !matches!(command.input, StreamInput::Ack) {
                self.touch();
            }
            self.apply(live, command).await?;
        }
    }

    async fn hand_back(&self, live: &Live) -> Result<bool> {
        self.remember_typed(live, true).await;
        ensure!(!*self.closed.borrow(), "browser closed");
        let cdp = &self.shared.cdp;
        let Ok(page) = self.returnable_document().await else { return Ok(false) };
        self.shared.save().await?;
        if self.dialog().is_some() || self.returnable_document().await.ok() != Some(page) {
            return Ok(false);
        }
        let _ = cdp.call("Page.stopScreencast", json!({})).await;
        cdp.call("Emulation.setTouchEmulationEnabled", json!({"enabled":false})).await?;
        cdp.call("Emulation.clearDeviceMetricsOverride", json!({})).await?;
        if self.dialog().is_some() {
            return Ok(false);
        }
        self.shared.manual.store(false, std::sync::atomic::Ordering::Release);
        *self.viewer.lock().await = None;
        Ok(true)
    }

    /// Input the page cannot take is not an error: the user sees the page and retries.
    async fn apply(&self, live: &Live, command: StreamCommand) -> Result<()> {
        if let StreamInput::Dialog { id, accept, text } = command.input {
            self.owner_answer(&command.origin, id, accept, text).await?;
            live.probe.notify_one();
            return self.resume_resize(live).await;
        }
        let revision = self.dialog_revision();
        if let StreamInput::Resize { width, height, scale, touch } = command.input {
            *live.deferred_resize.lock().unwrap() = Some((width, height, scale, touch));
            return self.resume_resize(live).await;
        }
        if !matches!(command.input, StreamInput::Ack) && self.dialog().is_some() {
            return Ok(());
        }
        let result = self.apply_page(live, command).await;
        if self.dialog_revision() != revision {
            return Ok(());
        }
        result
    }

    // Layout configuration, not page input. A pending modal can precede the
    // handshake and Chromium won't service Emulation until it is answered.
    async fn resume_resize(&self, live: &Live) -> Result<()> {
        if self.dialog().is_some() {
            return Ok(());
        }
        let resize = live.deferred_resize.lock().unwrap().take();
        let Some((width, height, scale, touch)) = resize else { return Ok(()) };
        let cdp = &self.shared.cdp;
        let result: Result<()> = async {
            let (width, height) = (width.clamp(240, 4096), height.clamp(160, 4096));
            let scale = if scale.is_finite() { scale.clamp(1., 3.) } else { 1. };
            cdp.call(
                "Emulation.setDeviceMetricsOverride",
                json!({"width":width,"height":height,"deviceScaleFactor":scale,"mobile":touch}),
            )
            .await?;
            cdp.call(
                "Emulation.setTouchEmulationEnabled",
                json!({"enabled":touch,"maxTouchPoints":if touch {5} else {1}}),
            )
            .await?;
            *live.size.lock().unwrap() = (width, height, scale);
            // Restarting always yields a frame, even when nothing moves.
            let _ = cdp.call("Page.stopScreencast", json!({})).await;
            cdp.call("Page.startScreencast", json!({"format":"jpeg","quality":72})).await?;
            Ok(())
        }
        .await;
        if self.dialog().is_some() {
            *live.deferred_resize.lock().unwrap() = resize;
            return Ok(());
        }
        live.probe.notify_one();
        result
    }

    async fn apply_page(&self, live: &Live, command: StreamCommand) -> Result<()> {
        let cdp = &self.shared.cdp;
        let (w, h, _) = *live.size.lock().unwrap();
        let at = |x: f64, y: f64| (x.clamp(0., 1.) * w as f64, y.clamp(0., 1.) * h as f64);
        // Taps and keystrokes meant for one site must not reach the next.
        let guarded = match &command.input {
            StreamInput::Pointer { phase, .. } | StreamInput::Touch { phase, .. } => {
                *phase == PointerPhase::Down
            }
            StreamInput::Key { .. } | StreamInput::Text { .. } | StreamInput::Compose { .. } => true,
            _ => false,
        };
        if guarded
            && (command.origin.is_empty()
                || self.owner_origin().await.ok().as_deref() != Some(&command.origin))
        {
            live.probe.notify_one();
            return Ok(());
        }
        if !matches!(
            command.input,
            StreamInput::Ack
                | StreamInput::Pointer { phase: PointerPhase::Move, button: PointerButton::None, .. }
        ) {
            *live.acted.lock().unwrap() = Instant::now();
        }
        let mut pointer = match &command.input {
            StreamInput::Pointer { .. } | StreamInput::Touch { .. } | StreamInput::Wheel { .. } => {
                Some(live.pointer.lock().await)
            }
            _ => None,
        };
        if let (Some(down), StreamInput::Pointer { phase, .. } | StreamInput::Touch { phase, .. }) =
            (pointer.as_deref_mut(), &command.input)
            && *phase != PointerPhase::Move
        {
            *down = *phase == PointerPhase::Down;
        }
        match command.input {
            StreamInput::Ack => {
                if live.frames.available_permits() < IN_FLIGHT {
                    live.frames.add_permits(1);
                }
                return Ok(());
            }
            StreamInput::Watch | StreamInput::Dialog { .. } => return Err(anyhow!("invalid viewer action")),
            StreamInput::Return => return Ok(()),
            StreamInput::Resize { .. } => unreachable!(),
            StreamInput::Pointer { phase, x, y, button, clicks, modifiers } => {
                if phase == PointerPhase::Down {
                    self.remember_typed(live, true).await;
                }
                let (x, y) = at(x, y);
                *live.point.lock().unwrap() = (x, y);
                let kind = match phase {
                    PointerPhase::Down => "mousePressed",
                    PointerPhase::Move => "mouseMoved",
                    PointerPhase::Up | PointerPhase::Cancel => "mouseReleased",
                };
                let (button, held) = match button {
                    PointerButton::None => ("none", 0),
                    PointerButton::Left => ("left", 1),
                    PointerButton::Right => ("right", 2),
                    PointerButton::Middle => ("middle", 4),
                };
                let buttons = if kind == "mouseReleased" { 0 } else { held };
                self.soft(
                    "Input.dispatchMouseEvent",
                    json!({"type":kind,"x":x,"y":y,"button":button,"buttons":buttons,
                        "clickCount":clicks.min(3),"modifiers":modifiers & 15}),
                )
                .await?;
            }
            StreamInput::Touch { phase, points } => {
                if phase == PointerPhase::Down {
                    self.remember_typed(live, true).await;
                }
                let kind = match phase {
                    PointerPhase::Down => "touchStart",
                    PointerPhase::Move => "touchMove",
                    PointerPhase::Up => "touchEnd",
                    PointerPhase::Cancel => "touchCancel",
                };
                // CDP takes CSS pixels relative to the visible viewport. A wide page
                // can be shrunk to fit a phone, and a pinch changes this even
                // without a resize. Chromium adds the pan offset itself.
                let mut touches = Vec::new();
                if !points.is_empty() {
                    let metrics = match cdp.call("Page.getLayoutMetrics", json!({})).await {
                        Ok(metrics) => metrics,
                        Err(e) if cdp.disconnected() => return Err(e),
                        Err(_) => return Ok(()),
                    };
                    let view = &metrics["cssVisualViewport"];
                    let width = view["clientWidth"].as_f64().context("no visual viewport width")?;
                    let height = view["clientHeight"].as_f64().context("no visual viewport height")?;
                    for (id, &(x, y)) in points.iter().take(5).enumerate() {
                        let (x, y) = (x.clamp(0., 1.) * width, y.clamp(0., 1.) * height);
                        touches.push(json!({"x":x,"y":y,"id":id}));
                    }
                }
                self.soft("Input.dispatchTouchEvent", json!({"type":kind,"touchPoints":touches})).await?;
            }
            StreamInput::Wheel { x, y, dx, dy, modifiers } => {
                let (x, y) = at(x, y);
                self.soft(
                    "Input.dispatchMouseEvent",
                    json!({"type":"mouseWheel","x":x,"y":y,"deltaX":dx.clamp(-2000.,2000.),
                        "deltaY":dy.clamp(-2000.,2000.),"modifiers":modifiers & 15}),
                )
                .await?;
            }
            StreamInput::Key { key, modifiers } => {
                // The value may be gone once Enter submits the form.
                self.remember_typed(live, matches!(key.as_str(), "Enter" | "Tab")).await;
                self.press(&key, modifiers & 15).await?;
            }
            StreamInput::Compose { text } => {
                ensure!(text.len() <= 2048, "invalid text length");
                self.protect_field().await?;
                let n = text.encode_utf16().count();
                self.soft(
                    "Input.imeSetComposition",
                    json!({"text":text,"selectionStart":n,"selectionEnd":n}),
                )
                .await?;
            }
            StreamInput::Text { text } => {
                ensure!(!text.is_empty() && text.len() <= 8192, "invalid text length");
                self.protect_field().await?;
                live.typed.lock().unwrap().run.push_str(&text);
                self.soft("Input.insertText", json!({"text":text})).await?;
                self.remember_typed(live, false).await;
            }
            StreamInput::ServiceWorkers { enabled } => {
                // This page has its own disposable context, never shared with
                // an agent or a capsule. Never change the storage control page.
                if live.standalone
                    && self.owner_origin().await.ok().as_deref() == Some(&command.origin)
                    && cdp.call("Network.setBypassServiceWorker", json!({"bypass":!enabled})).await.is_ok()
                {
                    live.workers.store(enabled, Ordering::Release);
                }
                live.channel
                    .send(
                        &StreamEvent::ServiceWorkers {
                            seq: live.channel.next(),
                            enabled: live.workers.load(Ordering::Acquire),
                        },
                        &[],
                    )
                    .await?;
            }
            StreamInput::Popup { id, open } => {
                self.answer_popup(live, &command.origin, id, open).await?;
            }
            StreamInput::Navigate { url } => {
                self.remember_typed(live, true).await;
                if (url.len() > 2048
                    || owner_address(&url).is_err()
                    || self.owner_origin().await.ok().as_deref() != Some(&command.origin)
                    || self.navigate(&url).await.is_err())
                    && self.dialog().is_none()
                {
                    live.channel
                        .send(&StreamEvent::NavigationFailed { seq: live.channel.next() }, &[])
                        .await?;
                }
            }
            StreamInput::Back => self.travel(live, "history.back()").await?,
            StreamInput::Forward => self.travel(live, "history.forward()").await?,
            StreamInput::Reload => {
                self.remember_typed(live, true).await;
                self.soft("Page.reload", json!({})).await?;
            }
        }
        live.probe.notify_one();
        Ok(())
    }

    async fn travel(&self, live: &Live, script: &str) -> Result<()> {
        self.remember_typed(live, true).await;
        self.soft("Runtime.evaluate", json!({"expression":script})).await
    }

    /// A page may reject input or navigate away under it. Only losing the
    /// browser ends the connection.
    async fn soft(&self, method: &str, params: Value) -> Result<()> {
        let cdp = &self.shared.cdp;
        match cdp.call_timeout(method, params, Duration::from_secs(10)).await {
            Err(e) if cdp.disconnected() => Err(e),
            _ => Ok(()),
        }
    }

    async fn press(&self, key: &str, modifiers: u8) -> Result<()> {
        let one = key.chars().next().filter(|_| key.chars().count() == 1);
        let (code, vk, text) = match (key, one) {
            ("Enter", _) => ("Enter".into(), 13, Some("\r")),
            ("Tab", _) => ("Tab".into(), 9, None),
            ("Space", _) => ("Space".into(), 32, Some(" ")),
            ("Escape", _) => ("Escape".into(), 27, None),
            ("Backspace", _) => ("Backspace".into(), 8, None),
            ("Delete", _) => ("Delete".into(), 46, None),
            ("Home", _) => ("Home".into(), 36, None),
            ("End", _) => ("End".into(), 35, None),
            ("PageUp", _) => ("PageUp".into(), 33, None),
            ("PageDown", _) => ("PageDown".into(), 34, None),
            ("ArrowLeft", _) => ("ArrowLeft".into(), 37, None),
            ("ArrowUp", _) => ("ArrowUp".into(), 38, None),
            ("ArrowRight", _) => ("ArrowRight".into(), 39, None),
            ("ArrowDown", _) => ("ArrowDown".into(), 40, None),
            // Shortcuts only: Ctrl+A and similar, never typed text.
            (_, Some(c)) if c.is_ascii_alphabetic() && modifiers & 6 != 0 => {
                let c = c.to_ascii_uppercase();
                (format!("Key{c}"), c as u32, None)
            }
            _ => return Ok(()),
        };
        let mut event = json!({"type":if text.is_some() {"keyDown"} else {"rawKeyDown"},"key":key,"code":code,
            "windowsVirtualKeyCode":vk,"modifiers":modifiers});
        if key == "Space" {
            event["key"] = json!(" ");
        }
        if modifiers & 6 != 0 && key.eq_ignore_ascii_case("a") {
            event["commands"] = json!(["selectAll"]);
        }
        if let Some(text) = text {
            event["text"] = json!(text);
        }
        self.soft("Input.dispatchKeyEvent", event.clone()).await?;
        event["type"] = json!("keyUp");
        event.as_object_mut().unwrap().retain(|k, _| k != "text" && k != "commands");
        self.soft("Input.dispatchKeyEvent", event).await
    }

    /// Before any character arrives, bar the agent from reading this document
    /// in full and tag the field.
    async fn protect_field(&self) -> Result<()> {
        self.mark_private().await?;
        let script = format!(
            "(() => {{ {ACTIVE} if(a&&a.matches('input,textarea')||a&&a.isContentEditable) a.setAttribute('data-unum-filled',''); }})()"
        );
        self.soft("Runtime.evaluate", json!({"expression":script})).await
    }

    /// Masks what was typed and the resulting field value. While the same field
    /// is edited the newest value replaces the last one, so prefixes do not pile up.
    async fn remember_typed(&self, live: &Live, done: bool) {
        if live.typed.lock().unwrap().run.is_empty() {
            return;
        }
        let script = format!(
            "(() => {{ {ACTIVE} return a&&a.hasAttribute('data-unum-filled') ? String(a.value??a.innerText??'').slice(0,8192) : ''; }})()"
        );
        let field = self
            .shared
            .cdp
            .eval(&script)
            .await
            .ok()
            .and_then(|v| v.as_str().map(str::to_owned))
            .unwrap_or_default();
        let mut typed = live.typed.lock().unwrap();
        let mut secrets = self.secrets.lock().unwrap();
        // Masking one or two letters would blank unrelated page text. Two
        // syllables or ideographs are already a word or a name.
        let mut keep = |old: &str, new: &str| {
            if new.chars().count() < if new.is_ascii() { 3 } else { 2 } || secrets.iter().any(|s| s == new) {
                return;
            }
            match secrets.iter_mut().rev().take(2).find(|s| !old.is_empty() && *s == old) {
                Some(slot) if new.starts_with(old) => *slot = new.to_owned(),
                _ => secrets.push(new.to_owned()),
            }
        };
        let run = typed.run.clone();
        keep(&typed.kept, &run);
        if !field.is_empty() && field != run {
            keep(&typed.field, &field);
        }
        typed.kept = run;
        typed.field = field;
        if done {
            *typed = Typed::default();
        }
    }

    async fn push_frames(
        &self,
        live: &Live,
        mut events: tokio::sync::broadcast::Receiver<Value>,
    ) -> Result<()> {
        let cdp = &self.shared.cdp;
        // Low-resolution picture sent last, and the sharp one replacing it.
        let mut low = Vec::new();
        let mut sharp: Option<(Vec<u8>, Instant)> = None;
        // Newest frame withheld while a sharp picture is shown.
        let mut held: Option<Vec<u8>> = None;
        // First and latest frame of the current uninterrupted run.
        let mut run = (Instant::now(), Instant::now());
        let mut due = None;
        let mut every = SHARP_EVERY;
        loop {
            let event = tokio::select! {
                event = events.recv() => match event {
                    Ok(event) => event,
                    Err(RecvError::Lagged(_)) => continue,
                    Err(RecvError::Closed) => return Err(anyhow!("browser closed")),
                },
                _ = tokio::time::sleep_until(due.unwrap_or_else(Instant::now).into()), if due.is_some() => {
                    due = None;
                    // Only echoes of the last capture arrived: nothing changed.
                    if held.take().is_some_and(|frame| sharp.is_some() && frame == low) {
                        continue;
                    }
                    let pointer = live.pointer.lock().await;
                    if *pointer {
                        due = Some(Instant::now() + REST);
                        continue;
                    }
                    let (width, height, _) = *live.size.lock().unwrap();
                    let started = Instant::now();
                    let shot = cdp.call_timeout("Page.captureScreenshot",
                        json!({"format":"jpeg","quality":80}), Duration::from_secs(2)).await;
                    drop(pointer);
                    let data = shot.ok().and_then(|s| STANDARD.decode(s["data"].as_str()?).ok());
                    let resized = (width, height) != { let s = live.size.lock().unwrap(); (s.0, s.1) };
                    // Input during the capture makes it stale; its frames follow.
                    if let Some(data) = data
                        && !resized
                        && *live.acted.lock().unwrap() < started
                    {
                        if sharp.as_ref().is_none_or(|(last, _)| *last != data) {
                            self.push_frame(live, width, height, true, &data).await?;
                        }
                        sharp = Some((data, Instant::now()));
                        // JPEG noise can look like a change. Back off when idle.
                        every = (every * 2).min(SHARP_MAX);
                    }
                    continue;
                }
            };
            match event["method"].as_str() {
                Some("Page.screencastFrame") => {
                    let params = &event["params"];
                    let ack = json!({"sessionId":params["sessionId"]});
                    let meta = &params["metadata"];
                    let size = |k: &str| meta[k].as_f64().unwrap_or_default().round() as u32;
                    let data = STANDARD.decode(params["data"].as_str().unwrap_or_default())?;
                    let (width, height) = (size("deviceWidth"), size("deviceHeight"));
                    let dense = live.size.lock().unwrap().2 > 1.;
                    let acted = *live.acted.lock().unwrap();
                    let now = Instant::now();
                    run = (if now - run.1 > REST { now } else { run.0 }, now);
                    if let Some((_, at)) = &sharp
                        && acted < *at
                        && now - run.0 < MOVING
                    {
                        // An echo, a blinking caret or a small update: keep the
                        // sharp picture and replace it with another sharp one.
                        held = Some(data);
                        due = Some((*at + ECHO.max(every.saturating_sub(SHARP_EVERY))).max(now + REST));
                    } else if width > 0 && height > 0 {
                        // Movement: show it now, sharpen once it rests.
                        self.push_frame(live, width, height, false, &data).await?;
                        low = data;
                        sharp = None;
                        held = None;
                        every = SHARP_EVERY;
                        due = dense.then_some(now + REST);
                    }
                    self.soft("Page.screencastFrameAck", ack).await?;
                }
                Some("Page.frameNavigated" | "Page.navigatedWithinDocument" | "Page.loadEventFired") => {
                    live.probe.notify_one();
                }
                _ => {}
            }
        }
    }

    async fn push_frame(&self, live: &Live, width: u32, height: u32, sharp: bool, data: &[u8]) -> Result<()> {
        live.frames.acquire().await?.forget();
        let seq = live.channel.next();
        live.channel.send(&StreamEvent::Frame { seq, width, height, sharp }, data).await
    }

    /// Address, focus and cursor, sent only when they change.
    async fn push_page(&self, live: &Live) -> Result<()> {
        let mut last = None;
        loop {
            let origin = self.owner_origin().await.unwrap_or_default();
            let (x, y) = *live.point.lock().unwrap();
            let script = format!(
                r#"(() => {{ {ACTIVE}
                const text=!!a&&(a.isContentEditable||a.matches('textarea:enabled:not([readonly]),input:enabled:not([readonly]):is(:not([type]),[type=text],[type=email],[type=password],[type=search],[type=tel],[type=url],[type=number])'));
                const hit=document.elementFromPoint({x},{y});
                let cursor=hit?getComputedStyle(hit).cursor:'auto';
                if(cursor==='auto'&&hit) cursor=hit.closest('a[href]')?'pointer':hit.matches('input:not([type=button],[type=submit],[type=checkbox],[type=radio]),textarea')||hit.isContentEditable?'text':'default';
                return [text, text&&(a.isContentEditable||a.matches('textarea')), text&&a.matches('[type=password]'), cursor.slice(0,32), text?[a.getBoundingClientRect().top/innerHeight,a.getBoundingClientRect().bottom/innerHeight].map(v=>Math.round(Math.min(1,Math.max(0,v))*200)/200):null]; }})()"#
            );
            let page = self.shared.cdp.eval(&script).await.unwrap_or_default();
            let now = (
                origin,
                page[0] == true,
                page[1] == true,
                page[2] == true,
                page[3].as_str().unwrap_or("default").to_owned(),
                page[4][0].as_f64().zip(page[4][1].as_f64()),
            );
            if last.as_ref() != Some(&now) {
                let (origin, editable, multiline, private, cursor, field) = now.clone();
                let seq = live.channel.next();
                live.channel
                    .send(
                        &StreamEvent::Page { seq, origin, editable, multiline, private, cursor, field },
                        &[],
                    )
                    .await?;
                last = Some(now);
            }
            live.probe.notified().await;
            // Let the page react, and coalesce bursts such as mouse moves.
            tokio::time::sleep(Duration::from_millis(60)).await;
        }
    }
}

// Explicit addresses and intercepted document redirects share the same web-only policy.
pub(super) fn owner_address(url: &str) -> Result<()> {
    let (_, rest) = url.split_once("://").context("invalid address")?;
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    ensure!(
        !authority.is_empty()
            && !authority.contains('@')
            && !url.contains('\\')
            && url.trim() == url
            && !url.chars().any(char::is_control),
        "invalid address"
    );
    super::operations::web_origin(url)?;
    Ok(())
}

#[test]
fn owner_addresses_require_plain_web_destinations() {
    for url in [
        "file:///tmp",
        "javascript:1",
        "about:blank",
        "chrome://settings",
        "data:text/plain,hi",
        "https://a:b@example.org",
        "https://@example.org",
        "https:///user@example.org",
        "http://a\nb",
    ] {
        assert!(owner_address(url).is_err());
    }
    for url in ["https://example.org/admin", "http://example.org/login?next=/delete"] {
        assert!(owner_address(url).is_ok());
    }
}
