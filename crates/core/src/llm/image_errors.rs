use super::{ImageEdgeLimit, ImagesUnsupported};

// Only read a pixel count immediately following an explicit limit, never a
// message index, the submitted dimensions, or a byte / total pixel budget.
fn edge_limit(message: &str) -> Option<u32> {
    let (_, tail) = message.split_once("image")?;
    if !["dimension", "width", "height", "longest side", "edge"].iter().any(|s| tail.contains(s)) {
        return None;
    }
    let limit = [
        "max allowed size",
        "maximum allowed size",
        "maximum image dimension",
        "max image dimension",
        "maximum dimension",
        "max dimension",
        "maximum allowed dimension",
        "maximum image width",
        "maximum image height",
        "max allowed dimension",
        "maximum of",
        "must not exceed",
        "cannot exceed",
        "at most",
    ]
    .iter()
    .find_map(|marker| message.split_once(marker).map(|(_, rest)| rest))?;
    let limit = limit.strip_prefix('s').unwrap_or(limit).trim_start();
    // A provider may qualify the limit by request type before the colon.
    let limit = if limit.starts_with("for ") { limit.split_once(':')?.1 } else { limit }
        .trim_start_matches([':', ' '])
        .trim_start_matches("is ");
    let (number, unit) = limit.split_at(limit.find(|c: char| !c.is_ascii_digit())?);
    let pixels = number.parse::<u32>().ok()?;
    let unit = unit.trim_start().split(|c: char| !c.is_ascii_alphanumeric()).next()?;
    (pixels > 0 && matches!(unit, "pixels" | "px")).then_some(pixels)
}

/// The HTTP response has already been normalized to ASCII lowercase.
pub(super) fn check(message: &str) -> anyhow::Result<()> {
    if let Some(limit) = edge_limit(message) {
        return Err(ImageEdgeLimit(limit).into());
    }
    // Do not treat qualified rejections (e.g. images over 5 MB) as text-only models.
    if [
        "model does not support images",
        "model does not accept images",
        "model does not support image input",
        "model does not support image inputs",
        "model does not accept image input",
        "model does not accept image inputs",
        "model does not support vision",
        "images are not supported by this model",
        "image input is not supported by this model",
        "'image_url' is only supported by certain models",
        "image_url is only supported by certain models",
    ]
    .iter()
    .any(|s| {
        message
            .split_once(s)
            .is_some_and(|(_, rest)| rest.trim().is_empty() || rest.starts_with(['.', ';', ',']))
    }) {
        return Err(ImagesUnsupported.into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use crate::llm::{ImageEdgeLimit, ImagesUnsupported, check_response};
    use serde_json::json;

    async fn bad_request(body: serde_json::Value) -> anyhow::Error {
        let response = axum::http::Response::builder().status(400).body(body.to_string()).unwrap();
        check_response(response.into()).await.unwrap_err()
    }

    #[tokio::test]
    async fn reads_provider_edge_limit_not_indices_or_actual_width() {
        for (message, expected) in [
            (
                "messages.155.content.2.image.source.base64.data: At least one of the image dimensions exceed max allowed size for many-image requests: 3000 pixels",
                3000,
            ),
            ("At least one of the image dimensions exceed max allowed size: 8000 pixels", 8000),
            ("Image width (4500 pixels) must not exceed 2048px", 2048),
            ("Maximum image dimensions: 4096 pixels", 4096),
        ] {
            let err = bad_request(json!({"error":{"type":"invalid_request_error","message":message}})).await;
            assert_eq!(err.downcast_ref::<ImageEdgeLimit>().unwrap().0, expected);
        }
    }

    #[tokio::test]
    async fn only_explicit_model_rejections_disable_images() {
        assert!(
            bad_request(json!({"error":"model does not support images"})).await.is::<ImagesUnsupported>()
        );
        for message in [
            "Invalid image_url: cannot decode image",
            "Unsupported image format",
            "Model does not support images over 5 MB",
            "Image dimensions exceed max allowed size: 0 pixels",
            "Image dimensions exceed max allowed size: 5000000000 pixels",
            "Image dimensions exceed max allowed size: 3000 bytes",
            "Image exceeds maximum of 10000000 pixels",
        ] {
            let err = bad_request(json!({"error":{"type":"invalid_request_error","message":message},"echo":"model does not support images"})).await;
            assert!(!err.is::<ImagesUnsupported>() && !err.is::<ImageEdgeLimit>(), "{message}");
        }
    }
}
