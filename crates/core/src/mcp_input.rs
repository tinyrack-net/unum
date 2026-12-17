//! Requests an MCP server makes back to the client while it handles a call
//! (elicitation, sampling, roots), in both protocol eras.
//!
//! * Modern servers return an `InputRequiredResult`; the client answers every
//!   input request and retries the original call with `inputResponses` and
//!   the echoed `requestState`.
//! * Legacy servers send JSON-RPC requests on the call's SSE stream and wait
//!   for a POSTed response on the session. The client must answer them while
//!   the stream is still open, or the call hangs until a timeout.
//!
//! Elicitation is shown to the user as a request card. Sampling and roots are
//! declined: AGENT does not lend its model or files to services.

use agent_proto::client::{FormField, RequestKind};
use serde_json::{Map, Value, json};

use crate::chat::{Answer, Conversation};

/// How an input request is answered: the result object for the server.
pub async fn answer(conv: Option<&Conversation>, server: &str, method: &str, params: &Value) -> Value {
    match method {
        "elicitation/create" => elicit(conv, server, params).await,
        // Declining keeps the server working without AGENT's model or files.
        "sampling/createMessage" => json!({"action": "decline"}),
        "roots/list" => json!({"roots": []}),
        _ => json!({"action": "decline"}),
    }
}

/// An elicitation result for the server: accept with content, decline, or
/// cancel (the turn was stopped).
async fn elicit(conv: Option<&Conversation>, server: &str, params: &Value) -> Value {
    let Some(conv) = conv else {
        // No conversation (e.g. listing tools from Settings): nobody to ask.
        return json!({"action": "decline"});
    };
    let message =
        params.get("message").and_then(Value::as_str).unwrap_or("The service needs more information.");
    let mode = params.get("mode").and_then(Value::as_str).unwrap_or("form");
    if mode == "url" {
        let Some(url) = params.get("url").and_then(Value::as_str).filter(|u| safe_url(u)) else {
            return json!({"action": "decline"});
        };
        return match conv
            .ask(RequestKind::McpLink {
                server: server.to_string(),
                message: message.to_string(),
                url: url.to_string(),
            })
            .await
        {
            Some(Answer::Done) => json!({"action": "accept"}),
            Some(_) => json!({"action": "decline"}),
            None => json!({"action": "cancel"}),
        };
    }
    let fields = form_fields(params.get("requestedSchema").unwrap_or(&Value::Null));
    match conv
        .ask(RequestKind::McpForm { server: server.to_string(), message: message.to_string(), fields })
        .await
    {
        Some(Answer::Form(values)) => json!({"action": "accept", "content": values}),
        Some(_) => json!({"action": "decline"}),
        None => json!({"action": "cancel"}),
    }
}

/// Only http(s) links are shown to the user.
fn safe_url(url: &str) -> bool {
    reqwest::Url::parse(url).is_ok_and(|u| matches!(u.scheme(), "https" | "http"))
}

/// The flat form schema MCP elicitation allows, as card fields.
pub fn form_fields(schema: &Value) -> Vec<FormField> {
    let required: Vec<&str> = schema
        .get("required")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_str).collect())
        .unwrap_or_default();
    let empty = Map::new();
    let props = schema.get("properties").and_then(Value::as_object).unwrap_or(&empty);
    props
        .iter()
        .map(|(name, p)| {
            let s = |k: &str| p.get(k).and_then(Value::as_str).map(str::to_string);
            let choices = |v: &Value| -> Vec<(String, String)> {
                if let Some(e) = v.get("enum").and_then(Value::as_array) {
                    return e
                        .iter()
                        .filter_map(Value::as_str)
                        .map(|x| (x.to_string(), x.to_string()))
                        .collect();
                }
                v.get("oneOf")
                    .or_else(|| v.get("anyOf"))
                    .and_then(Value::as_array)
                    .map(|a| {
                        a.iter()
                            .filter_map(|o| {
                                let c = o.get("const")?.as_str()?.to_string();
                                let t = o.get("title").and_then(Value::as_str).unwrap_or(&c).to_string();
                                Some((c, t))
                            })
                            .collect()
                    })
                    .unwrap_or_default()
            };
            let ty = p.get("type").and_then(Value::as_str).unwrap_or("string");
            let (kind, options) = match ty {
                "array" => ("multi_choice", choices(p.get("items").unwrap_or(&Value::Null))),
                "boolean" => ("boolean", vec![]),
                "number" => ("number", vec![]),
                "integer" => ("integer", vec![]),
                _ => {
                    let o = choices(p);
                    if o.is_empty() { ("string", o) } else { ("choice", o) }
                }
            };
            FormField {
                name: name.clone(),
                label: s("title").unwrap_or_else(|| name.clone()),
                description: s("description"),
                kind: kind.to_string(),
                required: required.contains(&name.as_str()),
                options,
                default: p.get("default").cloned(),
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_elicitation_schema_kinds() {
        let schema = json!({
            "type": "object",
            "properties": {
                "name": {"type": "string", "title": "Name"},
                "age": {"type": "integer"},
                "ok": {"type": "boolean", "default": true},
                "color": {"type": "string", "enum": ["Red", "Blue"]},
                "hex": {"type": "string", "oneOf": [{"const": "#f00", "title": "Red"}]},
                "many": {"type": "array", "items": {"enum": ["a", "b"]}}
            },
            "required": ["name"]
        });
        let f = form_fields(&schema);
        let by = |n: &str| f.iter().find(|x| x.name == n).unwrap();
        assert_eq!(by("name").label, "Name");
        assert!(by("name").required);
        assert_eq!(by("age").kind, "integer");
        assert_eq!(by("ok").kind, "boolean");
        assert_eq!(by("color").kind, "choice");
        assert_eq!(by("hex").options, vec![("#f00".to_string(), "Red".to_string())]);
        assert_eq!(by("many").kind, "multi_choice");
    }

    #[test]
    fn link_urls_must_be_http() {
        assert!(safe_url("https://example.com/x"));
        assert!(!safe_url("javascript:alert(1)"));
        assert!(!safe_url("file:///etc/passwd"));
    }
}
