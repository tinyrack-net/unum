//! Single-tab handoff. The same lock covers agent operations, frames, input and return.
use super::{Session, origin_of};
use agent_proto::browser::{Handoff, ViewerAction, ViewerCommand, ViewerFrame, ViewerPacket, ViewerReply};
use anyhow::{Context, Result, anyhow, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use crypto_box::{
    Nonce, PublicKey, SalsaBox, SecretKey,
    aead::{Aead, AeadCore, OsRng},
};
use serde_json::json;
use std::time::{Duration, Instant};
use uuid::Uuid;

pub(super) struct Lease {
    key: SecretKey,
    owner: Option<(Uuid, [u8; 32], u64, Instant)>,
    started: Instant,
}

impl Session {
    pub(super) async fn agent_lock(&self) -> Result<tokio::sync::MutexGuard<'_, ()>> {
        let lock = self.busy.lock().await;
        ensure!(self.viewer.lock().await.is_none(), "the user has browser control");
        self.touch();
        Ok(lock)
    }

    async fn viewer_origin(&self) -> Result<String> {
        let tree = self.shared.cdp.call("Page.getFrameTree", json!({})).await?;
        tree["frameTree"]["frame"]["url"].as_str().and_then(origin_of).context("open a website first")
    }

    pub async fn handoff(&self) -> Result<Handoff> {
        let _busy = self.agent_lock().await?;
        if self.is_preset() {
            self.check_handoff().await?;
        }
        let origin = self.viewer_origin().await?;
        self.verification.lock().unwrap().take();
        let key = SecretKey::generate(&mut OsRng);
        let public_key = *key.public_key().as_bytes();
        *self.viewer.lock().await = Some(Lease { key, owner: None, started: Instant::now() });
        Ok(Handoff { origin, public_key })
    }

    pub async fn viewer(&self, device: Uuid, packet: ViewerPacket) -> Result<ViewerReply> {
        let _busy = self.busy.lock().await;
        let mut state = self.viewer.lock().await;
        let lease = state.as_mut().context("no active handoff")?;
        ensure!(lease.started.elapsed() < Duration::from_secs(600), "handoff expired");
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
        lease.owner = Some((device, packet.public_key, seq, Instant::now()));
        self.touch();
        let cdp = &self.shared.cdp;
        let origin = self.viewer_origin().await?;
        if !matches!(command.action, ViewerAction::Frame) {
            ensure!(origin == command.origin, "site changed; refresh before continuing");
        }
        if self.is_preset() {
            self.check_handoff().await?;
            ensure!(
                !matches!(command.action, ViewerAction::Text { .. } | ViewerAction::Key { .. }),
                "Public preset: use pointer only, no credentials"
            );
        }
        let check_focus = !self.is_preset()
            && (matches!(command.action, ViewerAction::Click { .. })
                || matches!(&command.action, ViewerAction::Key { key } if key == "Tab"));
        match command.action {
            ViewerAction::Frame => {}
            ViewerAction::Return => {
                // Do not return a login form or an unfinished challenge to the agent.
                let safe=cdp.eval(r#"!Array.from(document.querySelectorAll('input[type=password],input[autocomplete=one-time-code],[data-agent-filled]')).some(e=>e.value && e.getClientRects().length)"#).await?;
                ensure!(safe == true, "finish signing in or clear private fields before returning control");
                self.shared.save().await?;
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
                self.secrets.lock().unwrap().push(text.clone());
                let focused=cdp.eval(r#"(() => {const el=document.activeElement; if(!el || !el.matches('input,textarea,[contenteditable=true]'))return false;el.setAttribute('data-agent-filled','');return true;})()"#).await?;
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
        ensure!(origin == self.viewer_origin().await?, "site changed; refresh before continuing");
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

    async fn viewport(&self) -> Result<(u32, u32)> {
        let metrics = self.shared.cdp.call("Page.getLayoutMetrics", json!({})).await?;
        let v = &metrics["cssLayoutViewport"];
        Ok((
            v["clientWidth"].as_u64().context("no width")? as u32,
            v["clientHeight"].as_u64().context("no height")? as u32,
        ))
    }
}
