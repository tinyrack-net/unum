//! Thinking levels a model accepts, in the provider's own vocabulary.
use serde_json::Value;

/// Levels are sent as is, so only bound their shape.
pub fn valid(level: &str) -> bool {
    (1..=32).contains(&level.len())
        && level.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b"-_".contains(&b))
}

fn list(value: &Value) -> Option<Vec<String>> {
    let levels = value.as_array()?;
    Some(levels.iter().filter_map(Value::as_str).filter(|v| valid(v)).map(str::to_owned).collect())
}

/// Levels in a model list entry. None when the entry does not mention them.
pub fn reported(item: &Value) -> Option<Vec<String>> {
    // Anthropic: capabilities.effort.{low,...}.supported
    if let Some(effort) = item["capabilities"]["effort"].as_object() {
        if effort.get("supported") == Some(&Value::Bool(false)) {
            return Some(vec![]);
        }
        let levels: Vec<_> = ["low", "medium", "high", "xhigh", "max"]
            .into_iter()
            .filter(|l| effort.get(*l).is_some_and(|v| v["supported"] == true))
            .map(str::to_owned)
            .collect();
        return (!levels.is_empty()).then_some(levels);
    }
    // Gateways: reasoning.supported_efforts
    list(&item["reasoning"]["supported_efforts"]).filter(|v| !v.is_empty())
}

const LOW_HIGH: &[&str] = &["low", "medium", "high"];
const TO_XHIGH: &[&str] = &["low", "medium", "high", "xhigh"];
const TO_MAX: &[&str] = &["low", "medium", "high", "xhigh", "max"];
const NONE_HIGH: &[&str] = &["none", "low", "medium", "high"];
const NONE_XHIGH: &[&str] = &["none", "low", "medium", "high", "xhigh"];
const NONE_MAX: &[&str] = &["none", "low", "medium", "high", "xhigh", "max"];
const MINIMAL: &[&str] = &["minimal", "low", "medium", "high"];

/// Published levels by family, matched on the last path segment. The first
/// matching prefix wins, so list specific models before their family. Models
/// that only take a token budget count as having no levels.
pub fn known(model: &str) -> Option<&'static [&'static str]> {
    let id = model.rsplit('/').next().unwrap_or(model).to_ascii_lowercase();
    if id.starts_with("gpt-5") && id.contains("-pro") {
        return Some(&["medium", "high", "xhigh"]);
    }
    if id.starts_with("gpt-") && id.contains("chat") {
        return None;
    }
    const FAMILIES: &[(&str, &[&str])] = &[
        ("claude-opus-4-5", LOW_HIGH),
        ("claude-opus-4-6", &["low", "medium", "high", "max"]),
        ("claude-sonnet-4-6", &["low", "medium", "high", "max"]),
        ("claude-opus-4-7", TO_MAX),
        ("claude-opus-4-8", TO_MAX),
        ("claude-opus-5", TO_MAX),
        ("claude-sonnet-5", TO_MAX),
        ("claude-haiku-5", TO_MAX),
        ("claude-fable-5", TO_MAX),
        ("claude-3", &[]),
        ("claude-haiku-4", &[]),
        ("claude-sonnet-4", &[]),
        ("claude-opus-4", &[]),
        ("gpt-4", &[]),
        ("gpt-5.1", NONE_HIGH),
        ("gpt-5.2", NONE_XHIGH),
        ("gpt-5.3", NONE_XHIGH),
        ("gpt-5.4", NONE_XHIGH),
        ("gpt-5.5", NONE_XHIGH),
        ("gpt-5.6", NONE_MAX),
        ("gpt-6-luna", NONE_MAX),
        ("gpt-6-sol", NONE_MAX),
        ("gpt-6-astra", TO_MAX),
        ("gpt-6.1-terra", NONE_MAX),
        ("gpt-6.1-sol", TO_MAX),
        ("gpt-6.2-", TO_MAX),
        ("gpt-6.3-", TO_MAX),
        ("gemini-2", &[]),
        ("gemini-3-flash", MINIMAL),
        ("gemini-3.1-flash-lite-image", &["minimal", "high"]),
        ("gemini-3.1-flash-lite", MINIMAL),
        ("gemini-3.1-pro", LOW_HIGH),
        ("gemini-3.5-flash", MINIMAL),
        ("gemini-3.6-flash", MINIMAL),
        ("gemini-3.7-flash", LOW_HIGH),
        ("gemini-3.8-flash", LOW_HIGH),
        ("gemini-4-argon", LOW_HIGH),
        ("gemini-4-carbon", LOW_HIGH),
        ("gemini-4-hydrogen", TO_XHIGH),
        ("gemini-4-neon", TO_XHIGH),
        ("deepseek-v4", &["low", "high", "max"]),
        ("grok-4.3", NONE_XHIGH),
        ("grok-4.5", TO_XHIGH),
        ("grok-4.6", TO_XHIGH),
        ("grok-4.7", TO_XHIGH),
    ];
    FAMILIES.iter().find(|(prefix, _)| id.starts_with(prefix)).map(|(_, levels)| *levels)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn known_families() {
        assert_eq!(known("cliproxyapi/claude-opus-5-5"), Some(TO_MAX));
        assert_eq!(known("claude-opus-4-5-20251101"), Some(LOW_HIGH));
        assert_eq!(known("claude-haiku-4-5"), Some(&[][..]));
        assert_eq!(known("gpt-5.5-pro"), Some(&["medium", "high", "xhigh"][..]));
        assert_eq!(known("openai/gpt-6.2-sol"), Some(TO_MAX));
        assert_eq!(known("mock-model"), None);
    }

    #[test]
    fn reported_levels() {
        let item = json!({"capabilities":{"effort":{"supported":true,"low":{"supported":true},"max":{"supported":false}}}});
        assert_eq!(reported(&item), Some(vec!["low".to_owned()]));
        assert_eq!(reported(&json!({"capabilities":{"effort":{"supported":false}}})), Some(vec![]));
        let item = json!({"reasoning":{"supported_efforts":["high","low","not valid"]}});
        assert_eq!(reported(&item), Some(vec!["high".to_owned(), "low".to_owned()]));
        assert_eq!(reported(&json!({"id":"x"})), None);
        assert!(!valid("") && !valid("High") && !valid("a b") && valid("xhigh"));
    }

    #[tokio::test]
    async fn reported_levels_win_and_survive_a_restart() -> anyhow::Result<()> {
        let dir = tempfile::tempdir()?;
        let url = unum_test_db::for_path(&dir.path().join("core.db")).await?;
        let c = super::super::catalog::Catalog::load(crate::db::Db::connect(&url).await?).await?;
        assert_eq!(c.efforts("k", "claude-opus-4-5").unwrap().len(), 3);
        c.record_efforts([("k".to_owned(), Some(vec!["low".to_owned()])), ("none".to_owned(), Some(vec![]))])
            .await?;
        c.record_efforts([("k".to_owned(), None)]).await?;
        let c = super::super::catalog::Catalog::load(crate::db::Db::connect(&url).await?).await?;
        assert_eq!(c.efforts("k", "claude-opus-4-5"), Some(vec!["low".to_owned()]));
        assert_eq!(c.efforts("none", "claude-opus-4-5"), Some(vec![]));
        assert_eq!(c.efforts("other", "mystery"), None);
        Ok(())
    }
}
