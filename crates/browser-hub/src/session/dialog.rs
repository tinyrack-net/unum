//! Only identities cross the agent boundary. CDP owns the wire-ordered state;
//! this tab maps its monotonically increasing revision to an opaque capability.
use super::*;
use unum_proto::browser::BrowserDialog;

impl Session {
    pub fn dialog_revision(&self) -> u64 {
        self.shared.dialogs.read().revision
    }
    pub fn last_dialog(&self) -> Option<BrowserDialog> {
        self.dialog_identity(&self.shared.dialogs.read())
    }
    pub fn dialog(&self) -> Option<BrowserDialog> {
        let state = self.shared.dialogs.read();
        if !state.pending || self.disconnected() {
            return None;
        }
        self.dialog_identity(&state)
    }

    pub(super) fn dialog_identity(&self, state: &cdp::DialogState) -> Option<BrowserDialog> {
        if state.revision == 0 {
            return None;
        }
        let mut key = self.dialog_key.lock().unwrap();
        if key.0 != state.revision {
            *key = (state.revision, Uuid::new_v4());
        }
        Some(BrowserDialog { id: key.1, kind: state.kind.clone(), origin: state.origin.clone() })
    }

    pub(super) fn pending_url(&self) -> Option<String> {
        let state = self.shared.dialogs.read();
        state.pending.then(|| state.url.clone())
    }

    /// Includes an opening followed immediately by a close. Never retry an
    /// interrupted operation, even when a renderer has already resumed.
    pub(super) async fn interrupted(&self, revision: u64) {
        let mut changes = self.shared.dialogs.subscribe();
        let _ = changes.wait_for(|s| s.pending || s.revision != revision).await;
    }

    pub async fn answer_dialog(&self, id: Uuid, accept: bool) -> Result<PageView> {
        let _busy = self.agent_lock().await?;
        let revision = self.dialog_revision();
        let dialog = self.dialog().filter(|d| d.id == id).context("stale browser dialog")?;
        anyhow::ensure!(!accept || dialog.kind != "prompt", "prompt input requires private control");
        let (url, loader) = {
            let s = self.shared.dialogs.read();
            anyhow::ensure!(
                s.revision == revision
                    && s.pending
                    && s.main_frame
                    && !s.loader.is_empty()
                    && operations::web_origin(&s.url).ok().as_ref() == Some(&dialog.origin),
                "dialog document changed"
            );
            (s.url.clone(), s.loader.clone())
        };
        self.verification.lock().unwrap().take();
        // Do not revive the interrupted click's destination or POST grant.
        let _scope = self.scope([url.as_str()], None, false)?;
        self.shared.cdp.answer_dialog(revision, accept, None).await?;
        self.record_action("dialog");
        self.settle().await;
        anyhow::ensure!(self.dialog_revision() == revision, "another browser dialog opened");
        // Permission to answer is not permission to read a replacement
        // document, even if history or a redirect preserved the origin.
        let view = self.result().await?;
        let state = self.shared.dialogs.read();
        anyhow::ensure!(
            state.loader == loader && state.url == url && state.revision == revision,
            "page changed; access required"
        );
        Ok(view)
    }

    /// Caller holds busy and has authenticated the current control lease.
    pub(super) async fn owner_answer(
        &self,
        origin: &str,
        id: Uuid,
        accept: bool,
        text: Option<String>,
    ) -> Result<()> {
        let revision = self.dialog_revision();
        let Some(dialog) = self.dialog().filter(|d| d.id == id && d.origin == origin) else { return Ok(()) };
        let prompt = accept && dialog.kind == "prompt";
        if text.is_some() && !prompt || text.as_ref().is_some_and(|s| s.len() > 8192) {
            return Ok(());
        }
        let loader = {
            let s = self.shared.dialogs.read();
            if !s.pending
                || s.revision != revision
                || s.loader.is_empty()
                || origin_of(&s.url).as_deref() != Some(origin)
            {
                return Ok(());
            }
            s.loader.clone()
        };
        // Explicitly override rather than accepting a private page default.
        let input = prompt.then(|| text.unwrap_or_default());
        if let Some(value) = &input {
            self.protect_loader(loader);
            if !value.is_empty() {
                self.secrets.lock().unwrap().push(value.clone());
            }
        }
        let result = self.shared.cdp.answer_dialog(revision, accept, input.as_deref()).await;
        if self.dialog_revision() == revision && self.dialog().is_some() {
            result?;
        }
        Ok(())
    }
}
