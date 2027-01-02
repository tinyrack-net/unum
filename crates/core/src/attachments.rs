//! Files exchanged in chat, including agent-created snapshots.
//!
//! An upload is stored at once (bytes in object storage, metadata in the
//! database) and stays pending until a message names it; sending binds it to
//! the Files timeline for agent access. Files outlive the chat. Pending
//! uploads older than [`PENDING_TTL`] are removed. Agent drafts are kept.
//!
//! Store one authoritative original. Derive bounded, oriented model input
//! at inference and cache a separate, disposable thumbnail for the client.
mod browse;
mod edit;
mod pages;
pub(crate) use pages::{GalleryRequest, TimelineRequest};
mod stream;
pub(crate) use stream::MAX_STREAM_BYTES;
mod thumbnail;
mod waveform;

use crate::db::Db;
use anyhow::{Context, Result, bail, ensure};
use object_store::{ObjectStore, path::Path};
use sqlx::Row;
use std::sync::Arc;
use unum_proto::client::{Attachment, AttachmentMetadata, MAX_ATTACHMENTS, MAX_FILE_BYTES, MAX_IMAGE_BYTES};
use uuid::Uuid;

/// Only explicitly validated client errors may be returned to an uploader.
#[derive(Debug)]
pub(crate) struct InvalidUpload(pub String);

impl std::fmt::Display for InvalidUpload {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for InvalidUpload {}

/// Longest image edge sent to a model. Larger images cost tokens without
/// helping most models, which downscale them anyway.
pub const MAX_IMAGE_EDGE: u32 = 2048;
/// How long an upload may wait to be sent.
pub const PENDING_TTL: u64 = 24 * 60 * 60;
/// Most text `file_read` returns in one call.
pub const MAX_READ_CHARS: usize = 24_000;

pub(crate) fn browse_schema(search: bool) -> serde_json::Value {
    use serde_json::json;
    let mut schema = json!({"type":"object","additionalProperties":false,"properties":{
        "conversation_id":{"type":"string","description":"Omit for all Files transfers; current or a conversation UUID to narrow."},
        "type":{"type":"string","enum":browse::TYPES},
        "query":{"type":"string","minLength":1,"description":"Case-insensitive substring of filename, MIME, file ID or chat title. Does not read contents."},
        "offset":{"type":"integer","minimum":0,"description":"Skip this many matching transfers, newest first. Follow next_offset."},
        "limit":{"type":"integer","minimum":1,"maximum":browse::MAX_LIMIT,"default":browse::DEFAULT_LIMIT}
    }});
    if search {
        schema["required"] = json!(["query"]);
    }
    schema
}

pub struct Attachments {
    db: Db,
    store: Arc<dyn ObjectStore>,
    thumbnails: Arc<thumbnail::Cache>,
    pub(crate) media_cache: Arc<crate::media::Cache>,
    /// Screenshots for the running agent. Memory only: never a file or a row.
    pub(crate) previews: Arc<crate::media::Cache>,
}

struct Objects {
    original: Path,
    thumbnail: Path,
}

impl Objects {
    fn new(owner: Uuid, id: Uuid) -> Self {
        let prefix = format!("users/{owner}/");
        Self {
            original: Path::from(format!("{prefix}unum/attachments/{id}")),
            thumbnail: Path::from(format!("{prefix}unum/thumbnails/{id}")),
        }
    }
}

fn signature(data: &[u8]) -> Option<&'static str> {
    if let Ok(format) = image::guess_format(data) {
        match format {
            image::ImageFormat::Png => return Some("image/png"),
            image::ImageFormat::Jpeg => return Some("image/jpeg"),
            image::ImageFormat::WebP => return Some("image/webp"),
            image::ImageFormat::Gif => return Some("image/gif"),
            _ => {}
        }
    }
    if data.starts_with(b"%PDF-") {
        return Some("application/pdf");
    }
    match data {
        [b'R', b'I', b'F', b'F', _, _, _, _, b'W', b'A', b'V', b'E', ..] => return Some("audio/wav"),
        [b'f', b'L', b'a', b'C', ..] => return Some("audio/flac"),
        [b'I', b'D', b'3', ..] => return Some("audio/mpeg"),
        [0xff, b, ..] if b & 0xf6 == 0xf0 => return Some("audio/aac"),
        [0xff, b, ..] if b & 0xe6 == 0xe2 => return Some("audio/mpeg"),
        _ if data.get(4..12) == Some(b"ftypM4A ") => return Some("audio/mp4"),
        _ => {}
    }
    if data.starts_with(b"PK\x03\x04") {
        return Some("application/zip");
    }
    None
}

/// Media type from the content, then the name. Never trusts a client header.
fn sniff(name: &str, data: &[u8]) -> &'static str {
    if let Some(mime) = signature(data) {
        return mime;
    }
    if !data.contains(&0) && std::str::from_utf8(data).is_ok() {
        return text_mime(name);
    }
    "application/octet-stream"
}

fn text_mime(name: &str) -> &'static str {
    let ext = name.rsplit_once('.').map(|(_, e)| e.to_ascii_lowercase()).unwrap_or_default();
    match ext.as_str() {
        "md" | "markdown" => "text/markdown",
        "json" => "application/json",
        "csv" => "text/csv",
        "html" | "htm" => "text/html",
        _ => "text/plain",
    }
}

/// A display name the agent and the UI can show safely.
fn clean_name(name: &str) -> String {
    let base = name.rsplit(['/', '\\']).next().unwrap_or(name);
    let cleaned: String = base.chars().filter(|c| !c.is_control()).take(120).collect();
    let cleaned = cleaned.trim();
    if cleaned.is_empty() { "attachment".into() } else { cleaned.to_owned() }
}

/// Validate and orient before measuring; the stored bytes retain their original EXIF.
pub(crate) fn decode_image(data: &[u8]) -> Result<image::DynamicImage> {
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

pub(crate) fn prepare_image(data: &[u8]) -> Result<(Vec<u8>, &'static str, u32, u32)> {
    let mut img = decode_image(data)?;
    if img.width().max(img.height()) > MAX_IMAGE_EDGE {
        img = img.resize(MAX_IMAGE_EDGE, MAX_IMAGE_EDGE, image::imageops::FilterType::Lanczos3);
    }
    encode_image(img)
}

pub(crate) fn encode_image(img: image::DynamicImage) -> Result<(Vec<u8>, &'static str, u32, u32)> {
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

// Don't collect past the expected range even if a streaming store returns
// more data than it advertised. The local File reader already uses take(len).
async fn bounded_bytes(object: object_store::GetResult, len: u64) -> Result<axum::body::Bytes> {
    use futures::TryStreamExt;
    use object_store::GetResultPayload;
    ensure!(object.range == (0..len), "unexpected object range");
    let bytes = if matches!(object.payload, GetResultPayload::File(..)) {
        object.bytes().await?
    } else {
        let mut stream = object.into_stream();
        let mut data = Vec::with_capacity(len as usize);
        while let Some(chunk) = stream.try_next().await? {
            ensure!(chunk.len() <= len as usize - data.len(), "oversized object");
            data.extend_from_slice(&chunk);
        }
        data.into()
    };
    ensure!(bytes.len() as u64 == len, "incomplete object");
    Ok(bytes)
}

fn row_to(r: &sqlx::postgres::PgRow) -> Result<Attachment> {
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
        Self {
            db,
            store,
            thumbnails: Arc::new(thumbnail::Cache::new()),
            media_cache: Default::default(),
            previews: Default::default(),
        }
    }

    pub fn scoped(&self, owner: Uuid) -> Self {
        Self {
            db: self.db.scoped(owner),
            store: self.store.clone(),
            thumbnails: self.thumbnails.clone(),
            media_cache: self.media_cache.clone(),
            previews: self.previews.clone(),
        }
    }

    async fn objects(&self, id: Uuid, purging: bool) -> Result<Objects> {
        let sql = if purging {
            "SELECT legacy_object FROM attachments WHERE owner_id=$1 AND id=$2 AND removal<>''"
        } else {
            "SELECT legacy_object FROM attachments WHERE owner_id=$1 AND id=$2 AND removal=''"
        };
        let legacy: i64 = sqlx::query_scalar(sql)
            .bind(self.db.owner.to_string())
            .bind(id.to_string())
            .fetch_one(&self.db.pool)
            .await?;
        anyhow::ensure!(legacy == 0, "attachment requires offline object cutover");
        Ok(Objects::new(self.db.owner, id))
    }

    pub(crate) async fn key(&self, id: Uuid) -> Result<Path> {
        Ok(self.objects(id, false).await?.original)
    }

    pub async fn model_image(&self, id: Uuid) -> Result<(Vec<u8>, &'static str, u32, u32)> {
        let original = self.bytes(id).await?;
        tokio::task::spawn_blocking(move || prepare_image(&original)).await?
    }

    pub async fn upload(&self, name: &str, data: Vec<u8>) -> Result<Attachment> {
        ensure!(!data.is_empty(), InvalidUpload("The file is empty.".into()));
        let name = clean_name(name);
        let mime = sniff(&name, &data);
        let (bytes, width, height) = if mime.starts_with("image/") {
            ensure!(
                data.len() <= MAX_IMAGE_BYTES,
                InvalidUpload(format!("Images can be at most {} MB.", MAX_IMAGE_BYTES >> 20))
            );
            tokio::task::spawn_blocking(move || {
                let img = decode_image(&data).map_err(|e| InvalidUpload(e.to_string()))?;
                Ok::<_, anyhow::Error>((data, Some(img.width()), Some(img.height())))
            })
            .await??
        } else {
            ensure!(
                data.len() <= MAX_FILE_BYTES,
                InvalidUpload(format!("Files can be at most {} MB.", MAX_FILE_BYTES >> 20))
            );
            (data, None, None)
        };
        self.store_file("user", None, name, mime, bytes, AttachmentMetadata { width, height, removal: None })
            .await
    }

    /// Deliver a snapshot, never the resized model input used for user uploads.
    pub async fn stage(&self, name: &str, data: Vec<u8>) -> Result<Attachment> {
        self.stage_snapshot(None, name, data).await
    }

    /// An unsent file the agent can use by ID from any of the owner's chats.
    /// `authored` is only for text written entirely by the agent.
    pub(crate) async fn stage_draft(&self, name: &str, data: Vec<u8>, authored: bool) -> Result<Attachment> {
        self.stage_snapshot(Some(authored), name, data).await
    }

    async fn stage_snapshot(&self, draft: Option<bool>, name: &str, data: Vec<u8>) -> Result<Attachment> {
        ensure!(data.len() <= MAX_FILE_BYTES, "File exceeds attachment limit");
        let name = clean_name(name);
        let mime = sniff(&name, &data);
        let metadata = Self::snapshot_metadata(mime, &data)?;
        self.store_file("assistant", draft, name, mime, data, metadata).await
    }

    fn snapshot_metadata(mime: &str, data: &[u8]) -> Result<AttachmentMetadata> {
        let mut metadata = AttachmentMetadata::default();
        if mime.starts_with("image/")
            && let Ok((w, h)) =
                image::ImageReader::new(std::io::Cursor::new(data)).with_guessed_format()?.into_dimensions()
            && u64::from(w) * u64::from(h) <= 48_000_000
        {
            metadata.width = Some(w);
            metadata.height = Some(h);
        }
        Ok(metadata)
    }

    async fn store_file(
        &self,
        origin: &str,
        draft: Option<bool>,
        name: String,
        mime: &str,
        bytes: Vec<u8>,
        metadata: AttachmentMetadata,
    ) -> Result<Attachment> {
        let a =
            Attachment { id: Uuid::new_v4(), name, mime: mime.into(), size: bytes.len() as u64, metadata };
        let path = Objects::new(self.db.owner, a.id).original;
        self.store.put(&path, bytes.into()).await.context("could not store the file")?;
        self.record_file(origin, draft, a, path).await
    }

    async fn record_file(
        &self,
        origin: &str,
        draft: Option<bool>,
        a: Attachment,
        path: Path,
    ) -> Result<Attachment> {
        let result = sqlx::query(
            "INSERT INTO attachments (id, name, mime, size, metadata, origin, created_at, owner_id, draft, authored) \
             VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)",
        )
        .bind(a.id.to_string())
        .bind(&a.name)
        .bind(&a.mime)
        .bind(a.size as i64)
        .bind(serde_json::to_string(&a.metadata)?)
        .bind(origin)
        .bind(crate::chat::now() as i64)
        .bind(self.db.owner.to_string())
        .bind(i64::from(draft.is_some()))
        .bind(i64::from(draft == Some(true)))
        .execute(&self.db.pool)
        .await;
        if let Err(err) = result {
            let _ = self.store.delete(&path).await;
            return Err(err.into());
        }
        Ok(a)
    }

    /// Inherit only files visible at the fork point, never another chat's files.
    /// Removed files retain their tombstone without becoming readable again.
    pub(crate) async fn inherit(
        conn: &mut sqlx::PgConnection,
        owner: Uuid,
        source: Uuid,
        target: Uuid,
        ids: &[Uuid],
    ) -> Result<()> {
        for batch in ids.chunks(500) {
            let params = (4..batch.len() + 4).map(|n| format!("${n}")).collect::<Vec<_>>().join(",");
            let sql = format!("INSERT INTO conversation_files (conversation_id,file_id,owner_id)
                SELECT $1,file_id,owner_id FROM conversation_file_access WHERE conversation_id=$2 AND owner_id=$3 AND file_id IN ({params})");
            let mut query = sqlx::query(sqlx::AssertSqlSafe(sql))
                .bind(target.to_string())
                .bind(source.to_string())
                .bind(owner.to_string());
            for id in batch {
                query = query.bind(id.to_string());
            }
            ensure!(
                query.execute(&mut *conn).await?.rows_affected() == batch.len() as u64,
                "Missing source attachment"
            );
        }
        Ok(())
    }

    /// Binds pending uploads to `conversation`, in the order given. Fails
    /// without binding any when one is unknown, already sent, or too many.
    #[cfg(test)]
    pub async fn claim(&self, conversation: Uuid, ids: &[Uuid]) -> Result<Vec<Attachment>> {
        if ids.is_empty() {
            return Ok(vec![]);
        }
        let mut tx = self.db.pool.begin().await?;
        let out = Self::reserve(&mut tx, self.db.owner, conversation, ids, &[], false).await?;
        tx.commit().await?;
        self.db.changed("files");
        Ok(out)
    }

    pub(crate) async fn reserve(
        conn: &mut sqlx::PgConnection,
        owner: Uuid,
        conversation: Uuid,
        ids: &[Uuid],
        refs: &[Uuid],
        queued: bool,
    ) -> Result<Vec<Attachment>> {
        ensure!(ids.len() <= MAX_ATTACHMENTS, "Send at most {MAX_ATTACHMENTS} attachments at once.");
        let mut unique = ids.to_vec();
        unique.sort();
        unique.dedup();
        ensure!(unique.len() == ids.len(), "An attachment was listed twice.");
        ensure!(
            refs.len() <= ids.len()
                && refs.iter().enumerate().all(|(i, id)| ids.contains(id) && !refs[..i].contains(id)),
            "Attachment references must be a unique subset of attachments."
        );
        let mut out = Vec::with_capacity(ids.len());
        for id in ids {
            if refs.contains(id) {
                out.push(Self::visible(conn, owner, conversation, *id).await?);
                continue;
            }
            let row = sqlx::query("UPDATE attachments SET conversation_id = $1, created_at = $3, queued_for = $4 WHERE id = $2 AND owner_id=$5 AND conversation_id IS NULL AND queued_for IS NULL AND origin='user' AND removal='' RETURNING *")
                .bind((!queued).then(|| conversation.to_string())).bind(id.to_string()).bind(crate::chat::now() as i64).bind(queued.then(|| conversation.to_string())).bind(owner.to_string()).fetch_optional(&mut *conn).await?
                .context("An attachment is no longer available. Attach it again.")?;
            out.push(row_to(&row)?);
        }
        Ok(out)
    }

    #[cfg(test)]
    pub async fn release(&self, conversation: Uuid, ids: &[Uuid]) -> Result<()> {
        for id in ids {
            if sqlx::query(
                "UPDATE attachments SET conversation_id = NULL WHERE id = $1 AND conversation_id = $2 AND owner_id=$3",
            )
            .bind(id.to_string())
            .bind(conversation.to_string())
            .bind(self.db.owner.to_string()).execute(&self.db.pool)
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
        Self::visible(&mut *self.db.pool.acquire().await?, self.db.owner, conversation, id).await
    }

    pub(crate) async fn visible(
        conn: &mut sqlx::PgConnection,
        owner: Uuid,
        conversation: Uuid,
        id: Uuid,
    ) -> Result<Attachment> {
        let row =
            sqlx::query("SELECT a.* FROM attachments a JOIN conversation_file_access f ON f.file_id=a.id AND f.owner_id=a.owner_id WHERE a.owner_id=$3 AND a.id=$1 AND f.conversation_id=$2 AND a.removal=''")
                .bind(id.to_string())
                .bind(conversation.to_string())
                .bind(owner.to_string()).fetch_optional(conn)
                .await?
                .context("no such attachment in this conversation")?;
        row_to(&row)
    }

    /// Agent access: published Files plus unsent agent drafts, in any chat.
    /// Neither queued uploads nor unbound intermediate outputs are readable.
    pub(crate) async fn accessible(&self, id: Uuid) -> Result<Attachment> {
        let row = sqlx::query(
            "SELECT a.* FROM attachments a WHERE a.owner_id=$1 AND a.id=$2 AND a.removal=''
             AND (EXISTS (SELECT 1 FROM file_transfers t WHERE t.owner_id=a.owner_id AND t.file_id=a.id)
               OR a.draft=1)",
        )
        .bind(self.db.owner.to_string())
        .bind(id.to_string())
        .fetch_optional(&self.db.pool)
        .await?
        .context("no such file in Files or drafts")?;
        row_to(&row)
    }

    /// Written entirely by the agent, not derived from anyone else's file.
    pub(crate) async fn authored(&self, id: Uuid) -> Result<bool> {
        let found: Option<i64> =
            sqlx::query_scalar("SELECT authored FROM attachments WHERE owner_id=$1 AND id=$2 AND removal=''")
                .bind(self.db.owner.to_string())
                .bind(id.to_string())
                .fetch_optional(&self.db.pool)
                .await?;
        Ok(found == Some(1))
    }

    /// Metadata of a pending upload or of an attachment of any conversation.
    /// Only for the signed-in user, who owns all of them.
    pub async fn find(&self, id: Uuid) -> Result<Option<Attachment>> {
        let row = sqlx::query("SELECT * FROM attachments WHERE owner_id=$2 AND id = $1 AND removal = ''")
            .bind(id.to_string())
            .bind(self.db.owner.to_string())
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
        crate::file_response::serve(&*self.store, &self.key(file.id).await?, headers, mime).await
    }

    pub async fn bytes(&self, id: Uuid) -> Result<Vec<u8>> {
        let data = self.store.get(&self.key(id).await?).await.context("attachment unavailable")?;
        // Downloads stream separately. All whole-file consumers (model input,
        // previews, text reads and edits) must stay within the inline budget.
        let size = data.meta.size;
        ensure!(
            size <= MAX_FILE_BYTES as u64,
            "File too large to read inline. Copy it into an environment to work with it."
        );
        Ok(bounded_bytes(data, size).await?.into())
    }

    /// Removes a pending upload (the user took it off the message).
    pub async fn discard(&self, id: Uuid) -> Result<bool> {
        let done = sqlx::query("UPDATE attachments SET removal='discarded' WHERE owner_id=$2 AND id=$1 AND conversation_id IS NULL AND queued_for IS NULL AND draft=0 AND removal=''")
            .bind(id.to_string())
            .bind(self.db.owner.to_string()).execute(&self.db.pool)
            .await?
            .rows_affected() > 0;
        if done {
            self.purge(id).await?;
        }
        Ok(done)
    }

    /// Roll back copies made for a failed branch, never normal chat deletion.
    pub async fn mark_removed(
        &self,
        chat: Uuid,
        items: &mut [unum_proto::client::TranscriptItem],
    ) -> Result<()> {
        use unum_proto::client::TranscriptItem;
        let mut removed = std::collections::HashMap::new();
        for row in sqlx::query("SELECT a.id,a.removal FROM attachments a JOIN conversation_file_access f ON f.file_id=a.id AND f.owner_id=a.owner_id WHERE a.owner_id=$2 AND f.conversation_id=$1 AND a.removal<>''")
            .bind(chat.to_string())
            .bind(self.db.owner.to_string()).fetch_all(&self.db.pool)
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
        Ok(sqlx::query_scalar("SELECT days FROM file_retention WHERE owner_id=$1")
            .bind(self.db.owner.to_string())
            .fetch_optional(&self.db.pool)
            .await?
            .unwrap_or(0))
    }

    pub async fn set_days(&self, days: i64) -> Result<()> {
        ensure!(matches!(days, 0 | 7 | 30 | 90 | 180 | 365), "invalid retention period");
        if days == 0 && self.days().await? == 0 {
            return Ok(());
        }
        if sqlx::query("INSERT INTO file_retention(days,owner_id) VALUES($1,$2) ON CONFLICT(owner_id) DO UPDATE SET days=excluded.days WHERE file_retention.days<>excluded.days")
            .bind(days)
            .bind(self.db.owner.to_string()).execute(&self.db.pool)
            .await?
            .rows_affected()
            > 0
        {
            self.db.changed("files");
        }
        Ok(())
    }

    pub async fn keep(&self, id: Uuid, kept: bool) -> Result<()> {
        sqlx::query("UPDATE attachments SET kept=$1 WHERE owner_id=$3 AND id=$2 AND removal='' AND conversation_id IS NOT NULL RETURNING id")
            .bind(i64::from(kept)).bind(id.to_string()).bind(self.db.owner.to_string()).fetch_one(&self.db.pool).await?;
        self.db.changed("files");
        Ok(())
    }

    #[cfg(test)]
    pub async fn list(&self, conversation: Uuid) -> Result<Vec<Attachment>> {
        sqlx::query(
            "SELECT a.* FROM attachments a JOIN conversation_file_access f ON f.file_id=a.id AND f.owner_id=a.owner_id WHERE a.owner_id=$2 AND f.conversation_id=$1 AND a.removal='' ORDER BY a.created_at DESC",
        )
        .bind(conversation.to_string())
        .bind(self.db.owner.to_string()).fetch_all(&self.db.pool)
        .await?
        .iter()
        .map(row_to)
        .collect()
    }

    /// Publish the transfer in the same transaction as the transcript. Unpublished
    /// snapshots stay pending and are swept like abandoned uploads.
    pub async fn publish(
        db: &mut sqlx::PgConnection,
        owner: Uuid,
        conversation: Uuid,
        id: Uuid,
    ) -> Result<()> {
        let now = crate::chat::now() as i64;
        let fresh = sqlx::query(
            "UPDATE attachments SET conversation_id=$1,created_at=$2 WHERE owner_id=$4 AND id=$3
             AND conversation_id IS NULL AND queued_for IS NULL AND origin='assistant' AND removal=''",
        )
        .bind(conversation.to_string())
        .bind(now)
        .bind(id.to_string())
        .bind(owner.to_string())
        .execute(&mut *db)
        .await?;
        if fresh.rows_affected() == 0 {
            // Re-share by reference. Only a previously published, live file can
            // acquire a new chat link; the transfer and link commit together.
            sqlx::query(
                "INSERT INTO conversation_files (conversation_id,file_id,owner_id)
                 SELECT $1,id,a.owner_id FROM attachments a
                 WHERE owner_id=$3 AND id=$2 AND conversation_id IS NOT NULL AND removal=''
                 AND NOT EXISTS (SELECT 1 FROM conversation_file_access f
                     WHERE f.file_id=a.id AND f.owner_id=a.owner_id AND f.conversation_id=$1)
                 ON CONFLICT DO NOTHING",
            )
            .bind(conversation.to_string())
            .bind(id.to_string())
            .bind(owner.to_string())
            .execute(&mut *db)
            .await?;
            sqlx::query(
                "INSERT INTO file_resends (id,file_id,conversation_id,sent_at,owner_id)
                 SELECT $1,a.id,f.conversation_id,$2,a.owner_id FROM attachments a
                 JOIN conversation_file_access f ON f.file_id=a.id AND f.owner_id=a.owner_id
                 WHERE a.owner_id=$5 AND a.id=$3 AND f.conversation_id=$4 AND a.removal='' RETURNING id",
            )
            .bind(Uuid::new_v4().to_string())
            .bind(now)
            .bind(id.to_string())
            .bind(conversation.to_string())
            .bind(owner.to_string())
            .fetch_one(&mut *db)
            .await?;
        }
        Ok(())
    }

    #[cfg(test)]
    async fn deliver(&self, chat: Uuid, name: &str, bytes: Vec<u8>) -> Result<Attachment> {
        let file = self.stage(name, bytes).await?;
        Self::publish(&mut *self.db.pool.acquire().await?, self.db.owner, chat, file.id).await?;
        Ok(file)
    }

    // Tombstone first: references in chat history survive, failed object deletes retry.
    pub async fn remove(&self, id: Uuid) -> Result<()> {
        sqlx::query("UPDATE attachments SET removal='deleted' WHERE owner_id=$2 AND id=$1 AND conversation_id IS NOT NULL AND removal='' RETURNING id")
            .bind(id.to_string()).bind(self.db.owner.to_string()).fetch_one(&self.db.pool).await?;
        self.db.changed("files");
        self.purge(id).await
    }

    async fn purge(&self, id: Uuid) -> Result<()> {
        // A disconnected request may still be writing a thumbnail. Serialize
        // deletion with publication, and retry both objects on any failure.
        self.media_cache.remove(id);
        let _guard = self.thumbnails.writer.lock().await;
        let objects = self.objects(id, true).await?;
        for path in [objects.original, objects.thumbnail] {
            match self.store.delete(&path).await {
                Ok(()) | Err(object_store::Error::NotFound { .. }) => (),
                Err(e) => return Err(e.into()),
            }
        }
        // Pending and rolled-back files have no transcript references.
        sqlx::query("DELETE FROM attachments WHERE owner_id=$2 AND id=$1 AND removal='discarded'")
            .bind(id.to_string())
            .bind(self.db.owner.to_string())
            .execute(&self.db.pool)
            .await?;
        sqlx::query("UPDATE attachments SET purged=1 WHERE owner_id=$2 AND id=$1 AND removal IN ('deleted','expired')")
            .bind(id.to_string())
            .bind(self.db.owner.to_string()).execute(&self.db.pool)
            .await?;
        Ok(())
    }

    async fn expire_sent(&self) -> Result<()> {
        let days = self.days().await?;
        if days > 0 {
            let expired = sqlx::query(
                "UPDATE attachments SET removal='expired' WHERE owner_id=$3 AND conversation_id IS NOT NULL
                AND kept=0 AND removal='' AND created_at <= $1
                AND NOT EXISTS (SELECT 1 FROM file_resends WHERE owner_id=attachments.owner_id AND file_id=attachments.id AND sent_at > $1)
                AND EXISTS (SELECT 1 FROM file_retention WHERE owner_id=attachments.owner_id AND days=$2)",
            )
            .bind(crate::chat::now() as i64 - days * 86400)
            .bind(days)
            .bind(self.db.owner.to_string()).execute(&self.db.pool)
            .await?
            .rows_affected();
            if expired > 0 {
                self.db.changed("files");
            }
        }
        let pending: Vec<String> =
            sqlx::query_scalar("SELECT id FROM attachments WHERE owner_id=$1 AND removal<>'' AND purged=0")
                .bind(self.db.owner.to_string())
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
            "SELECT id FROM attachments WHERE owner_id=$2 AND conversation_id IS NULL AND queued_for IS NULL AND draft=0 AND removal='' AND created_at < $1",
        )
        .bind(cutoff)
        .bind(self.db.owner.to_string()).fetch_all(&self.db.pool)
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
        self.text(self.get(conversation, id).await?, offset).await
    }

    #[cfg(test)]
    pub async fn published_text(&self, id: Uuid, offset: usize) -> Result<String> {
        self.text(self.published(id).await?, offset).await
    }

    pub(crate) async fn text(&self, a: Attachment, offset: usize) -> Result<String> {
        if a.is_image() {
            bail!("{} is an image, not a text file.", a.name);
        }
        let text = match a.mime.as_str() {
            "application/pdf" => {
                bail!(
                    "{} is a PDF. Copy it into an environment and convert it there, for example with pdftotext.",
                    a.name
                )
            }
            m if m.starts_with("text/") || m == "application/json" => {
                String::from_utf8_lossy(&self.bytes(a.id).await?).into_owned()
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
        let db = Db::connect(&unum_test_db::for_path(&dir.join("core.db")).await?).await?;
        let store = Arc::new(object_store::local::LocalFileSystem::new_with_prefix(dir.join("objects"))?);
        Ok((Attachments::new(db, store), dir))
    }

    #[tokio::test]
    async fn stored_objects_and_new_uploads_are_owner_bound() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let old = Uuid::new_v4();
        let chats = crate::chat::Conversations::load(db.clone()).await?;
        let original = chats.create("original", None).await?.id;
        sqlx::query("INSERT INTO attachments(id,owner_id,conversation_id,name,mime,size,created_at) VALUES($1,$2,$3,'old','text/plain',3,1)")
            .bind(old.to_string()).bind(db.owner.to_string()).bind(original.to_string()).execute(&db.pool).await?;
        assert!(chats.delete(original).await?);
        sqlx::query("UPDATE file_retention SET days=30").execute(&db.pool).await?;
        db.migrate().await?;
        let owner = Uuid::new_v4();
        sqlx::query("INSERT INTO accounts(id,email,display_name,role,status) VALUES($1,'other@example.test','Other','user','active')")
            .bind(owner.to_string()).execute(&db.pool).await?;
        let store = Arc::new(object_store::memory::InMemory::new());
        let existing = Objects::new(db.owner, old).original;
        store.put(&existing, "old".into()).await?;
        let a = Attachments::new(db, store.clone());
        let b = a.scoped(owner);
        assert_eq!(a.bytes(old).await?, b"old");
        assert_eq!(a.days().await?, 30);
        assert_eq!(b.days().await?, 0);
        b.set_days(7).await?;
        b.expire().await?;
        assert_eq!(a.days().await?, 30);
        assert_eq!(a.published_text(old, 0).await?, "old");
        assert!(b.bytes(old).await.is_err());
        assert!(b.published(old).await.is_err());
        assert!(b.file_detail(old).await?.is_none());
        assert!(a.file_detail(old).await?.unwrap().title.is_none());
        assert!(b.timeline().await?.transfers.is_empty());
        assert!(b.remove(old).await.is_err());
        let chats = crate::chat::Conversations::load(a.db.clone()).await?;
        let chat = chats.create("one", None).await?.id;
        let other = chats.scoped(owner).create("two", None).await?.id;
        for (files, foreign, own_chat, foreign_chat) in [(&a, &b, chat, other), (&b, &a, other, chat)] {
            let id = files.upload("image.png", png(10, 10, true)).await?.id;
            assert_eq!(
                files.key(id).await?.as_ref(),
                format!("users/{}/unum/attachments/{id}", files.db.owner)
            );
            files.thumbnail(id, None).await?;
            assert!(foreign.find(id).await?.is_none());
            assert!(foreign.thumbnail(id, None).await.is_err());
            assert!(!foreign.discard(id).await?);
            assert!(foreign.claim(foreign_chat, &[id]).await.is_err());
            assert!(files.claim(foreign_chat, &[id]).await.is_err());
            assert!(
                Attachments::reserve(
                    &mut *files.db.pool.acquire().await?,
                    files.db.owner,
                    foreign_chat,
                    &[id],
                    &[],
                    true
                )
                .await
                .is_err()
            );
            files.claim(own_chat, &[id]).await?;
            assert!(foreign.list(own_chat).await?.is_empty());
            assert!(foreign.keep(id, true).await.is_err());
            let mut conn = files.db.pool.acquire().await?;
            assert!(Attachments::publish(&mut conn, foreign.db.owner, foreign_chat, id).await.is_err());
            assert!(
                Attachments::inherit(&mut conn, files.db.owner, own_chat, foreign_chat, &[id]).await.is_err()
            );
        }
        a.remove(old).await?;
        assert!(store.head(&existing).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn thumbnail_survives_reopen_but_never_outlives_access() -> Result<()> {
        let (a, dir) = store().await?;
        let original = png(640, 240, true);
        let file = a.upload("file.txt", original.clone()).await?;
        let id = file.id;
        let (first, second) = tokio::try_join!(a.thumbnail(id, None), a.thumbnail(id, None))?;
        assert_eq!(first, second);
        let decoded = image::load_from_memory(&first)?;
        assert_eq!((decoded.width(), decoded.height()), (320, 120));
        assert_eq!(decoded.to_rgba8().get_pixel(0, 0)[3], 0);
        assert_eq!(a.bytes(id).await?, original);
        assert_eq!(a.store.get(&Objects::new(a.db.owner, id).thumbnail).await?.bytes().await?, first);
        // Simulate a missing original to prove a freshly opened store hits the cache.
        a.store.delete(&Objects::new(a.db.owner, id).original).await?;
        a.db.pool.close().await;
        drop(a);
        let db = Db::connect(&unum_test_db::for_path(&dir.join("core.db")).await?).await?;
        let a = Attachments::new(
            db,
            Arc::new(object_store::local::LocalFileSystem::new_with_prefix(dir.join("objects"))?),
        );
        assert_eq!(a.thumbnail(id, None).await?, first);
        assert!(a.discard(id).await?);
        assert!(a.store.head(&Objects::new(a.db.owner, id).thumbnail).await.is_err());
        // An orphaned cache key alone never grants access.
        a.store.put(&Objects::new(a.db.owner, id).thumbnail, first.into()).await?;
        assert!(a.thumbnail(id, None).await.is_err());
        let _ = std::fs::remove_dir_all(dir);
        Ok(())
    }

    #[tokio::test]
    async fn thumbnail_cleanup_covers_retention_and_removed_files() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let a = Attachments::new(db, Arc::new(object_store::memory::InMemory::new()));
        let chat = crate::chat::Conversations::load(a.db.clone()).await?.create("chat", None).await?.id;
        let image = png(18, 12, false);
        let pending = a.upload("pending.png", image.clone()).await?.id;
        let sent = a.deliver(chat, "sent.png", image.clone()).await?.id;
        let kept = a.deliver(chat, "kept.png", image).await?.id;
        for id in [pending, sent, kept] {
            let png = a.thumbnail(id, None).await?;
            assert_eq!(image::load_from_memory(&png)?.width(), 18);
        }
        a.keep(kept, true).await?;
        a.set_days(7).await?;
        sqlx::query("UPDATE attachments SET created_at=0 WHERE owner_id=$1")
            .bind(a.db.owner.to_string())
            .execute(&a.db.pool)
            .await?;
        assert_eq!(a.expire().await?, 1);
        assert!(a.store.head(&Objects::new(a.db.owner, kept).thumbnail).await.is_ok());
        a.remove(kept).await?;
        for id in [pending, sent, kept] {
            assert!(a.thumbnail(id, None).await.is_err());
            assert!(a.store.head(&Objects::new(a.db.owner, id).thumbnail).await.is_err());
            assert!(a.store.head(&Objects::new(a.db.owner, id).original).await.is_err());
        }
        Ok(())
    }

    #[tokio::test]
    async fn thumbnail_purge_retries_and_blocks_claim_while_discarding() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let a = Attachments::new(db, Arc::new(object_store::memory::InMemory::new()));
        let id = a.upload("pending.png", png(16, 16, false)).await?.id;
        a.thumbnail(id, None).await?;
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
        assert!(a.thumbnail(id, None).await.is_err());
        assert!(a.claim(Uuid::new_v4(), &[id]).await.is_err());
        a.expire().await?;
        assert!(a.store.head(&Objects::new(a.db.owner, id).thumbnail).await.is_err());
        assert!(a.store.head(&Objects::new(a.db.owner, id).original).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn timeline_counts_objects_and_expires_by_last_send() -> Result<()> {
        let (a, dir) = store().await?;
        let chats = crate::chat::Conversations::load(a.db.clone()).await?;
        let chat = chats.create("Files", None).await?.id;
        let (_, mut events) = chats.sidebar.subscribe(false).await?;
        let staged = a.stage("partial.txt", b"not sent".to_vec()).await?;
        assert!(a.claim(chat, &[staged.id]).await.is_err());
        let mut tx = a.db.pool.begin().await?;
        Attachments::publish(&mut tx, a.db.owner, chat, staged.id).await?;
        tx.rollback().await?;
        assert!(a.timeline().await?.transfers.is_empty());
        let f = a.deliver(chat, "one.txt", b"abc".to_vec()).await?;
        let g = a.deliver(chat, "one.txt", b"def".to_vec()).await?;
        a.upload("draft.txt", b"draft".to_vec()).await?;
        sqlx::query("UPDATE attachments SET created_at=0 WHERE owner_id=$1 AND conversation_id IS NOT NULL")
            .bind(a.db.owner.to_string())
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
        assert!(Attachments::publish(&mut db, a.db.owner, Uuid::new_v4(), f.id).await.is_err());
        Attachments::publish(&mut db, a.db.owner, chat, f.id).await?;
        drop(db);
        a.expire().await?;
        let t = a.timeline().await?;
        assert_eq!((t.count, t.bytes, t.transfers.len()), (2, 6, 3));
        let original = a.file_detail(f.id).await?.unwrap();
        assert_eq!(original.sent_at, 0);
        assert_eq!(original.expires_at, Some(t.transfers[0].sent_at + 7 * 86400));
        assert_eq!(t.matches, 3);
        assert!(t.transfers.iter().all(|x| x.title.as_deref() == Some("Files") && x.received));
        a.keep(g.id, false).await?;
        a.expire().await?;
        assert!(a.bytes(g.id).await.is_err());
        assert_eq!(a.timeline().await?.bytes, 3);
        a.remove(f.id).await?;
        assert!(a.get(chat, f.id).await.is_err());
        assert!(a.file_detail(f.id).await?.is_none());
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
        let chats = crate::chat::Conversations::load(a.db.clone()).await?;
        let owner = chats.create("original", None).await?.id;
        let sent = a.deliver(owner, "original.png", original.clone()).await?;
        assert_eq!(sent.metadata.width, Some(4096));
        assert_eq!(a.get(owner, sent.id).await?, sent);
        assert_eq!(a.bytes(sent.id).await?, original);
        assert!(a.claim(Uuid::new_v4(), &[sent.id]).await.is_err());
        a.remove(sent.id).await?;
        assert!(a.bytes(sent.id).await.is_err());
        let clear = a.upload("icon.png", png(16, 16, true)).await?;
        assert_eq!(clear.mime, "image/png");
        assert!(a.upload("fake.png", b"\x89PNG\r\n\x1a\nnot really".to_vec()).await.is_err());
        let text = a.upload("notes.md", "# 제목\n".repeat(10_000).into_bytes()).await?;
        assert_eq!((text.mime.as_str(), text.metadata.width), ("text/markdown", None));

        let conv = chats.create("images", None).await?.id;
        assert!(a.claim(conv, &[big.id, big.id]).await.is_err());
        let claimed = a.claim(conv, &[text.id, big.id]).await?;
        assert_eq!(claimed[0].id, text.id);
        assert_eq!(a.list(conv).await?.len(), 2);
        let pending = a.upload("draft.txt", b"draft".to_vec()).await?;
        assert!(a.claim(conv, &[pending.id, big.id]).await.is_err());
        let (left, right) = (chats.create("left", None).await?.id, chats.create("right", None).await?.id);
        let ids = [pending.id];
        let (l, r) = tokio::join!(a.claim(left, &ids), a.claim(right, &ids));
        assert_ne!(l.is_ok(), r.is_ok());
        let owner = if l.is_ok() { left } else { right };
        a.release(owner, &ids).await?;
        sqlx::query("UPDATE attachments SET created_at = 0 WHERE owner_id=$2 AND id = $1")
            .bind(pending.id.to_string())
            .bind(a.db.owner.to_string())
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
        a.remove(big.id).await?;
        let remaining = a.list(conv).await?;
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0].id, text.id);
        assert!(a.find(big.id).await?.is_none());
        assert!(a.bytes(big.id).await.is_err());
        let _ = std::fs::remove_dir_all(dir);
        Ok(())
    }
}
