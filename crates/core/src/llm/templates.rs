//! A single-pass allowlist. Values (especially model IDs) are never re-expanded.
use anyhow::{Result, ensure};
use reqwest::header::HeaderValue;
use uuid::Uuid;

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

    pub fn render(&self, mut source: &str, request: Uuid) -> Result<HeaderValue> {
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
                _ => anyhow::bail!("Unknown provider header variable"),
            }
            ensure!(result.len() <= 8192, "Provider header too long");
            source = rest;
        }
        result.push_str(source);
        ensure!(
            result.len() <= 8192 && result.bytes().all(|b| (32..127).contains(&b)),
            "Invalid provider header value"
        );
        Ok(HeaderValue::from_str(&result)?)
    }
}

pub(crate) fn validate_header_template(value: &str) -> bool {
    !value.trim().is_empty() && Context::new(Uuid::nil(), "model".into()).render(value, Uuid::nil()).is_ok()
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
            format!("a-{}b/$RUN_ID/$/{r}/{}/{}", c.session, c.run, c.message)
        );
        for bad in ["$PATH", "${MODEL_ID", "$MODEL_IDx", "\r\nfoo", "${}", "$"] {
            assert!(!validate_header_template(bad));
        }
        c.model = "id\r\nx-invalid: yes".into();
        assert!(c.render("$MODEL_ID", r).is_err());
    }
}
