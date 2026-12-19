//! Both callers resolve access and the object key before entering here.
use axum::{
    body::Body,
    http::{HeaderMap, StatusCode, header},
    response::Response,
};
use object_store::{GetOptions, ObjectStore, path::Path};

pub async fn serve(
    store: &dyn ObjectStore,
    key: &Path,
    headers: &HeaderMap,
    mime: &str,
) -> anyhow::Result<Response> {
    let mut response = Response::builder()
        .header(header::CONTENT_TYPE, mime)
        .header(header::ACCEPT_RANGES, "bytes")
        .header(header::CONTENT_DISPOSITION, "attachment")
        .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff")
        .header(header::CACHE_CONTROL, "private, no-store");
    let mut options = GetOptions::default();
    if let Some(range) = headers.get(header::RANGE).and_then(|h| h.to_str().ok())
        && !range.contains(',')
        && !headers.contains_key(header::IF_RANGE)
        && let Ok(parsed) = http_range_header::parse_range_header(range)
    {
        let meta = store.head(key).await?;
        let Some(range) =
            parsed.validate(meta.size).ok().and_then(|r| r.into_iter().next()).filter(|_| meta.size > 0)
        else {
            return Ok(response
                .status(StatusCode::RANGE_NOT_SATISFIABLE)
                .header(header::CONTENT_RANGE, format!("bytes */{}", meta.size))
                .body(Body::empty())?);
        };
        options.range = Some((*range.start()..*range.end() + 1).into());
        options.if_match = meta.e_tag;
        response = response
            .status(StatusCode::PARTIAL_CONTENT)
            .header(header::CONTENT_RANGE, format!("bytes {}-{}/{}", range.start(), range.end(), meta.size));
    }
    let object = store.get_opts(key, options).await?;
    Ok(response
        .header(header::CONTENT_LENGTH, object.range.end - object.range.start)
        .body(Body::from_stream(object.into_stream()))?)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn bounded_reads() -> anyhow::Result<()> {
        let store = object_store::memory::InMemory::new();
        let key = Path::from("sample");
        store.put(&key, "abcdef".into()).await?;
        let mut headers = HeaderMap::new();
        for (range, status, bytes) in
            [("bytes=1-3", 206, "bcd"), ("bytes=-2", 206, "ef"), ("bytes=10-", 416, "")]
        {
            headers.insert(header::RANGE, range.parse()?);
            let response = serve(&store, &key, &headers, "text/plain").await?;
            assert_eq!(response.status(), status);
            assert_eq!(axum::body::to_bytes(response.into_body(), 6).await?, bytes);
        }
        Ok(())
    }
}
