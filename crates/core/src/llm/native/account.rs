//! Account-specific wire details. Authentication stays in the Vault transport.
use super::*;
use crate::llm::{Discovered, detected, effort};
use reqwest::RequestBuilder;

impl LlmClient {
    fn codex_version(&self) -> &str {
        self.codex_version.as_deref().unwrap_or(crate::llm::CODEX_VERSION)
    }

    pub(super) fn account_headers(&self, req: RequestBuilder) -> RequestBuilder {
        match self.account.as_deref() {
            Some("codex") => req.header("originator", "unum").header("version", self.codex_version()),
            Some("claude") => req
                .header("anthropic-version", "2023-06-01")
                .header("anthropic-beta", "claude-code-20250219,oauth-2025-04-20")
                .header("x-app", "cli"),
            _ => req,
        }
    }

    pub(super) fn native_inference(&self, path: &str, body: &Value) -> Result<RequestBuilder> {
        let req = self.transport.inference_request(path, body)?;
        if self.account.is_none() {
            return Ok(req);
        }
        let req = self.account_headers(req).header("accept", "text/event-stream");
        Ok(if self.account.as_deref() == Some("codex") {
            req.header("session_id", self.transport.context.session.to_string())
        } else {
            req
        })
    }

    fn codex_catalog_request(&self) -> RequestBuilder {
        self.account_headers(self.transport.get("models")).query(&[("client_version", self.codex_version())])
    }

    pub(super) async fn codex_models(&self) -> Result<Vec<Discovered>, ListError> {
        catalog(&self.list_page(self.codex_catalog_request()).await?)
    }
}

fn catalog(data: &Value) -> Result<Vec<Discovered>, ListError> {
    let mut models = Vec::new();
    for item in data["models"].as_array().ok_or(ListError::Unsupported)? {
        if item["visibility"] == "hide" {
            continue;
        }
        let Some(id) = item["slug"].as_str().filter(|id| !id.trim().is_empty()) else { continue };
        let efforts = item["supported_reasoning_levels"].as_array().map(|levels| {
            levels
                .iter()
                .filter_map(|v| v["effort"].as_str())
                .filter(|s| effort::valid(s))
                .map(str::to_owned)
                .collect()
        });
        models.push(Discovered { id: id.to_owned(), window: detected(item), output: None, efforts });
    }
    models.sort_by(|a, b| a.id.cmp(&b.id));
    models.dedup_by(|a, b| a.id == b.id);
    Ok(models)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn account_requests_are_scoped_and_leave_auth_to_vault() {
        let mut c = LlmClient::new("https://example.test/v1".into(), None, "model".into());
        for (protocol, account, path) in [
            (Protocol::Responses, "codex", "responses"),
            (Protocol::Messages, "claude", "messages?beta=true"),
        ] {
            c.protocol = protocol;
            c.account = Some(account.into());
            c.codex_version = Some("1.2.3".into());
            let (route, body) =
                c.native_request(&[Message::system("rules"), Message::user("hi")], &[]).unwrap();
            assert_eq!(route, path);
            let req = c.native_inference(&route, &body).unwrap().build().unwrap();
            assert_eq!(req.headers()["accept"], "text/event-stream");
            assert!(!req.headers().contains_key("authorization"));
            assert!(!req.headers().contains_key("x-api-key"));
            assert_eq!(body["stream"], true);
            if account == "codex" {
                assert_eq!(req.headers()["version"], "1.2.3");
                assert_eq!(body["instructions"], "rules");
                assert_eq!(body["store"], false);
                assert_eq!(req.headers()["session_id"], c.transport.context.session.to_string());
                assert!(!req.headers().contains_key("anthropic-beta"));
            } else {
                assert!(!req.headers().contains_key("version"));
                assert_eq!(body["system"], "rules");
                assert!(!req.headers().contains_key("session_id"));
                let get = c.account_headers(c.transport.get("models")).build().unwrap();
                assert_eq!(get.headers()["anthropic-beta"], req.headers()["anthropic-beta"]);
                assert_eq!(get.headers()["anthropic-version"], "2023-06-01");
            }
            c.account = None;
            let (route, body) = c.native_request(&[Message::user("hi")], &[]).unwrap();
            assert!(!route.contains('?'));
            let req = c.native_inference(&route, &body).unwrap().build().unwrap();
            assert!(!req.headers().contains_key("originator"));
            assert!(!req.headers().contains_key("anthropic-beta"));
        }
    }

    #[test]
    fn codex_catalog_advertises_a_version_new_enough_for_6_3() {
        let mut c = LlmClient::new("https://example.test/codex".into(), None, "model".into());
        c.account = Some("codex".into());
        let request = c.codex_catalog_request().build().unwrap();
        let version = request.headers()["version"].to_str().unwrap();
        assert_eq!(request.url().path(), "/codex/models");
        assert_eq!(request.url().query().unwrap(), format!("client_version={version}"));
        // openai/codex rust-v0.180.0: models-manager/models.json, gpt-6.3-astra.
        let parts: Vec<u32> = version.split('.').map(|n| n.parse().unwrap()).collect();
        assert!(parts.as_slice() >= &[0, 177, 0][..]);
        assert_eq!(request.headers()["originator"], "unum");
        assert!(!request.headers().contains_key("authorization"));
    }

    #[test]
    fn codex_catalog_uses_chatgpt_slugs_and_efforts() {
        let models=catalog(&json!({"models":[{"slug":"hidden","visibility":"hide"},{"slug":"test","supported_in_api":false,"context_window":200000,"supported_reasoning_levels":[{"effort":"high"},{"effort":"bad value"}]},{"slug":"test"}]})).unwrap();
        assert_eq!(models.len(), 1);
        assert_eq!(models[0].id, "test");
        assert_eq!(models[0].window, Some(200000));
        assert_eq!(models[0].efforts.as_ref().unwrap(), &["high"]);
        assert!(catalog(&json!({"data":[]})).is_err());
    }
}
