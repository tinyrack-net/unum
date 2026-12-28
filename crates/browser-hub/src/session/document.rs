//! Project Chromium's columnar snapshot, never page JavaScript or serialized markup.
use super::{ElementRegistry, Session};
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::collections::BTreeMap;

use reqwest::Url;

const STYLES: [&str; 5] =
    ["visibility", "opacity", "content-visibility", "-webkit-text-security", "-webkit-user-modify"];

impl Session {
    /// [parent, tag, text, shared ref, optional attributes] rows in DOM order.
    pub async fn document(&self) -> Result<Value> {
        let _busy = self.agent_lock().await?;
        let loader = self.frame_value("loaderId").await?;
        ensure!(
            !self.private_documents.lock().unwrap().contains(&loader),
            "document unavailable after private input"
        );
        let snapshot =
            self.shared.cdp.call("DOMSnapshot.captureSnapshot", json!({"computedStyles": STYLES})).await?;
        ensure!(self.frame_value("loaderId").await? == loader, "document changed during capture");
        let mut refs = self.refs.lock().unwrap();
        refs.document(loader);
        project(&snapshot, &mut refs, |s| self.mask(s))
    }
}

// Attributes are data, never markup. Keep structural metadata but no field state,
// event handlers, embedded documents, inline styles or opaque application state.
fn attributes(
    tag: &str,
    attrs: &Value,
    strings: &Value,
    base: Option<&Url>,
    mask: &impl Fn(&str) -> String,
) -> Value {
    let mut out = json!({});
    for pair in attrs.as_array().unwrap().as_chunks::<2>().0 {
        let key = string(strings, &pair[0]).unwrap().to_ascii_lowercase();
        let value = attribute_value(strings, &pair[1]).unwrap();
        match key.as_str() {
            "id" | "class" | "role" | "title" | "alt" | "lang" | "dir" | "for" | "name" | "type"
            | "placeholder" | "rel" | "target" | "disabled" | "required" | "readonly" | "multiple"
            | "colspan" | "rowspan" | "scope" | "datetime" | "aria-label" | "aria-labelledby"
            | "aria-describedby" | "aria-expanded" | "aria-disabled" | "aria-controls" | "data-testid"
            | "data-test" | "data-id" => out[&key] = json!(mask(value)),
            "href" | "src" if matches!(tag, "a" | "area" | "img" | "source" | "audio" | "video") => {
                let Ok(mut url) = Url::options().base_url(base).parse(value) else { continue };
                if !matches!(url.scheme(), "http" | "https") {
                    continue;
                }
                let _ = url.set_username("");
                let _ = url.set_password(None);
                url.set_fragment(None);
                // Drop credential-bearing parameters even when not issued by Vault.
                let pairs: Vec<_> = url
                    .query_pairs()
                    .filter(|(key, _)| {
                        let key = key.to_ascii_lowercase();
                        ![
                            "auth",
                            "code",
                            "token",
                            "key",
                            "pass",
                            "credential",
                            "session",
                            "secret",
                            "sig",
                            "ticket",
                            "jwt",
                            "csrf",
                            "nonce",
                            "state",
                        ]
                        .iter()
                        .any(|k| key.contains(k))
                    })
                    .map(|(k, v)| (k.into_owned(), v.into_owned()))
                    .collect();
                url.set_query(None);
                if !pairs.is_empty() {
                    url.query_pairs_mut().extend_pairs(pairs);
                }
                out[&key] = json!(mask(url.as_str()));
            }
            _ => {}
        }
    }
    out
}

fn public_attributes(attrs: &Value, strings: &Value) -> bool {
    let Some(attrs) = attrs.as_array() else { return false };
    attrs.len() % 2 == 0
        && attrs.as_chunks::<2>().0.iter().all(|pair| {
            let (Some(key), Some(value)) = (string(strings, &pair[0]), attribute_value(strings, &pair[1]))
            else {
                return false;
            };
            match key.to_ascii_lowercase().as_str() {
                "hidden" | "inert" | "contenteditable" | "data-unum-filled" | "data-unum-private"
                | "data-private" => false,
                "type" => !value.eq_ignore_ascii_case("hidden"),
                "aria-hidden" => !value.trim().eq_ignore_ascii_case("true"),
                "role" => !value.split_ascii_whitespace().any(|role| {
                    matches!(
                        role.to_ascii_lowercase().as_str(),
                        "textbox" | "searchbox" | "spinbutton" | "combobox" | "listbox"
                    )
                }),
                _ => true,
            }
        })
}

/// Chromium reports an empty value, as in `required` or a scoped-style marker,
/// as index -1.
fn attribute_value<'a>(strings: &'a Value, index: &Value) -> Option<&'a str> {
    if index == -1 { Some("") } else { string(strings, index) }
}

fn string<'a>(strings: &'a Value, index: &Value) -> Option<&'a str> {
    strings.get(usize::try_from(index.as_u64()?).ok()?)?.as_str()
}

/// Selected option labels by the node index of each native select. Selects
/// inside private regions, or for codes and payment cards, are left out.
pub(super) fn selections(snapshot: &Value) -> BTreeMap<usize, Vec<String>> {
    let strings = &snapshot["strings"];
    let nodes = &snapshot["documents"][0]["nodes"];
    let chosen: Vec<usize> = nodes["optionSelected"]["index"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|i| i.as_u64().map(|i| i as usize))
        .collect();
    let mut out: BTreeMap<usize, Vec<String>> = BTreeMap::new();
    if chosen.is_empty() {
        return out;
    }
    let private = |i: usize| {
        let Some(attrs) = nodes["attributes"][i].as_array() else { return false };
        attrs.as_chunks::<2>().0.iter().any(|pair| {
            let key = string(strings, &pair[0]).unwrap_or_default().to_ascii_lowercase();
            let value = string(strings, &pair[1]).unwrap_or_default().to_ascii_lowercase();
            matches!(key.as_str(), "data-unum-filled" | "data-unum-private" | "data-private")
                || (key == "autocomplete"
                    && value.split_ascii_whitespace().any(|v| v == "one-time-code" || v.starts_with("cc-")))
        })
    };
    #[derive(Clone, Copy, Default)]
    struct Inside {
        select: Option<usize>,
        option: Option<usize>,
        private: bool,
    }
    // Parents always precede their children.
    let count = nodes["parentIndex"].as_array().map_or(0, Vec::len);
    let mut inside: Vec<Inside> = Vec::with_capacity(count);
    let mut text: BTreeMap<usize, String> = BTreeMap::new();
    for i in 0..count {
        let parent = nodes["parentIndex"][i].as_u64().and_then(|p| inside.get(p as usize));
        let mut at = parent.copied().unwrap_or_default();
        if nodes["nodeType"][i] == 1 {
            at.private |= private(i);
            if string(strings, &nodes["nodeName"][i]) == Some("SELECT") {
                at.select = Some(i);
            }
            if chosen.binary_search(&i).is_ok() {
                at.option = Some(i);
            }
        } else if nodes["nodeType"][i] == 3
            && let Some(option) = at.option
        {
            text.entry(option)
                .or_default()
                .push_str(string(strings, &nodes["nodeValue"][i]).unwrap_or_default());
        }
        inside.push(at);
    }
    for i in chosen {
        let Some(&Inside { select: Some(select), private: false, .. }) = inside.get(i) else { continue };
        let label = nodes["attributes"][i].as_array().and_then(|attrs| {
            attrs
                .as_chunks::<2>()
                .0
                .iter()
                .find(|pair| string(strings, &pair[0]) == Some("label"))
                .and_then(|pair| string(strings, &pair[1]))
                .filter(|label| !label.is_empty())
        });
        let label = label.or(text.get(&i).map(String::as_str)).unwrap_or_default();
        out.entry(select).or_default().push(label.split_whitespace().collect::<Vec<_>>().join(" "));
    }
    out
}

fn project(snapshot: &Value, refs: &mut ElementRegistry, mask: impl Fn(&str) -> String) -> Result<Value> {
    let strings = &snapshot["strings"];
    let doc = &snapshot["documents"][0]; // All further documents are subframes.
    let nodes = &doc["nodes"];
    let layout = &doc["layout"];
    let parents = nodes["parentIndex"].as_array().context("missing document nodes")?;
    let base = string(strings, &doc["baseURL"]).and_then(|s| Url::parse(s).ok());
    let mut reference =
        |i: usize| refs.register(nodes["backendNodeId"][i].as_u64().context("missing backend node")?);
    let mut rendered = vec![None; parents.len()];
    for (j, index) in layout["nodeIndex"].as_array().context("missing layout")?.iter().enumerate() {
        let styles = &layout["styles"][j];
        let style = |k: usize| string(strings, &styles[k]);
        if style(0) == Some("visible")
            && style(1).and_then(|s| s.parse::<f64>().ok()).is_some_and(|v| v > 0.)
            && matches!(style(2), Some("visible" | "auto"))
            && style(3) == Some("none")
            && style(4) == Some("read-only")
            && let Some(slot) = index.as_u64().and_then(|i| rendered.get_mut(i as usize))
        {
            *slot = Some(j);
        }
    }
    for key in ["shadowRootType", "pseudoType"] {
        for index in nodes[key]["index"].as_array().context("missing node metadata")? {
            if let Some(slot) = index.as_u64().and_then(|i| rendered.get_mut(i as usize)) {
                *slot = None;
            }
        }
    }
    // Only accepted parents enter this map; excluded subtrees cannot reappear.
    let mut output = vec![None; parents.len()];
    let mut rows = vec![json!([-1, "html", null, null]), json!([0, "body", null, null])];
    let mut root = None;
    let selected = selections(snapshot);
    for (i, parent) in parents.iter().enumerate() {
        let Some(j) = rendered[i] else { continue };
        let Some(p) = parent.as_u64().map(|p| p as usize).filter(|p| *p < i) else { continue };
        let Some(name) = string(strings, &nodes["nodeName"][i]) else { continue };
        if !public_attributes(&nodes["attributes"][i], strings) {
            continue;
        }
        if nodes["nodeType"][i] == 1 && p == 0 && name == "HTML" {
            root = Some(i);
        } else if nodes["nodeType"][i] == 1 && Some(p) == root && name == "BODY" {
            output[i] = Some(1usize);
        }
        if root == Some(i) || output[i] == Some(1) {
            let index = usize::from(root != Some(i));
            rows[index][3] = json!(reference(i)?);
            let attrs = attributes(name, &nodes["attributes"][i], strings, base.as_ref(), &mask);
            if attrs != json!({}) {
                rows[index].as_array_mut().unwrap().push(attrs);
            }
            continue;
        }
        let Some(parent) = output[p] else { continue };
        if nodes["nodeType"][i] == 3 {
            let bounds = &layout["bounds"][j];
            if !(2..=3usize).all(|k| bounds[k].as_f64().is_some_and(|v| v > 0.)) {
                continue;
            }
            let Some(text) = string(strings, &layout["text"][j]) else { continue };
            if text.is_empty() {
                continue;
            }
            rows.push(json!([parent, "#text", mask(text), null]));
        } else if nodes["nodeType"][i] == 1 {
            let tag = name.to_ascii_lowercase();
            if matches!(
                tag.as_str(),
                "script"
                    | "style"
                    | "noscript"
                    | "template"
                    | "iframe"
                    | "frame"
                    | "object"
                    | "embed"
                    | "head"
                    | "base"
                    | "link"
                    | "meta"
                    | "svg"
                    | "math"
                    | "html"
                    | "body"
                    | "option"
                    | "output"
            ) || !tag.starts_with(|c: char| c.is_ascii_alphabetic())
                || !tag.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
            {
                continue;
            }
            let reference = reference(i)?;
            // Preserve controls for targeting but never copy editable/default values.
            if !matches!(tag.as_str(), "textarea" | "input" | "select") {
                output[i] = Some(rows.len());
            }
            let mut attrs = attributes(&tag, &nodes["attributes"][i], strings, base.as_ref(), &mask);
            // Not a page attribute: those are allowlisted above.
            if let Some(labels) = selected.get(&i) {
                let labels: Vec<_> = labels.iter().map(|label| mask(label)).collect();
                attrs["selected"] = match labels.as_slice() {
                    [one] => json!(one),
                    many => json!(json!(many).to_string()),
                };
            }
            let mut row = vec![json!(parent), json!(tag), Value::Null, json!(reference)];
            if attrs != json!({}) {
                row.push(attrs);
            }
            rows.push(Value::Array(row));
        }
    }
    Ok(Value::Array(rows))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::session::MASK;

    fn fixture() -> Value {
        json!({"strings":["HTML","BODY","A","#text","visible","1","none","read-only","href","private-url","hello"],
            "documents":[{"nodes":{
                "parentIndex":[-1,0,1,2,3],"nodeName":[-1,0,1,2,3],"nodeType":[9,1,1,1,3],
                "backendNodeId":[1,2,3,4,5],"attributes":[[],[],[],[8,9],[]],
                "shadowRootType":{"index":[]},"pseudoType":{"index":[]}},
                "layout":{"nodeIndex":[1,2,3,4],"styles":[[4,5,4,6,7],[4,5,4,6,7],[4,5,4,6,7],[4,5,4,6,7]],
                    "bounds":[[],[],[],[0,0,10,10]],"text":[-1,-1,-1,10]}}]})
    }

    #[test]
    fn shared_refs_and_rendered_text() -> Result<()> {
        let mut snapshot = fixture();
        let other = snapshot["documents"][0].clone();
        snapshot["documents"].as_array_mut().unwrap().push(other);
        let mut refs = ElementRegistry::default();
        refs.register(99)?;
        refs.register(4)?;
        assert_eq!(
            project(&snapshot, &mut refs, |s| s.replace("hello", "masked"))?,
            json!([
                [-1, "html", null, 3],
                [0, "body", null, 4],
                [1, "a", null, 2],
                [2, "#text", "masked", null]
            ])
        );
        snapshot["strings"][10] = json!("가".repeat(70000));
        let rows = project(&snapshot, &mut refs, str::to_owned)?;
        assert_eq!(rows[2][3], 2);
        refs.document("new".into());
        assert!(refs.by_ref.is_empty());
        assert_eq!(refs.register(4)?, 5);
        assert_eq!(rows[3][2].as_str().unwrap().len(), 210000);
        Ok(())
    }

    #[test]
    fn full_structure_and_controls() -> Result<()> {
        let mut s = fixture();
        s["strings"][2] = json!("TEXTAREA");
        s["strings"][8] = json!("value");
        let rows = project(&s, &mut ElementRegistry::default(), str::to_owned)?;
        assert_eq!(rows.as_array().unwrap().len(), 3);
        assert_eq!(rows[2], json!([1, "textarea", null, 3]));
        s["strings"][2] = json!("PRODUCT-CARD");
        s["strings"][8] = json!("class");
        let mut ids = ElementRegistry::default();
        for i in 10..185 {
            ids.register(i)?;
        }
        ids.register(4)?;
        let rows = project(&s, &mut ids, |v| v.replace("private-url", "masked"))?;
        assert_eq!(rows[2], json!([1,"product-card",null,176,{"class":"masked"}]));
        assert_eq!(rows[3][2], "hello");
        Ok(())
    }

    #[test]
    fn attribute_pairs_reject_incomplete_or_private_tails() {
        let strings = json!(["id", "item", "class", "card", "data-private"]);
        let attrs = json!([0, 1, 2, 3]);
        assert!(public_attributes(&attrs, &strings));
        assert_eq!(
            attributes("div", &attrs, &strings, None, &str::to_owned),
            json!({"id": "item", "class": "card"})
        );
        assert!(!public_attributes(&json!([0, 1, 2]), &strings));
        // Empty values are ordinary, but never hide a private marker.
        assert!(public_attributes(&json!([0, -1]), &strings));
        assert_eq!(attributes("div", &json!([0, -1]), &strings, None, &str::to_owned), json!({"id": ""}));
        assert!(!public_attributes(&json!([4, -1]), &strings));
        assert!(!public_attributes(&json!([0, 99]), &strings));
        assert!(!public_attributes(&json!([0, 1, 4, 3]), &strings));
    }

    #[test]
    fn only_native_selects_expose_a_selection() -> Result<()> {
        // html > body > select > option > "hello", selected.
        let mut s = fixture();
        s["strings"][2] = json!("SELECT");
        let strings = s["strings"].as_array_mut().unwrap();
        strings.extend([json!("OPTION"), json!("  Line\n two "), json!("autocomplete"), json!("cc-exp")]);
        let nodes = &mut s["documents"][0]["nodes"];
        nodes["parentIndex"] = json!([-1, 0, 1, 2, 3, 4]);
        nodes["nodeName"] = json!([-1, 0, 1, 2, 11, 3]);
        nodes["nodeType"] = json!([9, 1, 1, 1, 1, 3]);
        nodes["nodeValue"] = json!([-1, -1, -1, -1, -1, 12]);
        nodes["backendNodeId"] = json!([1, 2, 3, 4, 5, 6]);
        nodes["attributes"] = json!([[], [], [], [], [], []]);
        nodes["optionSelected"] = json!({"index": [4]});
        s["documents"][0]["layout"] = json!({"nodeIndex": [1, 2, 3], "bounds": [[], [], []], "text": [-1, -1, -1],
            "styles": [[4, 5, 4, 6, 7], [4, 5, 4, 6, 7], [4, 5, 4, 6, 7]]});
        assert_eq!(selections(&s), BTreeMap::from([(3, vec!["Line two".to_owned()])]));
        let rows = project(&s, &mut ElementRegistry::default(), |v| v.replace("two", "••••"))?;
        assert_eq!(rows[2], json!([1, "select", null, 3, {"selected": "Line ••••"}]));
        let mut private = s.clone();
        private["documents"][0]["nodes"]["attributes"][3] = json!([13, 14]);
        assert!(selections(&private).is_empty());
        for marker in ["data-unum-filled", "data-private"] {
            let mut private = s.clone();
            private["strings"][8] = json!(marker);
            // On an ancestor.
            private["documents"][0]["nodes"]["attributes"][2] = json!([8, -1]);
            assert!(selections(&private).is_empty());
        }
        s["strings"][2] = json!("DIV");
        assert!(selections(&s).is_empty());
        Ok(())
    }

    #[test]
    fn excludes_whole_subtrees() -> Result<()> {
        for tag in ["SCRIPT", "STYLE", "IFRAME", "TEMPLATE"] {
            let mut s = fixture();
            s["strings"][2] = json!(tag);
            assert_eq!(
                project(&s, &mut ElementRegistry::default(), str::to_owned)?.as_array().unwrap().len(),
                2
            );
        }
        for attr in ["hidden", "contenteditable", "data-unum-filled", "data-private", "aria-hidden", "role"] {
            let mut s = fixture();
            s["strings"][8] = json!(attr);
            s["strings"][9] = json!(if attr == "role" { "textbox" } else { "true" });
            assert_eq!(
                project(&s, &mut ElementRegistry::default(), str::to_owned)?.as_array().unwrap().len(),
                2
            );
        }
        let mut s = fixture();
        s["documents"][0]["nodes"]["shadowRootType"]["index"] = json!([3]);
        assert_eq!(project(&s, &mut ElementRegistry::default(), str::to_owned)?.as_array().unwrap().len(), 2);
        let mut s = fixture();
        s["documents"][0]["layout"]["styles"][2] = json!([]);
        assert_eq!(project(&s, &mut ElementRegistry::default(), str::to_owned)?.as_array().unwrap().len(), 2);
        Ok(())
    }

    #[tokio::test]
    #[ignore = "requires dedicated Chrome TEST_CDP"]
    async fn chromium_document() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let (_, vault) = vault::Vault::open(dir.path().into(), None, None).await?;
        let vault = vault.profile(uuid::Uuid::from_u128(1));
        let session = Session::open(std::sync::Arc::new(super::super::Services::new(
            std::env::var("TEST_CDP")?,
            vault,
        )))
        .await?;
        session.shared.cdp.eval(r#"
            document.body.innerHTML = `<a href='https://example.com/?page=2&token=private#private' id='item' class='entry'>hello secret</a>
                <form><input value='private'><textarea>private</textarea><input type=hidden value='private'></form><div contenteditable>private</div><p hidden>private</p>
                <p style='opacity:0'>private</p><p style='visibility:hidden'>private</p>
                <div></div><iframe srcdoc='private'></iframe>`;
            document.querySelector('div:not([contenteditable])').attachShadow({mode:'closed'})
                .innerHTML = '<p>private</p>';
            true
        "#).await?;
        let view = session.view(true).await?;
        let original = session.node(view.elements[0].r#ref).await?;
        session.secrets.lock().unwrap().push("secret".into());
        let rows = session.document().await?;
        assert_eq!(
            rows[2],
            json!([1, "a", null, view.elements[0].r#ref,{"href":"https://example.com/?page=2","id":"item","class":"entry"}])
        );
        assert_eq!(rows[4][1], "form");
        assert_eq!(rows[5][1], "input");
        assert_eq!(rows[3], json!([2, "#text", "hello ••••", null]));
        assert!(!rows.to_string().contains("private"));
        assert_eq!(session.node(view.elements[0].r#ref).await?, original);
        session
            .shared
            .cdp
            .eval("document.body.insertAdjacentHTML('beforeend','<div id=late>Pick</div>');true")
            .await?;
        let added = session.document().await?;
        let late = added.as_array().unwrap().iter().find(|row| row[4]["id"] == "late").unwrap()[3]
            .as_u64()
            .unwrap() as u32;
        session.shared.cdp.eval("document.getElementById('late').remove();true").await?;
        assert!(session.locate(late).await.is_err());
        session.shared.cdp.eval(r#"
          document.body.innerHTML = '<button>go</button>'.repeat(200) + '<div></div>'.repeat(4100) + '<p>' + 'x'.repeat(70000) + 'END</p>'; true
        "#).await?;
        let view = session.view(true).await?;
        assert_eq!(view.elements.len(), 200);
        let full = session.document().await?;
        let rows = full.as_array().unwrap();
        assert!(rows.len() > 4096);
        assert!(rows.iter().any(|r| r[3] == 200));
        assert!(rows.last().unwrap()[2].as_str().unwrap().ends_with("END"));
        session
            .shared
            .cdp
            .eval(
                r#"
            document.body.innerHTML = '<dialog open><p>hello secret</p><button>Confirm</button></dialog>';
            true
        "#,
            )
            .await?;
        let layer = session.blockers().await?.remove(0);
        assert_eq!(layer.message, format!("hello {MASK}"));
        assert!(layer.actions.is_empty());
        session.shared.cdp.eval("document.querySelector('p').textContent='abc '.repeat(150);true").await?;
        let layer = session.blockers().await?.remove(0);
        assert!(layer.actions.is_empty());
        assert!(layer.message.chars().count() <= 320);
        session.mark_private().await?;
        assert!(session.document().await.is_err());
        assert!(session.blockers().await.is_err());
        session.discard().await;
        Ok(())
    }
}
