//! DOM layers are observations, not grants. Resolution is still a normal
//! inspected click (including form revision, destination and scope checks).
use super::*;
use unum_proto::browser::{BlockerAction, BrowserBlocker};

#[derive(Debug)]
pub struct Obscured;
impl std::fmt::Display for Obscured {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("another element covers the target; no action dispatched")
    }
}
impl std::error::Error for Obscured {}

#[derive(serde::Deserialize)]
struct Layer {
    id: Uuid,
    kind: String,
    message: String,
    actions: Vec<String>,
    blocking: bool,
}

impl Target {
    pub(super) fn binding(&self) -> Value {
        json!({"tab":self.session,"loader":self.loader,"url":self.url,"generation":self.generation,"dialog":self.dialog_revision})
    }
}

impl Remote {
    // Resolve the exact isolated-world element, not a selector or label.
    async fn action_node(&self, index: usize) -> Result<u64> {
        let object = self
            .cdp
            .call(
                "Runtime.callFunctionOn",
                json!({
                    "objectId": self.id, "objectGroup": self.group,
                    "functionDeclaration":"function(i){return globalThis.__unumLayers.actions[i].deref()}",
                    "arguments":[{"value":index}]
                }),
            )
            .await?;
        let id = object["result"]["objectId"].as_str().context("action unavailable")?;
        self.cdp.call("DOM.describeNode", json!({"objectId":id})).await?["node"]["backendNodeId"]
            .as_u64()
            .context("action unavailable")
    }
}
impl Session {
    fn layer_text(&self, text: &str, limit: usize) -> String {
        let masked = self.mask(text);
        let clean: String = masked
            .chars()
            .filter(|c| {
                !matches!(*c,'\u{200b}'..='\u{200f}'|'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}')
                    && (!c.is_control() || c.is_whitespace())
            })
            .collect();
        self.mask(&clean.split_whitespace().collect::<Vec<_>>().join(" ")).chars().take(limit).collect()
    }
    /// Optional annotation of an already masked snapshot. Unlike explicit
    /// blocker inspection this must not make a private page unreadable.
    pub async fn snapshot_blockers(&self, page: &Target) -> Result<Vec<BrowserBlocker>> {
        let _busy = self.agent_lock().await?;
        anyhow::ensure!(self.inspect_page().await? == *page, "page changed");
        if self.private_documents.lock().unwrap().contains(&page.loader) {
            return Ok(Vec::new());
        }
        self.blockers_locked().await
    }
    pub async fn blockers(&self) -> Result<Vec<BrowserBlocker>> {
        let _busy = self.agent_lock().await?;
        self.blockers_locked().await
    }
    pub(in crate::session) async fn blockers_locked(&self) -> Result<Vec<BrowserBlocker>> {
        anyhow::ensure!(self.dialog().is_none(), "browser dialog pending");
        let page = self.inspect_page().await?;
        anyhow::ensure!(
            !self.private_documents.lock().unwrap().contains(&page.loader),
            "blockers unavailable after private input"
        );
        let remote = self.isolated(None).await?;
        let raw = remote
            .invoke(concat!(include_str!("../blockers.js"), "\nreturn layers.scan(args[0]);"), page.binding())
            .await?;
        let layers: Vec<Layer> = serde_json::from_value(raw).map_err(|_| anyhow!("blockers unavailable"))?;
        let mut result = Vec::new();
        for layer in layers {
            let mut actions = Vec::new();
            let message = self.layer_text(&layer.message, 320);
            let complete = |s: &str, limit| {
                self.layer_text(s, limit) == s.split_whitespace().collect::<Vec<_>>().join(" ")
            };
            let safe = complete(&layer.message, 320) && layer.actions.iter().all(|s| complete(s, 80));
            for (index, label) in layer.actions.iter().enumerate() {
                if !safe {
                    break;
                }
                let node = remote.action_node(index).await?;
                let mut refs = self.refs.lock().unwrap();
                refs.document(page.loader.clone());
                actions
                    .push(BlockerAction { r#ref: refs.register(node)?, label: self.layer_text(label, 80) });
            }
            result.push(BrowserBlocker {
                id: layer.id,
                kind: layer.kind,
                message,
                actions,
                blocking: layer.blocking,
            });
        }
        anyhow::ensure!(self.inspect_page().await? == page, "page changed during blocker inspection");
        Ok(result)
    }
    pub async fn blocker_target(&self, id: Uuid, reference: u32) -> Result<Target> {
        let _busy = self.agent_lock().await?;
        self.inspect_blocker(id, reference).await
    }
    pub(super) async fn inspect_blocker(&self, id: Uuid, reference: u32) -> Result<Target> {
        let layers = self.blockers_locked().await?;
        let action = layers
            .first()
            .filter(|b| b.id == id)
            .and_then(|b| b.actions.iter().find(|a| a.r#ref == reference))
            .context("stale blocker or action")?;
        let mut target = self.inspect(Some(reference)).await?;
        target.blocker = Some(id);
        target.description = action.label.clone();
        Ok(target)
    }
    // Read-only polling before the first dispatch. Never loop over an action,
    // including when Chromium returns no result (e.g. navigation or dialog).
    pub(super) async fn wait_loading(&self, target: &Target) -> Result<()> {
        let remote = self.isolated(target.node).await?;
        let deadline = Instant::now() + Duration::from_millis(1250);
        let probe = concat!(
            include_str!("../blockers.js"),
            r#"
            if (!this.isConnected || this.ownerDocument!==document || location.href!==args[0]) return false;
            const b=this.getBoundingClientRect();
            const hit=document.elementFromPoint(b.x+b.width/2,b.y+b.height/2);
            return !!hit && !this.contains(hit) && layers.transient(hit);
        "#
        );
        while Instant::now() < deadline && remote.invoke(probe, json!(target.url)).await? == true {
            tokio::select! { biased;
                _=self.wait_closed()=>bail!("browser closed"),
                _=self.interrupted(target.dialog_revision)=>bail!("browser dialog interrupted wait"),
                _=tokio::time::sleep(Duration::from_millis(100))=>{}
            }
        }
        Ok(())
    }
}
