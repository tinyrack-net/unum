//! Files a user sends with a message.
//!
//! An upload is stored at once (bytes in object storage, metadata in the
//! database) and stays pending until a message names it; sending binds it to
//! that conversation, and deleting the conversation deletes it. Pending
//! uploads older than [`PENDING_TTL`] are removed.
//!
//! Store one authoritative original. Decode uploads to validate them, but
//! derive bounded, oriented model input only at the inference boundary.
use crate::db::Db;
use anyhow::{Context, Result, bail, ensure};
use object_store::{ObjectStore, path::Path};
use sqlx::Row;
use std::sync::Arc;
use unum_proto::client::{Attachment, AttachmentMetadata, MAX_ATTACHMENTS, MAX_FILE_BYTES, MAX_IMAGE_BYTES};
use uuid::Uuid;

/// Longest image edge sent to a model. Larger images cost tokens without
/// helping most models, which downscale them anyway.
pub const MAX_IMAGE_EDGE: u32 = 2048;
/// How long an upload may wait to be sent.
pub const PENDING_TTL: u64 = 24 * 60 * 60;
/// Most text `attachment_read` returns in one call.
pub const MAX_READ_CHARS: usize = 24_000;

pub struct Attachments {
    db: Db,
    store: Arc<dyn ObjectStore>,
}

fn key(id: Uuid) -> Path {
    Path::from(format!("unum/attachments/{id}"))
}

/// Media type from the content, then the name. Never trusts a client header.
fn sniff(name: &str, data: &[u8]) -> &'static str {
    if let Ok(format) = image::guess_format(data) {
        match format {
            image::ImageFormat::Png => return "image/png",
            image::ImageFormat::Jpeg => return "image/jpeg",
            image::ImageFormat::WebP => return "image/webp",
            image::ImageFormat::Gif => return "image/gif",
            _ => {}
        }
    }
    if data.starts_with(b"%PDF-") {
        return "application/pdf";
    }
    if data.starts_with(b"PK\x03\x04") {
        return "application/zip";
    }
    let ext = name.rsplit_once('.').map(|(_, e)| e.to_ascii_lowercase()).unwrap_or_default();
    if !data.contains(&0) && std::str::from_utf8(data).is_ok() {
        return match ext.as_str() {
            "md" | "markdown" => "text/markdown",
            "json" => "application/json",
            "csv" => "text/csv",
            "html" | "htm" => "text/html",
            _ => "text/plain",
        };
    }
    "application/octet-stream"
}

/// A display name the agent and the UI can show safely.
fn clean_name(name: &str) -> String {
    let base = name.rsplit(['/', '\\']).next().unwrap_or(name);
    let cleaned: String = base.chars().filter(|c| !c.is_control()).take(120).collect();
    let cleaned = cleaned.trim();
    if cleaned.is_empty() { "attachment".into() } else { cleaned.to_owned() }
}

/// Validate and orient before measuring; the stored bytes retain their original EXIF.
fn decode_image(data: &[u8]) -> Result<image::DynamicImage> {
    use image::{ImageDecoder, ImageReader};
    let mut decoder = ImageReader::new(std::io::Cursor::new(data))
        .with_guessed_format()?
        .into_decoder()
        .context("unsupported image")?;
    let (w, h) = decoder.dimensions();
    ensure!(u64::from(w) * u64::from(h) <= 48_000_000, "Image dimensions too large");
    let orientation = decoder.orientation().unwrap_or(image::metadata::Orientation::NoTransforms);
    let mut img = image::DynamicImage::from_decoder(decoder).context("could not read the image")?;
    img.apply_orientation(orientation);
    Ok(img)
}

fn prepare_image(data: &[u8]) -> Result<(Vec<u8>, &'static str, u32, u32)> {
    let mut img = decode_image(data)?;
    if img.width().max(img.height()) > MAX_IMAGE_EDGE {
        img = img.resize(MAX_IMAGE_EDGE, MAX_IMAGE_EDGE, image::imageops::FilterType::Lanczos3);
    }
    let (w, h) = (img.width(), img.height());
    let mut out = std::io::Cursor::new(Vec::new());
    let mime = if img.color().has_alpha() {
        img.write_to(&mut out, image::ImageFormat::Png)?;
        "image/png"
    } else {
        let rgb = image::DynamicImage::ImageRgb8(img.to_rgb8());
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 85).encode_image(&rgb)?;
        "image/jpeg"
    };
    Ok((out.into_inner(), mime, w, h))
}

fn row_to(r: &sqlx::any::AnyRow) -> Result<Attachment> {
    Ok(Attachment {
        id: r.get::<String, _>("id").parse()?,
        name: r.get("name"),
        mime: r.get("mime"),
        size: r.get::<i64, _>("size") as u64,
        metadata: serde_json::from_str(r.try_get("metadata")?)?,
    })
}

impl Attachments {
    pub fn new(db: Db, store: Arc<dyn ObjectStore>) -> Self {
        Self { db, store }
    }

    pub async fn model_image(&self, id: Uuid) -> Result<(Vec<u8>, &'static str, u32, u32)> {
        let original = self.bytes(id).await?;
        tokio::task::spawn_blocking(move || prepare_image(&original)).await?
    }

    pub async fn upload(&self, name: &str, data: Vec<u8>) -> Result<Attachment> {
        ensure!(!data.is_empty(), "The file is empty.");
        let name = clean_name(name);
        let mime = sniff(&name, &data);
        let (bytes, width, height) = if mime.starts_with("image/") {
            ensure!(data.len() <= MAX_IMAGE_BYTES, "Images can be at most {} MB.", MAX_IMAGE_BYTES >> 20);
            tokio::task::spawn_blocking(move || {
                let img = decode_image(&data)?;
                Ok::<_, anyhow::Error>((data, Some(img.width()), Some(img.height())))
            })
            .await??
        } else {
            ensure!(data.len() <= MAX_FILE_BYTES, "Files can be at most {} MB.", MAX_FILE_BYTES >> 20);
            (data, None, None)
        };
        self.store_file(None, name, mime, bytes, AttachmentMetadata { width, height }).await
    }

    /// Deliver a snapshot, never the resized model input used for user uploads.
    pub async fn deliver(&self, conversation: Uuid, name: &str, data: Vec<u8>) -> Result<Attachment> {
        ensure!(data.len() <= MAX_FILE_BYTES, "File exceeds attachment limit");
        let name = clean_name(name);
        let mime = sniff(&name, &data);
        let mut metadata = AttachmentMetadata::default();
        if mime.starts_with("image/")
            && let Ok((w, h)) =
                image::ImageReader::new(std::io::Cursor::new(&data)).with_guessed_format()?.into_dimensions()
            && u64::from(w) * u64::from(h) <= 48_000_000
        {
            metadata.width = Some(w);
            metadata.height = Some(h);
        }
        self.store_file(Some(conversation), name, mime, data, metadata).await
    }

    async fn store_file(
        &self,
        conversation: Option<Uuid>,
        name: String,
        mime: &str,
        bytes: Vec<u8>,
        metadata: AttachmentMetadata,
    ) -> Result<Attachment> {
        let a =
            Attachment { id: Uuid::new_v4(), name, mime: mime.into(), size: bytes.len() as u64, metadata };
        self.store.put(&key(a.id), bytes.into()).await.context("could not store the file")?;
        let result = sqlx::query(
            "INSERT INTO attachments (id, name, mime, size, metadata, origin, created_at, conversation_id) \
             VALUES ($1, $2, $3, $4, $5, $6, $7, $8)",
        )
        .bind(a.id.to_string())
        .bind(&a.name)
        .bind(&a.mime)
        .bind(a.size as i64)
        .bind(serde_json::to_string(&a.metadata)?)
        .bind(if conversation.is_some() { "assistant" } else { "user" })
        .bind(crate::chat::now() as i64)
        .bind(conversation.map(|id| id.to_string()))
        .execute(&self.db.pool)
        .await;
        if let Err(err) = result {
            let _ = self.store.delete(&key(a.id)).await;
            return Err(err.into());
        }
        Ok(a)
    }

    /// Independent object and ownership so deleting either chat is safe.
    pub async fn duplicate(&self, source: Uuid, target: Uuid, id: Uuid) -> Result<Attachment> {
        let mut file = self.get(source, id).await?;
        file.id = Uuid::new_v4();
        self.store.copy(&key(id), &key(file.id)).await?;
        let result = sqlx::query("INSERT INTO attachments (id,conversation_id,name,mime,size,metadata,origin,created_at) \
            SELECT $1,$2,name,mime,size,metadata,origin,$3 FROM attachments WHERE id = $4 AND conversation_id = $5 RETURNING id")
            .bind(file.id.to_string()).bind(target.to_string()).bind(crate::chat::now() as i64)
            .bind(id.to_string()).bind(source.to_string()).fetch_one(&self.db.pool).await;
        if let Err(error) = result {
            let _ = self.store.delete(&key(file.id)).await;
            return Err(error.into());
        }
        Ok(file)
    }

    /// Binds pending uploads to `conversation`, in the order given. Fails
    /// without binding any when one is unknown, already sent, or too many.
    pub async fn claim(&self, conversation: Uuid, ids: &[Uuid]) -> Result<Vec<Attachment>> {
        if ids.is_empty() {
            return Ok(vec![]);
        }
        ensure!(ids.len() <= MAX_ATTACHMENTS, "Send at most {MAX_ATTACHMENTS} attachments at once.");
        let mut unique = ids.to_vec();
        unique.sort();
        unique.dedup();
        ensure!(unique.len() == ids.len(), "An attachment was listed twice.");
        let mut tx = self.db.pool.begin().await?;
        let mut out = Vec::with_capacity(ids.len());
        for id in ids {
            let row = sqlx::query("UPDATE attachments SET conversation_id = $1 WHERE id = $2 AND conversation_id IS NULL RETURNING *")
                .bind(conversation.to_string()).bind(id.to_string()).fetch_optional(&mut *tx).await?
                .context("An attachment is no longer available. Attach it again.")?;
            out.push(row_to(&row)?);
        }
        tx.commit().await?;
        Ok(out)
    }

    pub async fn release(&self, conversation: Uuid, ids: &[Uuid]) -> Result<()> {
        for id in ids {
            sqlx::query(
                "UPDATE attachments SET conversation_id = NULL WHERE id = $1 AND conversation_id = $2",
            )
            .bind(id.to_string())
            .bind(conversation.to_string())
            .execute(&self.db.pool)
            .await?;
        }
        Ok(())
    }
    /// Metadata of an attachment in `conversation`.
    pub async fn get(&self, conversation: Uuid, id: Uuid) -> Result<Attachment> {
        let row = sqlx::query("SELECT * FROM attachments WHERE id = $1 AND conversation_id = $2")
            .bind(id.to_string())
            .bind(conversation.to_string())
            .fetch_optional(&self.db.pool)
            .await?
            .context("no such attachment in this conversation")?;
        row_to(&row)
    }

    /// Metadata of a pending upload or of an attachment of any conversation.
    /// Only for the signed-in user, who owns all of them.
    pub async fn find(&self, id: Uuid) -> Result<Option<Attachment>> {
        let row = sqlx::query("SELECT * FROM attachments WHERE id = $1")
            .bind(id.to_string())
            .fetch_optional(&self.db.pool)
            .await?;
        row.as_ref().map(row_to).transpose()
    }

    pub async fn stream(
        &self,
        file: &Attachment,
        headers: &axum::http::HeaderMap,
    ) -> Result<axum::response::Response> {
        let mime = if file.is_image() { file.mime.as_str() } else { "application/octet-stream" };
        crate::file_response::serve(&*self.store, &key(file.id), headers, mime).await
    }

    pub async fn bytes(&self, id: Uuid) -> Result<Vec<u8>> {
        let data = self.store.get(&key(id)).await.context("attachment unavailable")?;
        Ok(data.bytes().await?.to_vec())
    }

    /// Removes a pending upload (the user took it off the message).
    pub async fn discard(&self, id: Uuid) -> Result<bool> {
        let done = sqlx::query("DELETE FROM attachments WHERE id = $1 AND conversation_id IS NULL")
            .bind(id.to_string())
            .execute(&self.db.pool)
            .await?
            .rows_affected()
            > 0;
        if done {
            let _ = self.store.delete(&key(id)).await;
        }
        Ok(done)
    }

    /// Deletes every attachment of a conversation.
    pub async fn delete_conversation(&self, conversation: Uuid) -> Result<()> {
        let rows = sqlx::query("SELECT id FROM attachments WHERE conversation_id = $1")
            .bind(conversation.to_string())
            .fetch_all(&self.db.pool)
            .await?;
        sqlx::query("DELETE FROM attachments WHERE conversation_id = $1")
            .bind(conversation.to_string())
            .execute(&self.db.pool)
            .await?;
        for r in rows {
            if let Ok(id) = r.get::<String, _>("id").parse() {
                let _ = self.store.delete(&key(id)).await;
            }
        }
        Ok(())
    }

    /// Removes uploads that were never sent.
    pub async fn expire(&self) -> Result<usize> {
        let cutoff = crate::chat::now().saturating_sub(PENDING_TTL) as i64;
        let rows =
            sqlx::query("SELECT id FROM attachments WHERE conversation_id IS NULL AND created_at < $1")
                .bind(cutoff)
                .fetch_all(&self.db.pool)
                .await?;
        for r in &rows {
            if let Ok(id) = r.get::<String, _>("id").parse::<Uuid>() {
                self.discard(id).await?;
            }
        }
        Ok(rows.len())
    }

    /// Text of a non-image attachment for the agent, from character `offset`.
    pub async fn read_text(&self, conversation: Uuid, id: Uuid, offset: usize) -> Result<String> {
        let a = self.get(conversation, id).await?;
        if a.is_image() {
            bail!("{} is an image; it is shown to you with the message.", a.name);
        }
        let data = self.bytes(id).await?;
        let text = match a.mime.as_str() {
            "application/pdf" => {
                bail!(
                    "{} is a PDF. Copy it into an environment and convert it there, for example with pdftotext.",
                    a.name
                )
            }
            m if m.starts_with("text/") || m == "application/json" => {
                String::from_utf8_lossy(&data).into_owned()
            }
            _ => bail!(
                "{} is a binary file ({}, {} bytes). Copy it into an environment to work with it.",
                a.name,
                a.mime,
                a.size
            ),
        };
        let total = text.chars().count();
        let part: String = text.chars().skip(offset).take(MAX_READ_CHARS).collect();
        let end = offset + part.chars().count();
        Ok(if end < total {
            format!("{part}\n\n[characters {offset}-{end} of {total}; call again with offset {end} for more]")
        } else {
            part
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn png(w: u32, h: u32, alpha: bool) -> Vec<u8> {
        let img = if alpha {
            image::DynamicImage::ImageRgba8(image::RgbaImage::new(w, h))
        } else {
            image::DynamicImage::ImageRgb8(image::RgbImage::new(w, h))
        };
        let mut out = std::io::Cursor::new(Vec::new());
        img.write_to(&mut out, image::ImageFormat::Png).unwrap();
        out.into_inner()
    }

    async fn store() -> Result<(Attachments, std::path::PathBuf)> {
        let dir = std::env::temp_dir().join(format!("unum-attach-{}", Uuid::new_v4()));
        std::fs::create_dir_all(dir.join("objects"))?;
        let db = Db::connect(&unum_proto::sqlite::url(&dir.join("core.db"))).await?;
        let store = Arc::new(object_store::local::LocalFileSystem::new_with_prefix(dir.join("objects"))?);
        Ok((Attachments::new(db, store), dir))
    }

    #[tokio::test]
    async fn images_are_bounded_and_files_kept() -> Result<()> {
        let (a, dir) = store().await?;
        let upload = png(4096, 1024, false);
        let big = a.upload("../photo.png", upload.clone()).await?;
        assert_eq!(a.bytes(big.id).await?, upload);
        let (_, mime, width, height) = a.model_image(big.id).await?;
        assert_eq!((width, height, mime), (2048, 512, "image/jpeg"));
        assert_eq!(
            (big.metadata.width, big.metadata.height, big.mime.as_str()),
            (Some(4096), Some(1024), "image/png")
        );
        assert_eq!(big.name, "photo.png");
        let original = png(4096, 32, false);
        let owner = Uuid::new_v4();
        let sent = a.deliver(owner, "original.png", original.clone()).await?;
        assert_eq!(sent.metadata.width, Some(4096));
        assert_eq!(a.get(owner, sent.id).await?, sent);
        assert_eq!(a.bytes(sent.id).await?, original);
        assert!(a.claim(Uuid::new_v4(), &[sent.id]).await.is_err());
        a.delete_conversation(owner).await?;
        assert!(a.bytes(sent.id).await.is_err());
        let clear = a.upload("icon.png", png(16, 16, true)).await?;
        assert_eq!(clear.mime, "image/png");
        assert!(a.upload("fake.png", b"\x89PNG\r\n\x1a\nnot really".to_vec()).await.is_err());
        let text = a.upload("notes.md", "# 제목\n".repeat(10_000).into_bytes()).await?;
        assert_eq!((text.mime.as_str(), text.metadata.width), ("text/markdown", None));

        let conv = Uuid::new_v4();
        assert!(a.claim(conv, &[big.id, big.id]).await.is_err());
        let claimed = a.claim(conv, &[text.id, big.id]).await?;
        assert_eq!(claimed[0].id, text.id);
        let pending = a.upload("draft.txt", b"draft".to_vec()).await?;
        assert!(a.claim(conv, &[pending.id, big.id]).await.is_err());
        let (left, right) = (Uuid::new_v4(), Uuid::new_v4());
        let ids = [pending.id];
        let (l, r) = tokio::join!(a.claim(left, &ids), a.claim(right, &ids));
        assert_ne!(l.is_ok(), r.is_ok());
        let owner = if l.is_ok() { left } else { right };
        a.release(owner, &ids).await?;
        sqlx::query("UPDATE attachments SET created_at = 0 WHERE id = $1")
            .bind(pending.id.to_string())
            .execute(&a.db.pool)
            .await?;
        assert_eq!(a.expire().await?, 1);
        assert!(a.bytes(pending.id).await.is_err());
        // Sent once only.
        assert!(a.claim(Uuid::new_v4(), &[big.id]).await.is_err());
        let first = a.read_text(conv, text.id, 0).await?;
        assert!(first.contains("call again with offset 24000"));
        assert!(a.read_text(conv, big.id, 0).await.is_err());
        assert!(a.read_text(Uuid::new_v4(), text.id, 0).await.is_err());

        assert!(a.discard(clear.id).await?);
        assert!(!a.discard(big.id).await?);
        let branch = Uuid::new_v4();
        let copy = a.duplicate(conv, branch, text.id).await?;
        assert_ne!(copy.id, text.id);
        assert!(a.get(conv, copy.id).await.is_err());
        a.delete_conversation(conv).await?;
        assert_eq!(a.read_text(branch, copy.id, 0).await?, first);
        a.delete_conversation(branch).await?;
        assert!(a.find(big.id).await?.is_none());
        assert!(a.bytes(big.id).await.is_err());
        let _ = std::fs::remove_dir_all(dir);
        Ok(())
    }
}
