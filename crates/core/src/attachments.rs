//! Files exchanged in chat, including agent-created snapshots.
//!
//! An upload is stored at once (bytes in object storage, metadata in the
//! database) and stays pending until a message names it; sending binds it to
//! that conversation for agent access. Files outlive the chat. Pending
//! uploads older than [`PENDING_TTL`] are removed.
//!
//! Store one authoritative original. Derive bounded, oriented model input
//! at inference and cache a separate, disposable thumbnail for the client.
mod thumbnail;
mod waveform;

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
/// Most text `file_read` returns in one call.
pub const MAX_READ_CHARS: usize = 24_000;

pub struct Attachments {
    db: Db,
    store: Arc<dyn ObjectStore>,
    thumbnails: thumbnail::Cache,
}

pub(crate) fn key(id: Uuid) -> Path {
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
        Self { db, store, thumbnails: thumbnail::Cache::new() }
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
        self.store_file("user", name, mime, bytes, AttachmentMetadata { width, height, removal: None }).await
    }

    /// Deliver a snapshot, never the resized model input used for user uploads.
    pub async fn stage(&self, name: &str, data: Vec<u8>) -> Result<Attachment> {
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
        self.store_file("assistant", name, mime, data, metadata).await
    }

    async fn store_file(
        &self,
        origin: &str,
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
        .bind(origin)
        .bind(crate::chat::now() as i64)
        .bind(None::<String>)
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
            SELECT $1,$2,name,mime,size,metadata,origin,$3 FROM attachments WHERE id = $4 AND conversation_id = $5 AND removal='' RETURNING id")
            .bind(file.id.to_string()).bind(target.to_string()).bind(crate::chat::now() as i64)
            .bind(id.to_string()).bind(source.to_string()).fetch_one(&self.db.pool).await;
        if let Err(error) = result {
            let _ = self.store.delete(&key(file.id)).await;
            return Err(error.into());
        }
        self.db.changed("files");
        Ok(file)
    }

    /// Binds pending uploads to `conversation`, in the order given. Fails
    /// without binding any when one is unknown, already sent, or too many.
    pub async fn claim(&self, conversation: Uuid, ids: &[Uuid]) -> Result<Vec<Attachment>> {
        if ids.is_empty() {
            return Ok(vec![]);
        }
        let mut tx = self.db.pool.begin().await?;
        let out = Self::reserve(&mut tx, conversation, ids, false).await?;
        tx.commit().await?;
        self.db.changed("files");
        Ok(out)
    }

    pub(crate) async fn reserve(
        conn: &mut sqlx::AnyConnection,
        conversation: Uuid,
        ids: &[Uuid],
        queued: bool,
    ) -> Result<Vec<Attachment>> {
        ensure!(ids.len() <= MAX_ATTACHMENTS, "Send at most {MAX_ATTACHMENTS} attachments at once.");
        let mut unique = ids.to_vec();
        unique.sort();
        unique.dedup();
        ensure!(unique.len() == ids.len(), "An attachment was listed twice.");
        let mut out = Vec::with_capacity(ids.len());
        for id in ids {
            let row = sqlx::query("UPDATE attachments SET conversation_id = $1, created_at = $3, queued_for = $4 WHERE id = $2 AND conversation_id IS NULL AND queued_for IS NULL AND origin='user' AND removal='' RETURNING *")
                .bind((!queued).then(|| conversation.to_string())).bind(id.to_string()).bind(crate::chat::now() as i64).bind(queued.then(|| conversation.to_string())).fetch_optional(&mut *conn).await?
                .context("An attachment is no longer available. Attach it again.")?;
            out.push(row_to(&row)?);
        }
        Ok(out)
    }

    pub async fn release(&self, conversation: Uuid, ids: &[Uuid]) -> Result<()> {
        for id in ids {
            if sqlx::query(
                "UPDATE attachments SET conversation_id = NULL WHERE id = $1 AND conversation_id = $2",
            )
            .bind(id.to_string())
            .bind(conversation.to_string())
            .execute(&self.db.pool)
            .await?
            .rows_affected()
                > 0
            {
                self.db.changed("files");
            }
        }
        Ok(())
    }
    /// Metadata of an attachment in `conversation`.
    pub async fn get(&self, conversation: Uuid, id: Uuid) -> Result<Attachment> {
        let row =
            sqlx::query("SELECT * FROM attachments WHERE id = $1 AND conversation_id = $2 AND removal = ''")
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
        let row = sqlx::query("SELECT * FROM attachments WHERE id = $1 AND removal = ''")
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
        let done = sqlx::query("UPDATE attachments SET removal='discarded' WHERE id=$1 AND conversation_id IS NULL AND queued_for IS NULL AND removal=''")
            .bind(id.to_string())
            .execute(&self.db.pool)
            .await?
            .rows_affected() > 0;
        if done {
            self.purge(id).await?;
        }
        Ok(done)
    }

    /// Roll back copies made for a failed branch, never normal chat deletion.
    pub async fn delete_conversation(&self, conversation: Uuid) -> Result<()> {
        let ids: Vec<String> = sqlx::query_scalar(
            "UPDATE attachments SET removal='discarded',purged=0 WHERE conversation_id=$1 RETURNING id",
        )
        .bind(conversation.to_string())
        .fetch_all(&self.db.pool)
        .await?;
        if !ids.is_empty() {
            self.db.changed("files");
        }
        for id in ids {
            self.purge(id.parse()?).await?;
        }
        Ok(())
    }

    pub async fn mark_removed(
        &self,
        chat: Uuid,
        items: &mut [unum_proto::client::TranscriptItem],
    ) -> Result<()> {
        use unum_proto::client::TranscriptItem;
        let mut removed = std::collections::HashMap::new();
        for row in sqlx::query("SELECT id, removal FROM attachments WHERE conversation_id=$1 AND removal<>''")
            .bind(chat.to_string())
            .fetch_all(&self.db.pool)
            .await?
        {
            removed.insert(row.get::<String, _>("id").parse::<Uuid>()?, row.get::<String, _>("removal"));
        }
        for item in items {
            let files = match item {
                TranscriptItem::AssistantAttachment { file } => std::slice::from_mut(file),
                TranscriptItem::User { attachments, .. } => attachments.as_mut_slice(),
                _ => continue,
            };
            for file in files {
                if let Some(reason) = removed.get(&file.id) {
                    file.metadata.removal = Some(reason.clone());
                }
            }
        }
        Ok(())
    }

    pub async fn days(&self) -> Result<i64> {
        Ok(sqlx::query_scalar("SELECT days FROM file_retention WHERE singleton=1")
            .fetch_one(&self.db.pool)
            .await?)
    }

    pub async fn set_days(&self, days: i64) -> Result<()> {
        ensure!(matches!(days, 0 | 7 | 30 | 90 | 180 | 365), "invalid retention period");
        if sqlx::query("UPDATE file_retention SET days=$1 WHERE singleton=1 AND days<>$1")
            .bind(days)
            .execute(&self.db.pool)
            .await?
            .rows_affected()
            > 0
        {
            self.db.changed("files");
        }
        Ok(())
    }

    pub async fn keep(&self, id: Uuid, kept: bool) -> Result<()> {
        sqlx::query("UPDATE attachments SET kept=$1 WHERE id=$2 AND removal='' AND conversation_id IS NOT NULL RETURNING id")
            .bind(i64::from(kept)).bind(id.to_string()).fetch_one(&self.db.pool).await?;
        self.db.changed("files");
        Ok(())
    }

    pub async fn list(&self, conversation: Uuid) -> Result<Vec<Attachment>> {
        sqlx::query(
            "SELECT * FROM attachments WHERE conversation_id=$1 AND removal='' ORDER BY created_at DESC",
        )
        .bind(conversation.to_string())
        .fetch_all(&self.db.pool)
        .await?
        .iter()
        .map(row_to)
        .collect()
    }

    /// Publish the transfer in the same transaction as the transcript. Unpublished
    /// snapshots stay pending and are swept like abandoned uploads.
    pub async fn publish(db: &mut sqlx::AnyConnection, conversation: Uuid, id: Uuid) -> Result<()> {
        let now = crate::chat::now() as i64;
        let fresh=sqlx::query("UPDATE attachments SET conversation_id=$1,created_at=$2 WHERE id=$3 AND conversation_id IS NULL AND queued_for IS NULL AND origin='assistant' AND removal=''")
            .bind(conversation.to_string()).bind(now).bind(id.to_string()).execute(&mut *db).await?;
        if fresh.rows_affected() == 0 {
            sqlx::query("INSERT INTO file_resends (id,file_id,conversation_id,sent_at) SELECT $1,id,conversation_id,$2 FROM attachments WHERE id=$3 AND conversation_id=$4 AND removal='' RETURNING id")
                .bind(Uuid::new_v4().to_string()).bind(now).bind(id.to_string()).bind(conversation.to_string()).fetch_one(&mut *db).await?;
        }
        Ok(())
    }

    #[cfg(test)]
    async fn deliver(&self, chat: Uuid, name: &str, bytes: Vec<u8>) -> Result<Attachment> {
        let file = self.stage(name, bytes).await?;
        Self::publish(&mut *self.db.pool.acquire().await?, chat, file.id).await?;
        Ok(file)
    }

    pub async fn timeline(&self) -> Result<unum_proto::client::FileTimeline> {
        use unum_proto::client::{FileTimeline, FileTransfer};
        let days = self.days().await?;
        let totals = sqlx::query("SELECT COUNT(*) AS n, CAST(COALESCE(SUM(size),0) AS BIGINT) AS bytes FROM attachments WHERE conversation_id IS NOT NULL AND removal=''")
            .fetch_one(&self.db.pool).await?;
        let rows = sqlx::query(
            "SELECT a.*, t.origin AS direction, t.sent_at, c.title AS chat_title,
            MAX(t.sent_at) OVER (PARTITION BY a.id) AS latest
            FROM file_transfers t JOIN attachments a ON a.id=t.file_id
            LEFT JOIN conversations c ON t.conversation_id=c.id
            WHERE a.removal='' ORDER BY t.sent_at DESC,t.transfer_id DESC",
        )
        .fetch_all(&self.db.pool)
        .await?;
        let mut transfers = Vec::with_capacity(rows.len());
        for row in rows {
            let kept = row.get::<i64, _>("kept") != 0;
            transfers.push(FileTransfer {
                file: row_to(&row)?,
                conversation: row.get("conversation_id"),
                title: row.try_get("chat_title")?,
                received: row.get::<String, _>("direction") == "assistant",
                sent_at: row.get("sent_at"),
                kept,
                expires_at: (days > 0 && !kept).then(|| row.get::<i64, _>("latest") + days * 86400),
            });
        }
        Ok(FileTimeline { days, count: totals.get("n"), bytes: totals.get("bytes"), transfers })
    }

    // Tombstone first: references in chat history survive, failed object deletes retry.
    pub async fn remove(&self, id: Uuid) -> Result<()> {
        sqlx::query("UPDATE attachments SET removal='deleted' WHERE id=$1 AND conversation_id IS NOT NULL AND removal='' RETURNING id")
            .bind(id.to_string()).fetch_one(&self.db.pool).await?;
        self.db.changed("files");
        self.purge(id).await
    }

    async fn purge(&self, id: Uuid) -> Result<()> {
        // A disconnected request may still be writing a thumbnail. Serialize
        // deletion with publication, and retry both objects on any failure.
        let _guard = self.thumbnails.writer.lock().await;
        for path in [key(id), thumbnail::key(id)] {
            match self.store.delete(&path).await {
                Ok(()) | Err(object_store::Error::NotFound { .. }) => (),
                Err(e) => return Err(e.into()),
            }
        }
        // Pending and rolled-back files have no transcript references.
        sqlx::query("DELETE FROM attachments WHERE id=$1 AND removal='discarded'")
            .bind(id.to_string())
            .execute(&self.db.pool)
            .await?;
        sqlx::query("UPDATE attachments SET purged=1 WHERE id=$1 AND removal IN ('deleted','expired')")
            .bind(id.to_string())
            .execute(&self.db.pool)
            .await?;
        Ok(())
    }

    async fn expire_sent(&self) -> Result<()> {
        let days = self.days().await?;
        if days > 0 {
            let expired = sqlx::query(
                "UPDATE attachments SET removal='expired' WHERE conversation_id IS NOT NULL
                AND kept=0 AND removal='' AND created_at <= $1
                AND NOT EXISTS (SELECT 1 FROM file_resends WHERE file_id=attachments.id AND sent_at > $1)
                AND EXISTS (SELECT 1 FROM file_retention WHERE days=$2)",
            )
            .bind(crate::chat::now() as i64 - days * 86400)
            .bind(days)
            .execute(&self.db.pool)
            .await?
            .rows_affected();
            if expired > 0 {
                self.db.changed("files");
            }
        }
        let pending: Vec<String> =
            sqlx::query_scalar("SELECT id FROM attachments WHERE removal<>'' AND purged=0")
                .fetch_all(&self.db.pool)
                .await?;
        for id in pending {
            if let Err(error) = self.purge(id.parse()?).await {
                tracing::warn!(%error,"file cleanup will retry");
            }
        }
        Ok(())
    }

    /// Removes uploads that were never sent and expires delivered files.
    pub async fn expire(&self) -> Result<usize> {
        self.expire_sent().await?;
        let cutoff = crate::chat::now().saturating_sub(PENDING_TTL) as i64;
        let rows = sqlx::query(
            "SELECT id FROM attachments WHERE conversation_id IS NULL AND queued_for IS NULL AND removal='' AND created_at < $1",
        )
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
    async fn thumbnail_survives_reopen_but_never_outlives_access() -> Result<()> {
        let (a, dir) = store().await?;
        let original = png(640, 240, true);
        let file = a.upload("file.txt", original.clone()).await?;
        let id = file.id;
        let (first, second) = tokio::try_join!(a.thumbnail(id), a.thumbnail(id))?;
        assert_eq!(first, second);
        let decoded = image::load_from_memory(&first)?;
        assert_eq!((decoded.width(), decoded.height()), (320, 120));
        assert_eq!(decoded.to_rgba8().get_pixel(0, 0)[3], 0);
        assert_eq!(a.bytes(id).await?, original);
        assert_eq!(a.store.get(&thumbnail::key(id)).await?.bytes().await?, first);
        // Simulate a missing original to prove a freshly opened store hits the cache.
        a.store.delete(&key(id)).await?;
        a.db.pool.close().await;
        drop(a);
        let db = Db::connect(&unum_proto::sqlite::url(&dir.join("core.db"))).await?;
        let a = Attachments::new(
            db,
            Arc::new(object_store::local::LocalFileSystem::new_with_prefix(dir.join("objects"))?),
        );
        assert_eq!(a.thumbnail(id).await?, first);
        assert!(a.discard(id).await?);
        assert!(a.store.head(&thumbnail::key(id)).await.is_err());
        // An orphaned cache key alone never grants access.
        a.store.put(&thumbnail::key(id), first.into()).await?;
        assert!(a.thumbnail(id).await.is_err());
        let _ = std::fs::remove_dir_all(dir);
        Ok(())
    }

    #[tokio::test]
    async fn thumbnail_cleanup_covers_retention_branch_and_removed_files() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let a = Attachments::new(db, Arc::new(object_store::memory::InMemory::new()));
        let chat = Uuid::new_v4();
        let branch = Uuid::new_v4();
        let image = png(18, 12, false);
        let pending = a.upload("pending.png", image.clone()).await?.id;
        let sent = a.deliver(chat, "sent.png", image.clone()).await?.id;
        let kept = a.deliver(chat, "kept.png", image).await?.id;
        let copy = a.duplicate(chat, branch, sent).await?.id;
        for id in [pending, sent, kept, copy] {
            let png = a.thumbnail(id).await?;
            assert_eq!(image::load_from_memory(&png)?.width(), 18);
        }
        a.delete_conversation(branch).await?;
        assert!(a.store.head(&thumbnail::key(copy)).await.is_err());
        a.keep(kept, true).await?;
        a.set_days(7).await?;
        sqlx::query("UPDATE attachments SET created_at=0").execute(&a.db.pool).await?;
        assert_eq!(a.expire().await?, 1);
        assert!(a.store.head(&thumbnail::key(kept)).await.is_ok());
        a.remove(kept).await?;
        for id in [pending, sent, kept, copy] {
            assert!(a.thumbnail(id).await.is_err());
            assert!(a.store.head(&thumbnail::key(id)).await.is_err());
            assert!(a.store.head(&key(id)).await.is_err());
        }
        Ok(())
    }

    #[tokio::test]
    async fn thumbnail_purge_retries_and_blocks_claim_while_discarding() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let a = Attachments::new(db, Arc::new(object_store::memory::InMemory::new()));
        let id = a.upload("pending.png", png(16, 16, false)).await?.id;
        a.thumbnail(id).await?;
        let guard = a.thumbnails.writer.lock().await;
        // Stop at the purge boundary. Discard should first revoke access,
        // even when the cleanup operation is subsequently cancelled.
        let discard = async {
            let pending = a.discard(id);
            tokio::pin!(pending);
            tokio::select! {
                _ = &mut pending => panic!("purge should wait for publication"),
                _ = async { while a.find(id).await.unwrap().is_some() { tokio::task::yield_now().await; } } => (),
            }
        };
        tokio::time::timeout(std::time::Duration::from_secs(5), discard).await?;
        drop(guard);
        assert!(a.thumbnail(id).await.is_err());
        assert!(a.claim(Uuid::new_v4(), &[id]).await.is_err());
        a.expire().await?;
        assert!(a.store.head(&thumbnail::key(id)).await.is_err());
        assert!(a.store.head(&key(id)).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn timeline_counts_objects_and_expires_by_last_send() -> Result<()> {
        let (a, dir) = store().await?;
        let chat = Uuid::new_v4();
        let chats = crate::chat::Conversations::load(a.db.clone()).await?;
        let (_, mut events) = chats.sidebar.subscribe(false).await?;
        let staged = a.stage("partial.txt", b"not sent".to_vec()).await?;
        assert!(a.claim(chat, &[staged.id]).await.is_err());
        let mut tx = a.db.pool.begin().await?;
        Attachments::publish(&mut tx, chat, staged.id).await?;
        tx.rollback().await?;
        assert!(a.timeline().await?.transfers.is_empty());
        let f = a.deliver(chat, "one.txt", b"abc".to_vec()).await?;
        let g = a.deliver(chat, "one.txt", b"def".to_vec()).await?;
        a.upload("draft.txt", b"draft".to_vec()).await?;
        sqlx::query("UPDATE attachments SET created_at=0 WHERE conversation_id IS NOT NULL")
            .execute(&a.db.pool)
            .await?;
        a.expire().await?;
        assert_eq!(a.days().await?, 0);
        assert!(a.set_days(8).await.is_err());
        assert!(events.is_empty());
        a.set_days(7).await?;
        a.set_days(7).await?;
        a.keep(g.id, true).await?;
        let mut db = a.db.pool.acquire().await?;
        assert!(Attachments::publish(&mut db, Uuid::new_v4(), f.id).await.is_err());
        Attachments::publish(&mut db, chat, f.id).await?;
        drop(db);
        a.expire().await?;
        let t = a.timeline().await?;
        assert_eq!((t.count, t.bytes, t.transfers.len()), (2, 6, 3));
        assert!(t.transfers.iter().all(|x| x.title.is_none() && x.received));
        a.keep(g.id, false).await?;
        a.expire().await?;
        assert!(a.bytes(g.id).await.is_err());
        assert_eq!(a.timeline().await?.bytes, 3);
        a.remove(f.id).await?;
        assert!(a.get(chat, f.id).await.is_err());
        a.expire().await?;
        // Retention, two keep changes, expiry and removal. No events for empty expiry passes.
        for version in 1..=5 {
            assert!(
                matches!(events.try_recv()?, unum_proto::client::ActivityEvent::ResourcesChanged {resources} if resources.collections["files"] == version)
            );
        }
        assert!(events.is_empty());
        assert!(a.timeline().await?.transfers.is_empty());
        let _ = std::fs::remove_dir_all(dir);
        Ok(())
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
