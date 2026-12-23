//! Endpoint-bound transport shared by model discovery and inference.
use crate::{Vault, store::Provider};
use reqwest::{Client, RequestBuilder, header::HeaderMap, redirect::Policy};
use std::time::Duration;
use unum_proto::vault::ProxyRequest;

#[derive(Clone)]
pub(super) struct Transport {
    http: Client,
    inference: Client,
    base_url: String,
    headers: HeaderMap,
    bearer: Option<String>,
    key_header: Option<String>,
    pub(super) context: super::templates::Context,
    templates: std::collections::BTreeMap<String, String>,
    extra: serde_json::Map<String, serde_json::Value>,
    proxy: Option<(Vault, uuid::Uuid, std::collections::BTreeMap<String, String>)>,
}

impl Transport {
    pub(super) fn bifrost(base_url: String, key: Option<String>) -> Self {
        // Opt out of Bifrost MCP: Unum owns its tool set.
        let mut headers = HeaderMap::new();
        headers.insert("x-bf-mcp-include-clients", "".parse().unwrap());
        headers.insert("x-bf-mcp-include-tools", "".parse().unwrap());
        Self::new(base_url, headers, key)
    }

    fn new(base_url: String, headers: HeaderMap, bearer: Option<String>) -> Self {
        // Arbitrary provider headers may carry credentials. Never replay them on a redirect.
        let http = Client::builder()
            .timeout(Duration::from_secs(300))
            .redirect(Policy::none())
            .build()
            .expect("http client");
        Self {
            http,
            inference: vault::llm_stream_client().expect("LLM streaming client"),
            base_url: base_url.trim().trim_end_matches('/').to_owned(),
            headers,
            proxy: None,
            key_header: None,
            context: super::templates::Context::new(uuid::Uuid::new_v4(), String::new()),
            templates: Default::default(),
            extra: Default::default(),
            bearer: bearer.filter(|v| !v.is_empty()),
        }
    }

    pub(super) fn provider(p: &Provider, vault: &Vault, session: uuid::Uuid) -> Self {
        let mut t = if p.preset == "bifrost" {
            Self::bifrost(p.base_url.clone(), None)
        } else {
            Self::new(p.base_url.clone(), HeaderMap::new(), None)
        };
        t.key_header = (p.auth == "header").then(|| p.auth_header.clone());
        t.templates.clone_from(&p.header_templates);
        t.context = super::templates::Context::new(session, p.model.clone());
        t.extra.clone_from(&p.extra_body);
        if let Some(id) = p.credential {
            let mut templates = std::collections::BTreeMap::new();
            if p.bearer {
                match t.key_header.as_deref() {
                    Some(name) => templates.insert(name.into(), "{token}".into()),
                    None => templates.insert("authorization".into(), "Bearer {token}".into()),
                };
            }
            for name in &p.header_names {
                templates.insert(name.clone(), format!("{{{name}}}"));
            }
            t.proxy = Some((vault.clone(), id, templates));
        }
        t
    }

    // Unsaved setup credentials exist only for this request. No temporary Vault records.
    pub(super) fn preview(mut self, secret: Option<unum_proto::vault::PutSecret>) -> anyhow::Result<Self> {
        if let Some(secret) = secret {
            for (name, value) in secret.fields {
                if name == "token" && self.key_header.is_none() {
                    self.bearer = Some(value);
                } else {
                    let name = if name == "token" {
                        self.key_header.clone().expect("header authentication")
                    } else {
                        name
                    };
                    let mut header = reqwest::header::HeaderValue::from_str(&value)?;
                    header.set_sensitive(true);
                    self.headers.insert(reqwest::header::HeaderName::try_from(name)?, header);
                }
            }
        }
        Ok(self)
    }

    pub(super) async fn send(&self, builder: RequestBuilder) -> anyhow::Result<reqwest::Response> {
        self.dispatch(builder, false).await
    }

    pub(super) async fn send_stream(&self, builder: RequestBuilder) -> anyhow::Result<reqwest::Response> {
        self.dispatch(builder, true).await
    }

    async fn dispatch(&self, builder: RequestBuilder, inference: bool) -> anyhow::Result<reqwest::Response> {
        let mut req = builder.build()?;
        let request = uuid::Uuid::new_v4();
        for (name, template) in &self.templates {
            let value = self.context.render(template, request)?;
            req.headers_mut().insert(reqwest::header::HeaderName::try_from(name.as_str())?, value);
        }
        let Some((vault, id, templates)) = &self.proxy else {
            let client = if inference { &self.inference } else { &self.http };
            return Ok(client.execute(req).await?);
        };
        let headers = req
            .headers()
            .iter()
            .map(|(k, v)| Ok((k.to_string(), v.to_str()?.to_owned())))
            .collect::<anyhow::Result<_>>()?;
        let body = req
            .body()
            .map(|b| -> anyhow::Result<_> {
                let bytes = b.as_bytes().ok_or_else(|| anyhow::anyhow!("expected buffered LLM request"))?;
                Ok(std::str::from_utf8(bytes)?.to_owned())
            })
            .transpose()?;
        let request = ProxyRequest {
            secret: *id,
            method: req.method().to_string(),
            url: req.url().to_string(),
            headers,
            secret_headers: templates.clone(),
            body,
        };
        let (head, rest) = if inference {
            vault.proxy_llm_stream(&request).await?
        } else {
            vault.proxy_stream(&request).await?
        };
        // Only forward content type and retry timing, never cookies or authentication headers.
        let mut response = axum::http::Response::builder().status(head.status);
        if let Some(mime) = head.headers.get("content-type") {
            response = response.header("content-type", mime);
        }
        if let Some(wait) = head.headers.get("retry-after") {
            response = response.header(reqwest::header::RETRY_AFTER, wait);
        }
        let stream = rest.bytes_stream();
        Ok(response.body(reqwest::Body::wrap_stream(stream))?.into())
    }

    fn request(&self, method: reqwest::Method, path: &str) -> RequestBuilder {
        let req =
            self.http.request(method, format!("{}/{path}", self.base_url)).headers(self.headers.clone());
        match &self.bearer {
            Some(key) => req.bearer_auth(key),
            None => req,
        }
    }

    pub(super) fn get(&self, path: &str) -> RequestBuilder {
        self.request(reqwest::Method::GET, path)
    }

    pub(super) fn inference_request(
        &self,
        path: &str,
        body: &impl serde::Serialize,
    ) -> anyhow::Result<RequestBuilder> {
        let builder = self.post(path);
        if self.extra.is_empty() {
            return Ok(builder.json(body));
        }
        let mut payload = serde_json::to_value(body)?;
        let object = payload.as_object_mut().ok_or_else(|| anyhow::anyhow!("Expected inference object"))?;
        for (key, value) in &self.extra {
            object.entry(key.clone()).or_insert_with(|| value.clone());
        }
        Ok(builder.json(&payload))
    }

    pub(super) fn post(&self, path: &str) -> RequestBuilder {
        self.request(reqwest::Method::POST, path)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bifrost_requests_share_auth_and_tool_policy() {
        let t = Transport::bifrost("https://example.test/v1/".into(), Some("test".into()));
        for req in [t.get("models"), t.post("chat/completions")] {
            let req = req.build().unwrap();
            assert!(req.url().path().starts_with("/v1/"));
            assert_eq!(req.headers()["authorization"], "Bearer test");
            assert_eq!(req.headers()["x-bf-mcp-include-clients"], "");
            assert_eq!(req.headers()["x-bf-mcp-include-tools"], "");
        }
    }

    #[test]
    fn provider_headers_are_scoped_to_one_connection() {
        let mut headers = HeaderMap::new();
        headers.insert("x-client", "unum".parse().unwrap());
        let t = Transport::new("https://example.test/api".into(), headers, None);
        for req in [t.get("models"), t.post("chat/completions")] {
            let req = req.build().unwrap();
            assert_eq!(req.headers()["x-client"], "unum");
            assert!(!req.headers().contains_key("authorization"));
            assert!(!req.headers().contains_key("x-bf-mcp-include-tools"));
        }
        let other = Transport::bifrost("https://other.test".into(), Some(String::new()));
        let req = other.get("models").build().unwrap();
        assert!(!req.headers().contains_key("x-client"));
        assert!(!req.headers().contains_key("authorization"));
    }
}

#[cfg(test)]
mod deadlines;
#[cfg(test)]
mod headers;
