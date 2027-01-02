//! Single-hop GETs to approved capsule origins. The frontend consumes data
//! over the bridge and checks executable dependency types separately.
use super::super::transport::{fetch_fault, timeout_fault};
use anyhow::{Result, anyhow};
use reqwest::{Client, Response, header};
use std::time::Duration;
use tokio::time::{Instant, timeout_at};
use unum_proto::runtime::ResourcePolicy;
use vault::Http;
const MAX_URL: usize = 2048;
// Only the frontend still needs to fit the private bridge.
const FRONTEND_BYTES: usize = 1024 * 1024;

#[derive(Clone, Copy)]
struct Timeouts {
    request: u64,
    connect: u64,
    started: Instant,
    transfer_seconds: u64,
    read_idle_seconds: u64,
}
impl Timeouts {
    fn new(requested: Option<u64>, policy: ResourcePolicy) -> Self {
        let request = Http::timeout_ms(requested, policy);
        let request =
            if policy.transfer_seconds == 0 { request } else { request.min(policy.transfer_seconds * 1000) };
        Self {
            request,
            connect: request.min(policy.connect_seconds * 1000),
            started: Instant::now(),
            transfer_seconds: policy.transfer_seconds,
            read_idle_seconds: policy.read_idle_seconds,
        }
    }
    fn upstream(self, e: reqwest::Error, reading: bool) -> anyhow::Error {
        if e.is_timeout() {
            return timeout_fault(if e.is_connect() { self.connect } else { self.request }).into();
        }
        if e.is_builder() {
            return anyhow!("invalid fetch request");
        }
        let code = if reading {
            "FETCH_READ_INTERRUPTED"
        } else if e.is_connect() {
            "FETCH_CONNECT_FAILED"
        } else {
            "FETCH_TRANSPORT"
        };
        unum_proto::runtime::RuntimeFault { code: code.into(), actual: None, limit: None, unit: None }.into()
    }
}
pub(super) fn check_url(raw: &str) -> Result<reqwest::Url> {
    if raw.len() > MAX_URL {
        return Err(fetch_fault("FETCH_URL_LIMIT", Some(raw.len() as u64), MAX_URL as u64, "bytes").into());
    }
    super::super::net::fetch_url(raw)
}
async fn request(raw: &str, timeouts: Timeouts) -> Result<Response> {
    let url = check_url(raw)?;
    let client = Client::builder()
        .user_agent(concat!("Tinyrack-Unum/", env!("CARGO_PKG_VERSION")))
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .retry(reqwest::retry::never())
        .connect_timeout(Duration::from_millis(timeouts.connect))
        .build()
        .map_err(|e| timeouts.upstream(e, false))?;
    // A reqwest total timeout would continue running after headers, including
    // while the browser is not asking for another chunk.
    let deadline = timeouts.started + Duration::from_millis(timeouts.request);
    timeout_at(deadline, client.get(url).send())
        .await
        .map_err(|_| timeout_fault(timeouts.request))?
        .map_err(|e| timeouts.upstream(e, false))
}

// No cookies, redirects, client headers or ambient browser credentials. The
// response is data over the private bridge, never served as a Unum document.
pub(super) async fn frontend(url: &str, policy: ResourcePolicy) -> Result<super::CapsuleResponse> {
    let timeouts = Timeouts::new(None, policy);
    let response = request(url, timeouts).await?;
    let read = read_frontend(response, timeouts);
    if policy.transfer_seconds == 0 {
        return read.await;
    }
    let deadline = timeouts.started + Duration::from_secs(policy.transfer_seconds);
    timeout_at(deadline, read).await.map_err(|_| super::delivery::body_timeout(policy.transfer_seconds))?
}
pub(super) async fn frontend_stream(
    url: &str,
    policy: ResourcePolicy,
) -> Result<(super::CapsuleResponse, super::delivery::Source)> {
    let timeouts = Timeouts::new(None, policy);
    let response = request(url, timeouts).await?;
    let meta = super::CapsuleResponse {
        status: response.status().as_u16(),
        body: String::new(),
        content_type: media_type(&response),
    };
    Ok((
        meta,
        super::delivery::Source::Network {
            body: axum::body::Body::from_stream(response.bytes_stream()),
            started: timeouts.started,
            seconds: timeouts.transfer_seconds,
        },
    ))
}
fn media_type(response: &Response) -> String {
    // Missing, malformed or ambiguous MIME cannot authorize script/style execution.
    let mut types = response.headers().get_all(header::CONTENT_TYPE).iter();
    types
        .next()
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.split(';').next())
        .map(str::trim)
        .filter(|v| !v.is_empty() && v.len() <= 128 && types.next().is_none())
        .unwrap_or("application/octet-stream")
        .to_ascii_lowercase()
}
async fn read_frontend(response: Response, timeouts: Timeouts) -> Result<super::CapsuleResponse> {
    let status = response.status().as_u16();
    let media = media_type(&response);
    let bytes = bounded(response, FRONTEND_BYTES, timeouts).await?;
    let body = String::from_utf8(bytes).map_err(|_| anyhow!("frontend response is not UTF-8"))?;
    Ok(super::CapsuleResponse { status, body, content_type: media })
}

async fn bounded(mut response: Response, limit: usize, timeouts: Timeouts) -> Result<Vec<u8>> {
    let check_size = |actual: u64| -> Result<()> {
        if actual > limit as u64 {
            return Err(fetch_fault("FETCH_RESPONSE_LIMIT", Some(actual), limit as u64, "bytes").into());
        }
        Ok(())
    };
    for value in response.headers().get_all(header::CONTENT_LENGTH) {
        let length = value
            .to_str()
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .ok_or_else(|| anyhow!("invalid capsule Content-Length"))?;
        check_size(length)?;
    }
    let mut body = Vec::new();
    let idle = Duration::from_secs(timeouts.read_idle_seconds);
    let mut deadline = Instant::now() + idle;
    while let Some(chunk) = timeout_at(deadline, response.chunk())
        .await
        .map_err(|_| super::delivery::body_timeout(timeouts.read_idle_seconds))?
        .map_err(|e| timeouts.upstream(e, true))?
    {
        if chunk.is_empty() {
            tokio::task::yield_now().await;
            continue;
        }
        deadline = Instant::now() + idle;
        check_size(body.len() as u64 + chunk.len() as u64)?;
        body.extend_from_slice(&chunk);
    }
    Ok(body)
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::Response as HttpResponse;

    fn timeouts() -> Timeouts {
        Timeouts::new(None, ResourcePolicy::default())
    }
    #[test]
    fn connect_budget_never_exceeds_request() {
        let policy = ResourcePolicy { fetch_seconds: 41, connect_seconds: 7, ..Default::default() };
        let t = Timeouts::new(None, policy);
        assert_eq!((t.request, t.connect), (41000, 7000));
        let t = Timeouts::new(Some(13), policy);
        assert_eq!((t.request, t.connect), (13, 13));
        let t = Timeouts::new(None, ResourcePolicy { transfer_seconds: 2, ..policy });
        assert_eq!((t.request, t.connect), (2000, 2000));
    }
    #[tokio::test]
    async fn url_and_declared_response_limits_are_typed() {
        let error = request(&"x".repeat(MAX_URL + 1), timeouts()).await.unwrap_err();
        let fault = error.downcast_ref::<unum_proto::runtime::RuntimeFault>().unwrap();
        assert_eq!(fault.code, "FETCH_URL_LIMIT");
        assert_eq!((fault.actual, fault.limit), (Some(2049), Some(2048)));
        let reply = |length: &str| {
            HttpResponse::builder().header(header::CONTENT_LENGTH, length).body("abc").unwrap().into()
        };
        assert_eq!(bounded(reply("3"), 3, timeouts()).await.unwrap(), b"abc");
        let error = bounded(reply("4"), 3, timeouts()).await.unwrap_err();
        let fault = error.downcast_ref::<unum_proto::runtime::RuntimeFault>().unwrap();
        assert_eq!(fault.code, "FETCH_RESPONSE_LIMIT");
        assert_eq!((fault.actual, fault.limit), (Some(4), Some(3)));
        let error = bounded(reply("invalid"), 3, timeouts()).await.unwrap_err();
        assert!(!error.is::<unum_proto::runtime::RuntimeFault>());
    }

    #[tokio::test]
    async fn frontend_accepts_arbitrary_mime_with_size_limit() {
        let reply = |mime: &str, n| -> Response {
            HttpResponse::builder().header(header::CONTENT_TYPE, mime).body("a".repeat(n)).unwrap().into()
        };
        for mime in
            ["application/javascript", "text/javascript", "text/css", "text/plain", "application/json"]
        {
            assert_eq!(read_frontend(reply(mime, 50000), timeouts()).await.unwrap().body.len(), 50000);
        }
        assert_eq!(
            read_frontend(reply("application/rss+xml", 1), timeouts()).await.unwrap().content_type,
            "application/rss+xml"
        );
        assert_eq!(
            read_frontend(HttpResponse::builder().status(404).body("missing").unwrap().into(), timeouts())
                .await
                .unwrap()
                .status,
            404
        );
        let error = read_frontend(reply("text/css", 1024 * 1024 + 1), timeouts()).await.unwrap_err();
        let fault = error.downcast_ref::<unum_proto::runtime::RuntimeFault>().unwrap();
        assert_eq!((fault.actual, fault.limit), (Some(1048577), Some(1048576)));
    }

    #[tokio::test]
    async fn header_timeout_does_not_follow_response_body() -> Result<()> {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let url = format!("http://{}/", listener.local_addr()?);
        let (send, wait) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await?;
            let mut buf = [0; 1024];
            let n = socket.read(&mut buf).await?;
            assert!(n > 0);
            socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n").await?;
            wait.await?;
            socket.write_all(b"abc").await?;
            Ok::<_, anyhow::Error>(())
        });
        let (_, source) =
            frontend_stream(&url, ResourcePolicy { fetch_seconds: 5, ..Default::default() }).await?;
        let super::super::delivery::Source::Network { body, seconds, .. } = source else { unreachable!() };
        assert_eq!(seconds, 0);
        tokio::time::pause();
        tokio::time::advance(Duration::from_secs(6)).await;
        tokio::time::resume();
        send.send(()).unwrap();
        assert_eq!(axum::body::to_bytes(body, 3).await?.as_ref(), b"abc");
        server.await??;
        Ok(())
    }
}
