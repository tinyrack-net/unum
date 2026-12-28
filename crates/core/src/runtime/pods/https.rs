//! Capsule Internet grant: public IPv4 HTTPS GET only, no Unum credentials.
use std::{
    net::{Ipv4Addr, SocketAddr},
    time::Duration,
};

use anyhow::{Result, anyhow, ensure};
use reqwest::{
    Client, Response, Url,
    dns::{Addrs, Name, Resolve, Resolving},
    header,
};
use serde_json::Value;
use tokio::time::timeout;

const MAX_BODY: usize = 32 * 1024;
const INVALID: &str = "invalid Capsule HTTPS URL";
const FAILED: &str = "Capsule HTTPS request failed";

#[cfg(test)]
fn validate(url: &str) -> Result<()> {
    parse(url).map(drop)
}

fn parse(raw: &str) -> Result<Url> {
    ensure!(raw.len() <= 2048 && raw.is_ascii() && !raw.contains('\\'), INVALID);
    let url = Url::parse(raw).map_err(|_| anyhow!(INVALID))?;
    // Round-trip equality rejects alternative spellings, including explicit
    // default ports, empty userinfo, dot segments and stripped whitespace.
    ensure!(
        url.as_str() == raw
            && url.scheme() == "https"
            && url.port_or_known_default() == Some(443)
            && url.username().is_empty()
            && url.password().is_none()
            && url.fragment().is_none(),
        INVALID
    );
    let host = url.domain().ok_or_else(|| anyhow!(INVALID))?;
    let (_, tld) = host.rsplit_once('.').ok_or_else(|| anyhow!(INVALID))?;
    ensure!(
        host.len() <= 253
            && tld.len() >= 2
            && tld.bytes().all(|b| b.is_ascii_lowercase())
            && !matches!(
                tld,
                "localhost"
                    | "local"
                    | "internal"
                    | "lan"
                    | "home"
                    | "arpa"
                    | "onion"
                    | "test"
                    | "invalid"
                    | "example"
                    | "alt"
            )
            && host.split('.').all(|label| (1..=63).contains(&label.len())
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')),
        INVALID
    );
    Ok(url)
}

fn public(ip: Ipv4Addr) -> bool {
    // Exclude entire special-purpose blocks (even globally reachable
    // exceptions), multicast, reserved space and Azure's virtual platform IP.
    !matches!(
        ip.octets(),
        [0 | 10 | 127 | 224..=255, ..]
            | [100, 64..=127, ..]
            | [169, 254, ..]
            | [172, 16..=31, ..]
            | [192, 168, ..]
            | [192, 0, 0 | 2, _]
            | [192, 31, 196, _]
            | [192, 52, 193, _]
            | [192, 88, 99, _]
            | [192, 175, 48, _]
            | [198, 18..=19, ..]
            | [198, 51, 100, _]
            | [203, 0, 113, _]
            | [168, 63, 129, 16]
    )
}

// Replace the resolver rather than providing an override with a DNS fallback.
// Keep the original hostname in the URL for Host, SNI and TLS verification.
struct Pin {
    host: String,
    addr: SocketAddr,
}

impl Resolve for Pin {
    fn resolve(&self, name: Name) -> Resolving {
        let addr = self.addr;
        let matches = name.as_str() == self.host;
        Box::pin(async move {
            if !matches {
                return Err(FAILED.into());
            }
            Ok(Box::new(std::iter::once(addr)) as Addrs)
        })
    }
}

fn pin(host: &str, answers: impl Iterator<Item = SocketAddr>) -> Result<Pin> {
    let mut first = None;
    for addr in answers {
        // Never convert IPv6 (even mapped or translated addresses) to IPv4.
        if let SocketAddr::V4(v4) = addr {
            ensure!(public(*v4.ip()) && v4.port() == 443, FAILED);
            first.get_or_insert(addr);
        }
    }
    Ok(Pin { host: host.to_owned(), addr: first.ok_or_else(|| anyhow!(FAILED))? })
}

async fn request(url: &str) -> Result<Response> {
    let url = parse(url)?;
    let host = url.domain().ok_or_else(|| anyhow!(INVALID))?;
    // Absolute DNS name: do not expand through local search domains.
    let answers = timeout(Duration::from_secs(2), tokio::net::lookup_host((format!("{host}."), 443)))
        .await
        .map_err(|_| anyhow!(FAILED))?
        .map_err(|_| anyhow!(FAILED))?;
    let client = Client::builder()
        .https_only(true)
        .user_agent(concat!("Tinyrack-Unum/", env!("CARGO_PKG_VERSION")))
        .http1_only()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .retry(reqwest::retry::never())
        .no_gzip()
        .no_brotli()
        .no_deflate()
        .no_zstd()
        .dns_resolver(pin(host, answers)?)
        .connect_timeout(Duration::from_secs(3))
        .timeout(Duration::from_secs(8))
        .build()
        .map_err(|_| anyhow!(FAILED))?;
    client.get(url).send().await.map_err(|_| anyhow!(FAILED))
}

pub(super) async fn get(url: &str) -> Result<(u16, String)> {
    let response = request(url).await?;
    let status = response.status().as_u16();
    Ok((status, read_json(response).await?.to_string()))
}

fn json_type(value: &str) -> bool {
    let media = value.split(';').next().unwrap_or_default().trim().to_ascii_lowercase();
    let Some(subtype) = media.strip_prefix("application/") else {
        return false;
    };
    subtype == "json"
        || subtype.strip_suffix("+json").is_some_and(|name| {
            !name.is_empty() && name.bytes().all(|b| b.is_ascii_alphanumeric() || b"!#$&^_.+-".contains(&b))
        })
}

// No cookies, redirects, client headers or ambient browser credentials. The
// response is data over the private bridge, never served as a Unum document.
pub(super) async fn frontend(url: &str) -> Result<super::PodResponse> {
    read_frontend(request(url).await?).await
}
async fn read_frontend(response: Response) -> Result<super::PodResponse> {
    let status = response.status().as_u16();
    let (content_type, bytes) = bounded(response, 1024 * 1024, true).await?;
    let body = String::from_utf8(bytes).map_err(|_| anyhow!(FAILED))?;
    Ok(super::PodResponse { status, body, content_type })
}
async fn read_json(response: Response) -> Result<Value> {
    let (_, body) = bounded(response, MAX_BODY, false).await?;
    serde_json::from_slice(&body).map_err(|_| anyhow!(FAILED))
}
async fn bounded(mut response: Response, limit: usize, frontend: bool) -> Result<(String, Vec<u8>)> {
    let headers = response.headers();
    let mut types = headers.get_all(header::CONTENT_TYPE).iter();
    let media = types
        .next()
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.split(';').next())
        .ok_or_else(|| anyhow!(FAILED))?
        .trim()
        .to_ascii_lowercase();
    ensure!(
        response.status().is_success()
            && !headers.contains_key(header::CONTENT_ENCODING)
            && (json_type(&media)
                || (frontend
                    && matches!(
                        media.as_str(),
                        "text/css" | "text/javascript" | "application/javascript" | "text/plain"
                    )))
            && types.next().is_none(),
        FAILED
    );
    for value in headers.get_all(header::CONTENT_LENGTH) {
        ensure!(
            value.to_str().ok().and_then(|v| v.parse::<usize>().ok()).is_some_and(|n| n <= limit),
            FAILED
        );
    }
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| anyhow!(FAILED))? {
        ensure!(chunk.len() <= limit - body.len(), FAILED);
        body.extend_from_slice(&chunk);
    }
    Ok((media, body))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::Response as HttpResponse;

    #[test]
    fn only_canonical_https_domains() {
        validate("https://api.example.com/v1/data?limit=2").unwrap();
        for url in [
            "http://example.com/",
            "https://example.com",
            "https://EXAMPLE.com/",
            "https://example.com:443/",
            "https://example.com:8443/",
            "https://example.com/#",
            "https://user:pw@example.com/",
            "https://@example.com/",
            "https://example.com/a/../b",
            "https://example.com/%2e%2e/b",
            "https://example.com\\x",
            "https://host/",
            "https://x.local/",
            "https://x.localhost/",
            "https://a..com/",
            "https://-a.com/",
            "https://a.com./",
            "https://127.1/",
            "https://8.8.8.8/",
            "https://[::1]/",
            "https://[64:ff9b::808:808]/",
            "https://2130706433/",
        ] {
            assert!(validate(url).is_err(), "{url}");
        }
        assert!(validate(&format!("https://example.com/{}", "x".repeat(2048))).is_err());
    }

    #[test]
    fn only_public_v4_can_be_pinned() {
        let good: SocketAddr = "8.8.8.8:443".parse().unwrap();
        for ip in [
            "0.0.0.0",
            "10.1.2.3",
            "100.64.0.1",
            "100.127.255.255",
            "127.1.2.3",
            "169.254.169.254",
            "172.31.0.1",
            "192.168.1.1",
            "192.0.0.9",
            "192.0.2.1",
            "192.88.99.1",
            "198.19.0.1",
            "198.51.100.1",
            "203.0.113.1",
            "224.0.0.1",
            "255.255.255.255",
            "168.63.129.16",
            "::1",
            "::ffff:8.8.8.8",
            "64:ff9b::7f00:1",
            "2002:7f00:1::",
            "2001:4860:4860::8888",
        ] {
            let bad = SocketAddr::new(ip.parse().unwrap(), 443);
            assert!(pin("example.com", [bad].into_iter()).is_err(), "{ip}");
            let mixed = pin("example.com", [good, bad].into_iter());
            if bad.is_ipv4() {
                assert!(mixed.is_err());
            } else {
                assert_eq!(mixed.unwrap().addr, good);
            }
        }
    }

    #[tokio::test]
    async fn browser_assets_are_bounded_and_not_backend_json() {
        let reply = |mime: &str, n| -> Response {
            HttpResponse::builder().header(header::CONTENT_TYPE, mime).body("a".repeat(n)).unwrap().into()
        };
        for mime in
            ["application/javascript", "text/javascript", "text/css", "text/plain", "application/json"]
        {
            assert_eq!(read_frontend(reply(mime, 50000)).await.unwrap().body.len(), 50000);
        }
        assert!(read_json(reply("application/javascript", 1)).await.is_err());
        assert!(read_frontend(reply("text/html", 1)).await.is_err());
        assert!(read_frontend(reply("text/css", 1024 * 1024 + 1)).await.is_err());
    }
    #[tokio::test]
    async fn bounded_synthetic_json() {
        let response = |status: u16, media: &str, body: String| -> Response {
            HttpResponse::builder()
                .status(status)
                .header(header::CONTENT_TYPE, media)
                .body(body)
                .unwrap()
                .into()
        };
        let full = format!("true{}", " ".repeat(MAX_BODY - 4));
        assert_eq!(
            read_json(response(200, "Application/Problem+JSON; charset=utf-8", full.clone())).await.unwrap(),
            Value::Bool(true)
        );
        let declared = HttpResponse::builder()
            .header(header::CONTENT_TYPE, "application/json")
            .header(header::CONTENT_LENGTH, "32769")
            .body("true")
            .unwrap();
        for r in [
            declared.into(),
            response(200, "application/json", full + " "),
            response(302, "application/json", "true".into()),
            response(200, "text/json", "true".into()),
            response(200, "application/jsonp", "true".into()),
            response(200, "application/json", "private error".into()),
        ] {
            assert_eq!(read_json(r).await.unwrap_err().to_string(), FAILED);
        }
    }
}
