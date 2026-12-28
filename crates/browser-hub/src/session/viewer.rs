//! Single-tab handoff. The same lock covers agent operations, frames, input and return.
use super::Session;
use anyhow::{Context, Result, anyhow, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use crypto_box::{
    Nonce, PublicKey, SalsaBox, SecretKey,
    aead::{Aead, AeadCore, OsRng},
};
use serde_json::json;
use std::time::{Duration, Instant};
use unum_proto::browser::{Handoff, ViewerAction, ViewerCommand, ViewerFrame, ViewerPacket, ViewerReply};
use uuid::Uuid;

pub(super) struct Lease {
    pub(super) direct: bool,
    pub(super) standalone: bool,
    pub(super) key: SecretKey,
    pub(super) owner: Option<(Uuid, [u8; 32], u64, Instant)>,
    /// Replacing or dropping this sender also stops a silent frame consumer.
    pub(super) stream: Option<tokio::sync::watch::Sender<()>>,
}

/// A handoff ends after this long without user input.
pub const HANDOFF_IDLE: Duration = Duration::from_secs(600);

impl Session {
    pub(super) async fn agent_lock(&self) -> Result<tokio::sync::MutexGuard<'_, ()>> {
        let lock = self.busy.lock().await;
        ensure!(!*self.closed.borrow(), "browser closed");
        ensure!(self.viewer.lock().await.is_none(), "the user has browser control");
        self.touch();
        Ok(lock)
    }

    pub async fn control_key(&self) -> Option<[u8; 32]> {
        self.viewer.lock().await.as_ref().map(|lease| *lease.key.public_key().as_bytes())
    }
    // The empty sentinel permits address entry, never page input or return.
    pub(super) async fn owner_origin(&self) -> Result<String> {
        if let Some(url) = self.pending_url() {
            return Ok(super::origin_of(&url).unwrap_or_default());
        }
        let tree = self.shared.cdp.call("Page.getFrameTree", json!({})).await?;
        let frame = &tree["frameTree"]["frame"];
        Ok(if frame["unreachableUrl"].is_string() {
            String::new()
        } else {
            super::origin_of(frame["url"].as_str().context("missing document")?).unwrap_or_default()
        })
    }

    pub async fn handoff(&self) -> Result<Handoff> {
        let _busy = self.agent_lock().await?;
        self.start_control(self.owner_origin().await?, false, false).await
    }

    pub async fn direct_control(&self) -> Result<[u8; 32]> {
        self.open_control(true).await
    }

    pub async fn sign_in_control(&self) -> Result<[u8; 32]> {
        self.open_control(false).await
    }

    async fn open_control(&self, standalone: bool) -> Result<[u8; 32]> {
        let _busy = self.agent_lock().await?;
        ensure!(self.frame_value("url").await? == "about:blank", "expected fresh tab");
        Ok(self.start_control(String::new(), true, standalone).await?.public_key)
    }

    async fn start_control(&self, origin: String, direct: bool, standalone: bool) -> Result<Handoff> {
        self.verification.lock().unwrap().take();
        let key = SecretKey::generate(&mut OsRng);
        let public_key = *key.public_key().as_bytes();
        self.stop_observing().await;
        self.shared.generation.fetch_add(1, std::sync::atomic::Ordering::AcqRel);
        self.shared.manual.store(true, std::sync::atomic::Ordering::Release);
        *self.viewer.lock().await = Some(Lease { direct, standalone, key, owner: None, stream: None });
        Ok(Handoff { origin, public_key })
    }

    pub async fn viewer(&self, device: Uuid, packet: ViewerPacket) -> Result<ViewerReply> {
        let _busy = self.busy.lock().await;
        ensure!(!*self.closed.borrow(), "browser closed");
        let mut state = self.viewer.lock().await;
        let lease = state.as_mut().context("no active handoff")?;
        ensure!(self.idle_for() < HANDOFF_IDLE, "handoff expired");
        ensure!(packet.ciphertext.len() <= 16384, "input too long");
        let bytes = STANDARD.decode(packet.ciphertext)?;
        ensure!(bytes.len() >= 40, "invalid input");
        let channel = SalsaBox::new(&PublicKey::from(packet.public_key), &lease.key);
        let plain = channel
            .decrypt(Nonce::from_slice(&bytes[..24]), &bytes[24..])
            .map_err(|_| anyhow!("invalid input"))?;
        let command: ViewerCommand =
            serde_json::from_slice(&plain).map_err(|_| anyhow!("invalid viewer action"))?;
        let seq = command.seq;
        if let Some((id, key, prev, last)) = lease.owner {
            ensure!(id == device, "another device is controlling this page");
            if key == packet.public_key {
                ensure!(seq > prev, "stale input");
            } else {
                ensure!(
                    last.elapsed() > Duration::from_secs(5) && matches!(command.action, ViewerAction::Frame),
                    "viewer already open; retry in five seconds"
                );
            }
        } else {
            ensure!(matches!(command.action, ViewerAction::Frame), "open the viewer first");
        }
        if lease.stream.take().is_some() {
            let _ = self.shared.cdp.call("Page.stopScreencast", json!({})).await;
        }
        lease.owner = Some((device, packet.public_key, seq, Instant::now()));
        self.touch();
        let cdp = &self.shared.cdp;
        let origin = self.owner_origin().await?;
        if !matches!(command.action, ViewerAction::Frame) {
            ensure!(
                !origin.is_empty() && origin == command.origin,
                "site changed; refresh before continuing"
            );
        }
        let check_focus = matches!(command.action, ViewerAction::Click { .. })
            || matches!(&command.action, ViewerAction::Key { key } if key == "Tab");
        match command.action {
            ViewerAction::Frame => {}
            ViewerAction::Return => {
                ensure!(!lease.direct, "not a handoff");
                let page = self.returnable_document().await?;
                self.shared.save().await?;
                ensure!(self.dialog().is_none() && page == self.returnable_document().await?, "page changed");
                self.shared.manual.store(false, std::sync::atomic::Ordering::Release);
                *state = None;
                return Ok(ViewerReply { ciphertext: String::new(), returned: true });
            }
            ViewerAction::Click { x, y } => {
                ensure!((0.0..=1.0).contains(&x) && (0.0..=1.0).contains(&y), "invalid point");
                let (w, h) = self.viewport().await?;
                for kind in ["mouseMoved", "mousePressed", "mouseReleased"] {
                    cdp.call(
                        "Input.dispatchMouseEvent",
                        json!({"type":kind,"x":x*w as f64,"y":y*h as f64,"button":"left","clickCount":1}),
                    )
                    .await?;
                }
            }
            ViewerAction::Scroll { dy } => {
                cdp.call(
                    "Input.dispatchMouseEvent",
                    json!({"type":"mouseWheel","x":100,"y":100,"deltaX":0,"deltaY":dy.clamp(-900.,900.)}),
                )
                .await?;
            }
            ViewerAction::Key { key } => self.key(&key).await?,
            ViewerAction::Text { text } => {
                ensure!(!text.is_empty() && text.len() <= 2048, "invalid text length");
                // Keep typed strings out of agent-visible page text, including echoes.
                self.mark_private().await?;
                self.secrets.lock().unwrap().push(text.clone());
                let focused=cdp.eval(r#"(() => {const el=document.activeElement; if(!el || !el.matches('input,textarea,[contenteditable=true]'))return false;el.setAttribute('data-unum-filled','');return true;})()"#).await?;
                ensure!(focused == true, "select a field first");
                cdp.call("Input.insertText", json!({"text":text})).await?;
            }
        }
        let (width, height) = self.viewport().await?;
        let shot = cdp
            .call(
                "Page.captureScreenshot",
                json!({"format":"jpeg","quality":72,"captureBeyondViewport":false}),
            )
            .await?;
        ensure!(origin == self.owner_origin().await?, "site changed; refresh before continuing");
        let jpeg = shot["data"].as_str().context("no frame")?.to_owned();
        let focus_input = check_focus && cdp.eval(r#"(() => {
            const el = document.activeElement;
            return !!el && (el.isContentEditable || el.matches(
                'textarea:enabled:not([readonly]), input:enabled:not([readonly]):is(:not([type]),[type=text],[type=email],[type=password],[type=search],[type=tel],[type=url],[type=number])'));
        })()"#).await? == true;
        let data = serde_json::to_vec(&ViewerFrame { seq, origin, jpeg, width, height, focus_input })?;
        let nonce = SalsaBox::generate_nonce(&mut OsRng);
        let cipher =
            channel.encrypt(&nonce, data.as_slice()).map_err(|_| anyhow!("could not protect frame"))?;
        Ok(ViewerReply { ciphertext: STANDARD.encode([nonce.as_slice(), &cipher].concat()), returned: false })
    }

    pub(super) async fn viewport(&self) -> Result<(u32, u32)> {
        let metrics = self.shared.cdp.call("Page.getLayoutMetrics", json!({})).await?;
        let v = &metrics["cssLayoutViewport"];
        Ok((
            v["clientWidth"].as_u64().context("no width")? as u32,
            v["clientHeight"].as_u64().context("no height")? as u32,
        ))
    }
}
