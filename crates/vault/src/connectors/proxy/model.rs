use super::*;
use crate::store::Opened;
use futures::StreamExt;
use reqwest::header::HeaderValue;
use zeroize::Zeroizing;

/// Trusted in-process API only. A literal (including a model ID) is never
/// interpreted as syntax by Vault, even if it contains `{token}`.
#[derive(Debug, Clone, PartialEq)]
pub enum ProviderPart {
    Literal(String),
    Field(String),
}

pub(super) struct Headers {
    pub parts: BTreeMap<String, Vec<ProviderPart>>,
    echoes: BTreeMap<String, Echo>,
}

fn invalid() -> ApiError {
    ApiError(StatusCode::BAD_REQUEST, "invalid provider credentials".into())
}

impl Headers {
    pub async fn send(
        &mut self,
        app: &App,
        http: &reqwest::Client,
        req: ProxyRequest,
        secret: &Opened,
    ) -> Result<reqwest::Response, ApiError> {
        if secret.kind != SecretKind::ApiToken || self.parts.is_empty() {
            return Err(invalid());
        }
        // The existing automatic and static headers are built by core, never
        // from template text. Admit only the exact bindings generated there.
        for (name, binding) in req.secret_headers {
            let parts = match binding.as_str() {
                "Bearer {token}" if name == "authorization" => {
                    vec![ProviderPart::Literal("Bearer ".into()), ProviderPart::Field("token".into())]
                }
                "{token}" => vec![ProviderPart::Field("token".into())],
                _ if binding == format!("{{{name}}}") => vec![ProviderPart::Field(name.clone())],
                _ => return Err(invalid()),
            };
            if self.parts.insert(name, parts).is_some() {
                return Err(invalid());
            }
        }
        let mut builder = http.request(req.method.parse().map_err(|_| invalid())?, &req.url);
        for (key, value) in req.headers {
            builder = builder.header(key, value);
        }
        if let Some(body) = req.body {
            builder = builder.body(body);
        }
        let mut request = builder.build().map_err(|_| invalid())?;
        for (name, parts) in &self.parts {
            let name = reqwest::header::HeaderName::try_from(name.as_str()).map_err(|_| invalid())?;
            let mut value = Zeroizing::new(String::new());
            for part in parts {
                let text = match part {
                    ProviderPart::Literal(s) => s,
                    ProviderPart::Field(field) => {
                        let raw = secret
                            .fields
                            .get(field)
                            .filter(|v| !v.trim().is_empty() && v.len() <= 8192)
                            .ok_or_else(invalid)?;
                        self.echoes.entry(field.clone()).or_insert_with(|| Echo::new(raw));
                        raw
                    }
                };
                if text.len() + value.len() > 8192 {
                    return Err(invalid());
                }
                value.push_str(text);
            }
            let mut header = HeaderValue::from_str(&value).map_err(|_| invalid())?;
            header.set_sensitive(true);
            request.headers_mut().insert(name, header);
        }
        app.store.record_use(req.secret, "proxy", &req.url).await?;
        http.execute(request)
            .await
            .map_err(|_| ApiError(StatusCode::BAD_GATEWAY, "provider request failed".into()))
    }
}

impl super::ProxyClient<'_> {
    /// Copy only the named fields of this account's existing provider into a
    /// new sealed draft. Never mutate the saved credential during a check.
    pub async fn derive_connection_draft(
        &self,
        id: Uuid,
        mut changes: PutSecret,
        endpoint: &str,
        keep: &[String],
    ) -> Result<Uuid, ApiError> {
        let old = self.0.store.open(id).await?.ok_or_else(not_found)?;
        if old.kind != SecretKind::ApiToken
            || changes.kind != old.kind
            || origin_of(endpoint).as_deref() != Some(&old.registration)
        {
            return Err(invalid());
        }
        for key in keep {
            changes.fields.insert(key.clone(), old.fields.get(key).ok_or_else(invalid)?.clone());
        }
        self.create_connection_draft(&changes, endpoint).await
    }

    pub async fn provider_response(
        &self,
        req: ProxyRequest,
        parts: BTreeMap<String, Vec<ProviderPart>>,
        inference: bool,
    ) -> Result<reqwest::Response, ApiError> {
        let http = if inference { &self.0.llm } else { &self.0.http };
        let mut headers = Headers { parts, echoes: Default::default() };
        let resp = proxied(false, self.0, http, req, Some(&mut headers)).await?;
        let mut response = axum::http::Response::builder().status(resp.status());
        for name in ["content-type", "retry-after"] {
            if let Some(value) = resp.headers().get(name)
                && !headers
                    .echoes
                    .values()
                    .any(|e| value.as_bytes().windows(e.bytes.len()).any(|s| s == e.bytes.as_slice()))
            {
                response = response.header(name, value);
            }
        }
        // Reject literal credential echoes before even a prefix reaches core,
        // including upstream errors, SSE and split HTTP chunks.
        let state = (resp.bytes_stream().fuse(), headers.echoes, Vec::<u8>::new());
        let stream = futures::stream::try_unfold(state, |(mut input, mut echoes, mut pending)| async move {
            loop {
                let Some(chunk) = input.next().await else {
                    return Ok::<_, std::io::Error>(
                        (!pending.is_empty()).then(|| (pending, (input, echoes, Vec::new()))),
                    );
                };
                let chunk = chunk.map_err(std::io::Error::other)?;
                for &byte in &chunk {
                    if echoes.values_mut().any(|e| e.matches(byte)) {
                        return Err(std::io::Error::other("invalid provider response"));
                    }
                }
                pending.extend_from_slice(&chunk);
                let hold = echoes.values().map(|e| e.prefix).max().unwrap_or_default();
                if pending.len() > hold {
                    let tail = pending.split_off(pending.len() - hold);
                    return Ok(Some((pending, (input, echoes, tail))));
                }
            }
        });
        Ok(response.body(reqwest::Body::wrap_stream(stream)).map_err(|_| invalid())?.into())
    }
}

// Streaming prefix matcher. Hold only a possible match, never an entire SSE event.
struct Echo {
    bytes: Zeroizing<Vec<u8>>,
    fallback: Vec<usize>,
    prefix: usize,
}
impl Echo {
    fn new(raw: &str) -> Self {
        let mut e =
            Self { bytes: Zeroizing::new(raw.as_bytes().to_vec()), fallback: vec![0; raw.len()], prefix: 0 };
        for i in 1..raw.len() {
            e.matches(e.bytes[i]);
            e.fallback[i] = e.prefix;
        }
        e.prefix = 0;
        e
    }
    fn matches(&mut self, byte: u8) -> bool {
        while self.prefix > 0 && self.bytes[self.prefix] != byte {
            self.prefix = self.fallback[self.prefix - 1];
        }
        self.prefix += usize::from(self.bytes[self.prefix] == byte);
        self.prefix == self.bytes.len()
    }
}
