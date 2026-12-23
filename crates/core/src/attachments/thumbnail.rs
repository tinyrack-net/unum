//! Disposable, one-per-original previews. No user-controlled object paths,
//! image transformations, URLs or filesystem scratch space.
use super::{Attachments, waveform};
use anyhow::{Context, Result, ensure};
use axum::body::Bytes;
use futures::TryStreamExt;
use image::{DynamicImage, ImageDecoder, ImageEncoder, ImageFormat, ImageReader};
use object_store::{GetOptions, GetResult, GetResultPayload, path::Path};
use std::{io::Cursor, sync::Arc};
use tokio::sync::{Mutex, Semaphore};
use unum_proto::client::MAX_IMAGE_BYTES;
use uuid::Uuid;

const EDGE: u32 = 320;
const MAX_PNG: usize = 512 * 1024;
const MAX_DECODED: u64 = 64 * 1024 * 1024;

pub(super) struct Cache {
    requests: Semaphore,
    generator: Arc<Mutex<()>>,
    pub(super) writer: Arc<Mutex<()>>,
}

impl Cache {
    pub(super) fn new() -> Self {
        Self {
            requests: Semaphore::new(12),
            generator: Arc::new(Mutex::new(())),
            writer: Arc::new(Mutex::new(())),
        }
    }
}

// Don't collect past the expected range even if a streaming store returns
// more data than it advertised. The local File reader already uses take(len).
async fn bounded_bytes(object: GetResult, len: u64) -> Result<Bytes> {
    ensure!(object.range == (0..len), "unexpected thumbnail source range");
    let bytes = if matches!(object.payload, GetResultPayload::File(..)) {
        object.bytes().await?
    } else {
        let mut stream = object.into_stream();
        let mut data = Vec::with_capacity(len as usize);
        while let Some(chunk) = stream.try_next().await? {
            ensure!(chunk.len() <= len as usize - data.len(), "oversized thumbnail source");
            data.extend_from_slice(&chunk);
        }
        data.into()
    };
    ensure!(bytes.len() as u64 == len, "incomplete thumbnail source");
    Ok(bytes)
}

impl Attachments {
    async fn cached_thumbnail(&self, path: &Path) -> Result<Option<Bytes>> {
        let object = match self.store.get(path).await {
            Ok(object) => object,
            Err(object_store::Error::NotFound { .. }) => return Ok(None),
            Err(e) => return Err(e.into()),
        };
        ensure!(object.meta.size <= MAX_PNG as u64, "oversized thumbnail");
        let size = object.meta.size;
        let bytes = bounded_bytes(object, size).await?;
        ensure!(bytes.starts_with(b"\x89PNG\r\n\x1a\n"), "invalid thumbnail");
        Ok(Some(bytes))
    }

    /// Only called for a signed-in owner, like the original download. A cache
    /// hit is never authority to read a deleted, expired or unknown file.
    pub async fn thumbnail(&self, id: Uuid) -> Result<Bytes> {
        let _request = self.thumbnails.requests.try_acquire()?;
        let file = self.find(id).await?.context("no such attachment")?;
        let objects = self.objects(id, false).await?;
        let audio = !file.is_image() && waveform::supported(&file);
        ensure!(audio || (file.is_image() && file.size <= MAX_IMAGE_BYTES as u64), "unsupported attachment");
        // Hits need not wait on an unrelated decode. If we have to queue a
        // miss, recheck after waiting: someone may have filled or purged it.
        let guard = match self.thumbnails.generator.clone().try_lock_owned() {
            Ok(guard) => guard,
            Err(_) => {
                if let Some(bytes) = self.cached_thumbnail(&objects.thumbnail).await? {
                    return Ok(bytes);
                }
                let guard = self.thumbnails.generator.clone().lock_owned().await;
                ensure!(self.find(id).await?.is_some(), "attachment removed");
                guard
            }
        };
        if let Some(bytes) = self.cached_thumbnail(&objects.thumbnail).await? {
            return Ok(bytes);
        }
        let len = if audio { file.size.min(waveform::MAX_INPUT) } else { file.size };
        let options = GetOptions { range: (len < file.size).then(|| (0..len).into()), ..Default::default() };
        let object = self.store.get_opts(&objects.original, options).await?;
        ensure!(object.meta.size == file.size, "unexpected attachment size");
        let data = bounded_bytes(object, len).await?;
        // Neither blocking decode nor object-store publication can be reliably
        // cancelled. Move the permit with the work even on client disconnect.
        let (guard, png) = tokio::task::spawn_blocking(move || {
            let png = if audio { waveform::render(&data).and_then(encode) } else { render(&data) };
            (guard, png)
        })
        .await?;
        let png = png?;
        let writer = self.thumbnails.writer.clone().lock_owned().await;
        ensure!(self.find(id).await?.is_some(), "attachment removed");
        let store = self.store.clone();
        tokio::spawn(async move {
            let _guards = (guard, writer);
            store.put(&objects.thumbnail, png.clone().into()).await?;
            Ok(png)
        })
        .await?
    }
}

fn render(data: &[u8]) -> Result<Bytes> {
    let format = image::guess_format(data)?;
    ensure!(
        matches!(format, ImageFormat::Png | ImageFormat::Jpeg | ImageFormat::Gif | ImageFormat::WebP),
        "not raster"
    );
    // Extended WebP can declare separate canvas, frame and metadata sizes
    // that the decoder's canvas limits do not cover. Accept simple WebP only.
    if format == ImageFormat::WebP {
        ensure!(matches!(data.get(12..16), Some(b"VP8 " | b"VP8L")), "unsupported WebP");
    }
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(8192);
    limits.max_image_height = Some(8192);
    limits.max_alloc = Some(MAX_DECODED);
    let mut reader = ImageReader::with_format(Cursor::new(data), format);
    reader.limits(limits);
    let mut decoder = reader.into_decoder()?;
    let (w, h) = decoder.dimensions();
    ensure!(
        w > 0 && h > 0 && u64::from(w) * u64::from(h) <= 16_000_000 && decoder.total_bytes() <= MAX_DECODED,
        "oversized image"
    );
    let orientation = decoder.orientation()?;
    let image = DynamicImage::from_decoder(decoder)?;
    // Shrink before rotating to avoid a second full-size pixel buffer. Only
    // the first frame's pixels go to the encoder, never source metadata.
    let mut small = if w.max(h) > EDGE { image.thumbnail(EDGE, EDGE) } else { image };
    small.apply_orientation(orientation);
    encode(small.into_rgba8())
}

fn encode(rgba: image::RgbaImage) -> Result<Bytes> {
    let mut png = Vec::new();
    image::codecs::png::PngEncoder::new(&mut png).write_image(
        &rgba,
        rgba.width(),
        rgba.height(),
        image::ExtendedColorType::Rgba8,
    )?;
    ensure!(png.len() <= MAX_PNG, "oversized thumbnail");
    Ok(png.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn a_full_queue_rejects_more_work() -> Result<()> {
        let db = crate::db::Db::connect("sqlite::memory:").await?;
        let a = Attachments::new(db, Arc::new(object_store::memory::InMemory::new()));
        let _permits = a.thumbnails.requests.try_acquire_many(12)?;
        let error = a.thumbnail(Uuid::new_v4()).await.unwrap_err();
        assert!(error.is::<tokio::sync::TryAcquireError>());
        Ok(())
    }

    #[test]
    fn render_orients_and_strips_exif() -> Result<()> {
        let mut data = Vec::new();
        let mut encoder = image::codecs::jpeg::JpegEncoder::new(&mut data);
        // Little-endian TIFF: one orientation tag, rotate 90 degrees clockwise.
        encoder.set_exif_metadata(
            b"II\x2a\0\x08\0\0\0\x01\0\x12\x01\x03\0\x01\0\0\0\x06\0\0\0\0\0\0\0private".to_vec(),
        )?;
        encoder.encode_image(&DynamicImage::new_rgb8(40, 20))?;
        let result = render(&data)?;
        let decoded = image::load_from_memory(&result)?;
        assert_eq!((decoded.width(), decoded.height()), (20, 40));
        assert!(!result.windows(7).any(|w| w == b"private"));
        Ok(())
    }

    #[test]
    fn bounded_first_frame_or_no_thumbnail() -> Result<()> {
        for format in [ImageFormat::WebP, ImageFormat::Gif, ImageFormat::Png] {
            let mut data = Cursor::new(Vec::new());
            DynamicImage::new_rgb8(96, 160).write_to(&mut data, format)?;
            let bytes = render(data.get_ref())?;
            assert_eq!(image::guess_format(&bytes)?, ImageFormat::Png);
            assert!(bytes.len() <= MAX_PNG);
        }
        assert!(render(b"<svg/>").is_err());
        assert!(render(b"GIF89a").is_err());
        let mut data = Cursor::new(Vec::new());
        DynamicImage::new_rgb8(8193, 1).write_to(&mut data, ImageFormat::Png)?;
        assert!(render(data.get_ref()).is_err());
        Ok(())
    }
}
