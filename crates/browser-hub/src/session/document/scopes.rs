//! One bounded projection per snapshot. Scope descriptors contain no raw CDP ids,
//! source URLs or field values. Only already-approved origins can participate.
use super::super::operations::web_origin;
use super::*;
use std::collections::{HashMap, HashSet, VecDeque};

#[derive(Clone, Debug, PartialEq, Eq)]
pub(in crate::session) struct FrameBinding {
    id: String,
    loader: String,
    origin: String,
    parent: Option<String>,
    writable: bool,
}
fn frames(tree: &Value) -> HashMap<String, FrameBinding> {
    let mut result = HashMap::new();
    let mut queue = vec![(&tree["frameTree"], true)];
    let top = tree["frameTree"]["frame"]["securityOrigin"].as_str();
    while let Some((entry, ancestor)) = queue.pop() {
        let f = &entry["frame"];
        let (Some(id), Some(loader), Some(url), Some(origin)) =
            (f["id"].as_str(), f["loaderId"].as_str(), f["url"].as_str(), f["securityOrigin"].as_str())
        else {
            continue;
        };
        if loader.is_empty() || web_origin(url).ok().as_deref() != Some(origin) {
            continue;
        }
        let writable = ancestor && Some(origin) == top;
        result.insert(
            id.into(),
            FrameBinding {
                id: id.into(),
                loader: loader.into(),
                origin: origin.into(),
                parent: f["parentId"].as_str().map(str::to_owned),
                writable,
            },
        );
        for child in entry["childFrames"].as_array().into_iter().flatten() {
            queue.push((child, writable))
        }
    }
    result
}
impl Session {
    pub(in crate::session) fn scope_frame(&self, node: u64) -> Option<String> {
        self.refs.lock().unwrap().frames.get(&node).map(|b| b.id.clone())
    }
    pub(in crate::session) async fn validate_scope_frame(&self, b: &FrameBinding) -> Result<()> {
        ensure!(b.writable, "cross-origin frame is read-only");
        let tree = self.shared.cdp.call("Page.getFrameTree", json!({})).await?;
        ensure!(frames(&tree).get(&b.id) == Some(b), "stale frame; read the page again");
        Ok(())
    }
    pub async fn scoped_documents(
        &self,
        url: &str,
        allowed: impl Fn(&str) -> bool + Send + Sync,
    ) -> Result<Value> {
        let _guard = self.agent_lock().await?;
        tokio::time::timeout(std::time::Duration::from_secs(10), self.scope_snapshot(url, allowed))
            .await
            .context("scope snapshot timed out")?
    }
    async fn scope_snapshot(&self, url: &str, allowed: impl Fn(&str) -> bool + Send + Sync) -> Result<Value> {
        let cdp = &self.shared.cdp;
        let before = cdp.call("Page.getFrameTree", json!({})).await?;
        let tree = frames(&before);
        let top = tree
            .get(before["frameTree"]["frame"]["id"].as_str().unwrap_or_default())
            .context("unsupported root document")?;
        ensure!(
            top.origin == web_origin(url)? && !self.private_documents.lock().unwrap().contains(&top.loader),
            "document unavailable"
        );
        let mut snap = cdp.call("DOMSnapshot.captureSnapshot", json!({"computedStyles":STYLES})).await?;
        let mut result = vec![json!({"type":"document","hostRef":null,"parent":null,"readable":true})];
        let mut queue = VecDeque::from([(0usize, 0usize, top.clone())]);
        let mut visited = HashSet::new();
        while let Some((di, scope, binding)) = queue.pop_front() {
            ensure!(visited.insert(di), "invalid document cycle");
            snap["documents"].as_array_mut().context("missing snapshot")?.swap(0, di);
            let strings = &snap["strings"];
            let doc = &snap["documents"][0];
            let nodes = &doc["nodes"];
            ensure!(
                string(strings, &doc["frameId"]) == Some(&binding.id)
                    && string(strings, &doc["documentURL"]).and_then(|u| web_origin(u).ok()).as_ref()
                        == Some(&binding.origin),
                "frame changed during capture"
            );
            let mut layout = classify_for(&snap, true)?;
            let mut roots = HashMap::new();
            let mut inspected = HashSet::new();
            // The flat tree omits shadow roots. Confirm each potential host by
            // backend identity, including nested roots with the same mode.
            for (pos, index) in
                nodes["shadowRootType"]["index"].as_array().context("shadow metadata")?.iter().enumerate()
            {
                if string(strings, &nodes["shadowRootType"]["value"][pos]) != Some("open") {
                    continue;
                }
                let Some(i) = index.as_u64().map(|n| n as usize) else { continue };
                let Some(parent) = nodes["parentIndex"][i].as_u64().map(|n| n as usize) else { continue };
                if !inspected.insert(parent) {
                    continue;
                }
                let Some(id) = nodes["backendNodeId"][parent].as_u64() else { continue };
                let tag = string(strings, &nodes["nodeName"][parent]).unwrap_or_default();
                if !tag.contains('-')
                    && !matches!(
                        tag,
                        "ARTICLE"
                            | "ASIDE"
                            | "BLOCKQUOTE"
                            | "BODY"
                            | "DIV"
                            | "FOOTER"
                            | "H1"
                            | "H2"
                            | "H3"
                            | "H4"
                            | "H5"
                            | "H6"
                            | "HEADER"
                            | "MAIN"
                            | "NAV"
                            | "P"
                            | "SECTION"
                            | "SPAN"
                    )
                {
                    continue;
                }
                let info = cdp.call("DOM.describeNode", json!({"backendNodeId":id,"depth":0})).await?;
                let root = &info["node"]["shadowRoots"][0];
                if root["shadowRootType"] == "open"
                    && let Some(root_id) = root["backendNodeId"].as_u64()
                {
                    roots.insert(id, root_id);
                }
            }
            for (i, kind) in layout.iter_mut().enumerate() {
                if !matches!(kind, Layout::Candidate) {
                    continue;
                }
                if let Some(id) = nodes["backendNodeId"][i].as_u64() {
                    if di != 0 {
                        self.refs.lock().unwrap().frames.insert(id, binding.clone());
                    }
                    if self.inspect_node(id, PUBLIC_CONTENTS).await.is_ok_and(|v| v == true) {
                        *kind = Layout::Contents;
                    }
                }
            }
            let mut refs = self.refs.lock().unwrap();
            refs.document(top.loader.clone());
            let projected = project_rows(&snap, &layout, &mut refs, |s| self.mask(s), true)?;
            let rows = projected.as_array().context("invalid projection")?;
            let mut indexes = HashMap::new();
            for (i, id) in
                nodes["backendNodeId"].as_array().context("missing node identifiers")?.iter().enumerate()
            {
                if let Some(id) = id.as_u64() {
                    indexes.insert(id, i);
                }
            }
            let children = &nodes["contentDocumentIndex"];
            let child_map: HashMap<_, _> = children["index"]
                .as_array()
                .into_iter()
                .flatten()
                .zip(children["value"].as_array().into_iter().flatten())
                .filter_map(|(k, v)| Some((k.as_u64()? as usize, v.as_u64()? as usize)))
                .collect();
            let mut positions = vec![(scope, 0usize); rows.len()];
            let html = rows[0][3].as_u64().context("document root unavailable")?;
            result[scope]["id"] = json!(format!("d{html}"));
            result[scope]["rows"] = json!([]);
            for (i, r) in rows.iter().enumerate() {
                let (dest, parent) = if i == 0 {
                    (scope, 0)
                } else {
                    positions[r[0].as_u64().context("invalid row parent")? as usize]
                };
                let mut row = r.clone();
                if i > 0 {
                    row[0] = json!(parent);
                }
                let list = result[dest]["rows"].as_array_mut().unwrap();
                positions[i] = (dest, list.len());
                list.push(row);
                let Some(reference) = r[3].as_u64() else { continue };
                let node = refs.by_ref[&(reference as u32)];
                if di != 0 {
                    refs.frames.insert(node, binding.clone());
                }
                if let Some(root) = roots.get(&node) {
                    let root_ref = refs.register(*root)?;
                    positions[i] = (result.len(), 1);
                    result.push(json!({"type":"shadow","id":format!("s{html}-{reference}-{root_ref}"),"hostRef":reference,"parent":dest,"readable":true,"rows":[[-1,"html",null,null],[0,"body",null,null]]}));
                }
                if !matches!(r[1].as_str(), Some("iframe" | "frame")) {
                    continue;
                }
                let at = result.len();
                result.push(json!({"type":"frame","hostRef":reference,"id":format!("blocked-{reference}"),"parent":dest,"readable":false,"rows":[]}));
                let Some(&child) = child_map.get(&indexes[&node]) else { continue };
                if child == 0 || child == di {
                    continue;
                }
                let Some(frame_id) = string(strings, &snap["documents"][child]["frameId"]) else { continue };
                let Some(frame) = tree.get(frame_id) else { continue };
                if frame.parent.as_ref() != Some(&binding.id)
                    || self.private_documents.lock().unwrap().contains(&frame.loader)
                    || !allowed(&frame.origin)
                {
                    continue;
                }
                result[at]["readable"] = json!(true);
                queue.push_back((child, at, frame.clone()));
            }
            drop(refs);
            snap["documents"].as_array_mut().unwrap().swap(0, di);
        }
        let after = cdp.call("Page.getFrameTree", json!({})).await?;
        ensure!(frames(&after) == tree, "frame changed during capture");
        Ok(Value::Array(result))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn frame_identity_is_bound_to_loader_and_real_origin() {
        let mut tree = json!({"frameTree":{"frame":{"id":"root","securityOrigin":"https://a.test","url":"https://a.test/","loaderId":"l1"},"childFrames":[
          {"frame":{"id":"same","parentId":"root","securityOrigin":"https://a.test","url":"https://a.test/doc","loaderId":"l2"}},
          {"frame":{"id":"other","parentId":"root","securityOrigin":"https://b.test","url":"https://b.test/","loaderId":"l3"},"childFrames":[{"frame":{"id":"back","parentId":"other","securityOrigin":"https://a.test","url":"https://a.test/","loaderId":"l4"}}]},
          {"frame":{"id":"opaque","parentId":"root","securityOrigin":"://","url":"https://a.test/","loaderId":"l5"}},
          {"frame":{"id":"wrong","parentId":"root","securityOrigin":"https://b.test","url":"https://a.test/","loaderId":"l6"}}
        ]}});
        let initial = frames(&tree);
        assert!(initial["same"].writable);
        assert!(!initial["other"].writable && !initial["back"].writable);
        assert!(!initial.contains_key("opaque") && !initial.contains_key("wrong"));
        tree["frameTree"]["childFrames"][0]["frame"]["loaderId"] = json!("changed");
        assert_ne!(initial["same"], frames(&tree)["same"]);
    }
}
