//! A single-pass allowlist. Values (especially model IDs) are never re-expanded.
use anyhow::{Result, ensure};
use uuid::Uuid;
use vault::ProviderPart;

pub(crate) fn slot(name: &str) -> bool {
    name.strip_prefix("um-secret-").is_some_and(digits)
}
// Before inline secrets existed a literal header could use a now-reserved
// name. Never silently discard it or convert it into a reference on edit.
pub(crate) fn legacy_slot(provider: &crate::store::Provider) -> bool {
    if !provider.header_names.iter().any(|name| slot(name)) {
        return false;
    }
    let fields: std::collections::BTreeSet<_> = provider
        .endpoint()
        .header_templates
        .values()
        .flat_map(|template| header_fields(template).unwrap_or_default())
        .collect();
    provider.header_names.iter().any(|name| slot(name) && !fields.contains(name))
}

fn digits(id: &str) -> bool {
    !id.is_empty() && id.bytes().all(|c| c.is_ascii_digit())
}

#[derive(Clone)]
pub(super) struct Context {
    pub session: Uuid,
    pub run: Uuid,
    pub message: Uuid,
    pub model: String,
}

impl Context {
    pub fn new(session: Uuid, model: String) -> Self {
        Self { session, run: Uuid::new_v4(), message: Uuid::new_v4(), model }
    }

    pub fn render(&self, mut source: &str, request: Uuid) -> Result<Vec<ProviderPart>> {
        let mut parts = Vec::new();
        let mut size = 0;
        let mut result = String::with_capacity(source.len());
        while let Some((prefix, tail)) = source.split_once('$') {
            result.push_str(prefix);
            if let Some(rest) = tail.strip_prefix('$') {
                result.push('$');
                source = rest;
                continue;
            }
            let (key, rest) = if let Some(braced) = tail.strip_prefix('{') {
                braced.split_once('}').ok_or_else(|| anyhow::anyhow!("Incomplete header variable"))?
            } else {
                tail.split_at(
                    tail.find(|c: char| !c.is_ascii_alphanumeric() && c != '_').unwrap_or(tail.len()),
                )
            };
            match key {
                "SESSION_ID" => result.push_str(&self.session.to_string()),
                "RUN_ID" => result.push_str(&self.run.to_string()),
                "MESSAGE_ID" => result.push_str(&self.message.to_string()),
                "REQUEST_ID" => result.push_str(&request.to_string()),
                "MODEL_ID" => result.push_str(&self.model),
                _ => {
                    let field = match key {
                        "API_KEY" => "token".to_owned(),
                        _ => {
                            let id = key
                                .strip_prefix("SECRET_")
                                .filter(|id| digits(id))
                                .ok_or_else(|| anyhow::anyhow!("Unknown provider header variable"))?;
                            format!("um-secret-{id}")
                        }
                    };
                    size += result.len() + 1;
                    if !result.is_empty() {
                        parts.push(ProviderPart::Literal(std::mem::take(&mut result)));
                    }
                    parts.push(ProviderPart::Field(field));
                }
            }
            ensure!(size + result.len() <= 8192, "Provider header too long");
            source = rest;
        }
        result.push_str(source);
        ensure!(size + result.len() <= 8192, "Invalid provider header value");
        parts.push(ProviderPart::Literal(result));
        ensure!(
            parts.iter().all(|part| match part {
                ProviderPart::Literal(s) => s.bytes().all(|b| (32..127).contains(&b)),
                ProviderPart::Field(_) => true,
            }),
            "Invalid provider header value"
        );
        Ok(parts)
    }
}

pub(crate) fn header_fields(value: &str) -> Result<Vec<String>> {
    ensure!(!value.trim().is_empty() && value.len() <= 8192, "Invalid provider header");
    Ok(Context::new(Uuid::nil(), "model".into())
        .render(value, Uuid::nil())?
        .into_iter()
        .filter_map(|part| match part {
            ProviderPart::Literal(_) => None,
            ProviderPart::Field(name) => Some(name),
        })
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn interpolation_is_bounded_and_not_recursive() {
        let mut c = Context::new(Uuid::new_v4(), "$RUN_ID".into());
        let r = Uuid::new_v4();
        assert_eq!(
            c.render("a-${SESSION_ID}b/$MODEL_ID/$$/$REQUEST_ID/$RUN_ID/$MESSAGE_ID", r).unwrap(),
            vec![ProviderPart::Literal(format!("a-{}b/$RUN_ID/$/{r}/{}/{}", c.session, c.run, c.message))]
        );
        for bad in ["$PATH", "${MODEL_ID", "$MODEL_IDx", "\r\nfoo", "${}", "$"] {
            assert!(header_fields(bad).is_err());
        }
        c.model = "id\r\nx-invalid: yes".into();
        assert!(c.render("$MODEL_ID", r).is_err());
    }
}
