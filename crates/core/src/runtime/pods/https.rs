//! Single-hop GETs to approved capsule origins. The frontend consumes data
//! over the bridge and checks executable dependency types separately.
use anyhow::{Result, anyhow, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use reqwest::{Client, Response, header};
use std::time::Duration;
use unum_proto::runtime::{Fetch, FetchResult};
const MAX_BODY: usize = 32 * 1024;

fn upstream(e: reqwest::Error) -> anyhow::Error {
    anyhow!("{:#}", anyhow::Error::new(e.without_url()))
}
async fn request(raw: &str) -> Result<Response> {
    ensure!(raw.len() <= 2048, "capsule GET URL exceeds 2048 bytes");
    let url = super::super::net::fetch_url(raw)?;
    Client::builder()
        .user_agent(concat!("Tinyrack-Unum/", env!("CARGO_PKG_VERSION")))
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .retry(reqwest::retry::never())
        .connect_timeout(Duration::from_secs(3))
        .timeout(Duration::from_secs(8))
        .build()
        .map_err(upstream)?
        .get(url)
        .send()
        .await
        .map_err(upstream)
}

pub(super) async fn get(f: &Fetch, binary: bool, view_tool: bool) -> Result<FetchResult> {
    ensure!(!f.uses_secrets(), "credential references require an authorized backend handler");
    ensure!(matches!(f.redirect.as_str(), "" | "manual" | "follow" | "error"), "invalid redirect mode");
    let limit = if view_tool { 1024 * 1024 } else { MAX_BODY };
    let ms = f.timeout_ms.unwrap_or(8000).min(8000);
    tokio::time::timeout(Duration::from_millis(ms), async {
        let mut hop = f.clone();
        for i in 0..=10 {
            let response = request(&hop.url).await?;
            let location = response.headers().get(header::LOCATION).map(|v| v.to_str()).transpose()?;
            if let Some(destination) =
                super::super::transport::next(&hop, response.status().as_u16(), location, |_| true)?
            {
                hop.url = destination;
            } else {
                let mut result = read_backend(response, binary, limit).await?;
                result.redirected = i != 0;
                return Ok(result);
            }
        }
        anyhow::bail!("too many redirects (limit 10)")
    })
    .await
    .map_err(|_| anyhow!("capsule GET timed out after {ms} ms"))?
}

async fn read_backend(response: Response, binary: bool, limit: usize) -> Result<FetchResult> {
    let status = response.status().as_u16();
    let url = response.url().to_string();
    let status_text = response.status().canonical_reason().unwrap_or_default().to_owned();
    let headers = response
        .headers()
        .iter()
        .filter(|(k, _)| **k != header::SET_COOKIE)
        .filter_map(|(k, v)| Some((k.to_string(), v.to_str().ok()?.to_owned())))
        .collect();
    let bytes = bounded(response, limit).await?;
    let body = if binary {
        STANDARD.encode(bytes)
    } else {
        String::from_utf8(bytes).map_err(|_| anyhow!("capsule response is not UTF-8; use binary: true"))?
    };
    Ok(FetchResult { status, body, binary, url, status_text, headers, redirected: false })
}

// No cookies, redirects, client headers or ambient browser credentials. The
// response is data over the private bridge, never served as a Unum document.
pub(super) async fn frontend(url: &str) -> Result<super::PodResponse> {
    read_frontend(request(url).await?).await
}
async fn read_frontend(response: Response) -> Result<super::PodResponse> {
    let status = response.status().as_u16();
    // Missing, malformed or ambiguous MIME cannot authorize script/style execution.
    let mut types = response.headers().get_all(header::CONTENT_TYPE).iter();
    let media = types
        .next()
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.split(';').next())
        .map(str::trim)
        .filter(|v| !v.is_empty() && v.len() <= 128 && types.next().is_none())
        .unwrap_or("application/octet-stream")
        .to_ascii_lowercase();
    let bytes = bounded(response, 1024 * 1024).await?;
    let body = String::from_utf8(bytes).map_err(|_| anyhow!("frontend response is not UTF-8"))?;
    Ok(super::PodResponse { status, body, content_type: media })
}

async fn bounded(mut response: Response, limit: usize) -> Result<Vec<u8>> {
    let headers = response.headers();

    for value in headers.get_all(header::CONTENT_LENGTH) {
        ensure!(
            value.to_str().ok().and_then(|v| v.parse::<usize>().ok()).is_some_and(|n| n <= limit),
            "invalid capsule Content-Length or response exceeds {limit} bytes"
        );
    }
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(upstream)? {
        ensure!(chunk.len() <= limit - body.len(), "capsule response exceeds {limit} bytes");
        body.extend_from_slice(&chunk);
    }
    Ok(body)
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::Response as HttpResponse;

    #[tokio::test]
    async fn frontend_accepts_arbitrary_mime_with_size_limit() {
        let reply = |mime: &str, n| -> Response {
            HttpResponse::builder().header(header::CONTENT_TYPE, mime).body("a".repeat(n)).unwrap().into()
        };
        for mime in
            ["application/javascript", "text/javascript", "text/css", "text/plain", "application/json"]
        {
            assert_eq!(read_frontend(reply(mime, 50000)).await.unwrap().body.len(), 50000);
        }
        assert_eq!(
            read_frontend(reply("application/rss+xml", 1)).await.unwrap().content_type,
            "application/rss+xml"
        );
        assert_eq!(
            read_frontend(HttpResponse::builder().status(404).body("missing").unwrap().into())
                .await
                .unwrap()
                .status,
            404
        );
        assert!(read_frontend(reply("text/css", 1024 * 1024 + 1)).await.is_err());
    }
    #[tokio::test]
    async fn backend_keeps_status_and_raw_data_regardless_of_mime() {
        for mime in [None, Some("application/rss+xml"), Some("text/plain"), Some("application/json")] {
            let mut response = HttpResponse::builder().status(403);
            if let Some(mime) = mime {
                response = response.header(header::CONTENT_TYPE, mime);
            }
            let reply = read_backend(response.body("<rss/>").unwrap().into(), false, MAX_BODY).await.unwrap();
            assert_eq!((reply.status, reply.body.as_str()), (403, "<rss/>"));
        }
        let raw = || HttpResponse::builder().body(vec![0xff_u8, 0]).unwrap().into();
        assert!(read_backend(raw(), false, MAX_BODY).await.unwrap_err().to_string().contains("binary"));
        let reply = read_backend(raw(), true, MAX_BODY).await.unwrap();
        assert!(reply.binary);
        assert_eq!(reply.body, "/wA=");
        for binary in [true, false] {
            let response = HttpResponse::builder().body("a".repeat(MAX_BODY + 1)).unwrap();
            let error = read_backend(response.into(), binary, MAX_BODY).await.unwrap_err();
            assert!(error.to_string().contains("32768 bytes"));
        }
    }
}
