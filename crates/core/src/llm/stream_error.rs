use super::retry::{Transient, retry_after};
use reqwest::StatusCode;
use serde_json::Value;

// Never log arbitrary provider strings: they can echo prompts, tokens or tool results.
fn known(field: &Value) -> Option<&str> {
    field.as_str().filter(|v| {
        matches!(
            *v,
            "server_error"
                | "internal_server_error"
                | "overloaded_error"
                | "service_unavailable"
                | "rate_limit_error"
                | "rate_limit_exceeded"
                | "context_length_exceeded"
                | "invalid_request_error"
                | "insufficient_quota"
                | "authentication_error"
                | "permission_error"
                | "api_error"
        )
    })
}

pub(super) fn fail<T>(error: &Value) -> anyhow::Result<T> {
    super::check_refusal(error)?;
    let code = known(&error["code"]);
    let kind = known(&error["type"]);
    // A specific code (including unknown or exhausted quota) takes precedence over a generic type.
    let reason = if error["code"].is_null() { kind } else { code };
    let status = match reason {
        Some("server_error" | "internal_server_error" | "api_error") => {
            Some(StatusCode::INTERNAL_SERVER_ERROR)
        }
        Some("overloaded_error" | "service_unavailable") => Some(StatusCode::SERVICE_UNAVAILABLE),
        Some("rate_limit_error" | "rate_limit_exceeded") => Some(StatusCode::TOO_MANY_REQUESTS),
        _ => None,
    };
    tracing::warn!(?code, ?kind, ?status, "LLM stream error");
    if let Some(status) = status {
        let hint = &error["retry_after"];
        let after =
            hint.as_u64().map(std::time::Duration::from_secs).or_else(|| hint.as_str().and_then(retry_after));
        return Err(Transient { status, after }.into());
    }
    anyhow::bail!("LLM stream returned an error")
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn quota_and_unknown_codes_override_retryable_type() {
        for code in ["insufficient_quota", "private"] {
            let e =
                fail::<()>(&json!({"type":"rate_limit_error","code":code,"message":"private"})).unwrap_err();
            assert!(!e.is::<Transient>());
            assert!(!format!("{e:#}").contains("private"));
        }
    }
}
