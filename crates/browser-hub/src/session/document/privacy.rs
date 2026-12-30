//! One export boundary for both document representations. Do not import page
//! markup or field state. The session owns all secret masking and credentials.
use super::string;
use reqwest::Url;
use serde_json::{Value, json};

// Attributes are data, never markup. Keep structural metadata but no field state,
// event handlers, embedded documents, inline styles or opaque application state.
pub(super) fn attributes(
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

pub(super) fn public_attributes(attrs: &Value, strings: &Value) -> bool {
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
