//! Agent reads are scoped to Files transfers, not to uploaded objects or fork grants.
use super::{Attachments, row_to};
use anyhow::{Context, Result, ensure};
use futures::TryStreamExt;
use serde_json::{Value, json};
use sqlx::Row;
use unum_proto::client::Attachment;
use uuid::Uuid;

pub(super) const TYPES: &[&str] = &["all", "image", "audio", "video", "text", "pdf", "archive", "other"];
pub(super) const MAX_LIMIT: usize = 100;
pub(super) const DEFAULT_LIMIT: usize = 25;

fn kind(file: &Attachment) -> &'static str {
    match file.mime.as_str() {
        mime if mime.starts_with("image/") => "image",
        mime if mime.starts_with("audio/") => "audio",
        mime if mime.starts_with("video/") => "video",
        mime if mime.starts_with("text/") || mime == "application/json" => "text",
        "application/pdf" => "pdf",
        "application/zip" => "archive",
        // Older binary uploads have no media MIME. These are search hints only.
        "application/octet-stream" => {
            match file.name.rsplit_once('.').map(|(_, ext)| ext.to_ascii_lowercase()).as_deref() {
                Some("mp3" | "wav" | "flac" | "m4a" | "aac" | "ogg" | "opus") => "audio",
                Some("mp4" | "mov" | "mkv" | "webm" | "avi") => "video",
                Some("gz" | "tar" | "7z" | "rar" | "zip") => "archive",
                _ => "other",
            }
        }
        _ => "other",
    }
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Filters {
    conversation_id: Option<String>,
    #[serde(rename = "type")]
    category: Option<String>,
    query: Option<String>,
    offset: Option<usize>,
    limit: Option<usize>,
}

impl Attachments {
    /// Unlike find(), never grants access to a draft, queue reservation or staged output.
    pub async fn published(&self, id: Uuid) -> Result<Attachment> {
        let row = sqlx::query(
            "SELECT a.* FROM attachments a JOIN file_transfers t ON t.file_id=a.id AND t.owner_id=a.owner_id
            WHERE a.owner_id=$2 AND a.id=$1 AND a.removal='' LIMIT 1",
        )
        .bind(id.to_string())
        .bind(self.db.owner.to_string())
        .fetch_optional(&self.db.pool)
        .await?
        .context("no such file in Files")?;
        row_to(&row)
    }

    pub async fn browse(&self, current: Uuid, args: &Value, search: bool) -> Result<String> {
        let fields = args.as_object().context("expected file filters")?;
        ensure!(!fields.values().any(Value::is_null), "omit unused filters");
        let filters: Filters = serde_json::from_value(args.clone())?;
        let chat = match filters.conversation_id.as_deref() {
            None => String::new(),
            Some("current") => current.to_string(),
            Some(id) => id.parse::<Uuid>().context("expected current or a conversation UUID")?.to_string(),
        };
        let category = filters.category.as_deref().unwrap_or("all");
        ensure!(TYPES.contains(&category), "unknown file type");
        let query = filters.query.as_deref().unwrap_or_default().trim().to_lowercase();
        ensure!(!query.is_empty() || (!search && filters.query.is_none()), "expected a non-empty query");
        let limit = filters.limit.unwrap_or(DEFAULT_LIMIT);
        ensure!((1..=MAX_LIMIT).contains(&limit), "limit must be 1 to {MAX_LIMIT}");
        let offset = filters.offset.unwrap_or_default();
        let days = self.days().await?;
        // Filter titles and names in Rust for consistent Unicode matching across
        // SQLite and Postgres. Stream only metadata and stop at the first overflow.
        let mut rows = sqlx::query(
            "SELECT a.*, t.conversation_id AS transfer_chat, t.origin AS direction,
            t.sent_at, c.title AS chat_title,
            (SELECT MAX(x.sent_at) FROM file_transfers x WHERE x.owner_id=a.owner_id AND x.file_id=a.id) AS latest
            FROM file_transfers t JOIN attachments a ON a.id=t.file_id AND a.owner_id=t.owner_id
            LEFT JOIN conversations c ON t.conversation_id=c.id AND t.owner_id=c.owner_id
            WHERE a.owner_id=$2 AND a.removal='' AND ($1='' OR t.conversation_id=$1)
            ORDER BY t.sent_at DESC,t.transfer_id DESC",
        )
        .bind(chat).bind(self.db.owner.to_string())
        .fetch(&self.db.pool);
        let mut files = Vec::new();
        let mut skip = offset;
        let mut next_offset = None;
        while let Some(row) = rows.try_next().await? {
            let file = row_to(&row)?;
            let ty = kind(&file);
            if category != "all" && category != ty {
                continue;
            }
            let title: Option<String> = row.try_get("chat_title")?;
            if !query.is_empty()
                && ![&file.name, &file.mime, &file.id.to_string(), title.as_deref().unwrap_or_default()]
                    .iter()
                    .any(|s| s.to_lowercase().contains(&query))
            {
                continue;
            }
            if skip > 0 {
                skip -= 1;
                continue;
            }
            if files.len() == limit {
                next_offset = Some(offset + limit);
                break;
            }
            let kept = row.get::<i64, _>("kept") != 0;
            let mut item = serde_json::to_value(file)?;
            item.as_object_mut().context("invalid attachment metadata")?.extend([
                ("type".into(), json!(ty)),
                ("conversation_id".into(), json!(row.get::<String, _>("transfer_chat"))),
                ("conversation_title".into(), json!(title)),
                ("origin".into(), json!(row.get::<String, _>("direction"))),
                ("sent_at".into(), json!(row.get::<i64, _>("sent_at"))),
                ("kept".into(), json!(kept)),
                (
                    "expires_at".into(),
                    json!((days > 0 && !kept).then(|| row.get::<i64, _>("latest") + days * 86400)),
                ),
            ]);
            files.push(item);
        }
        Ok(json!({"files":files,"next_offset":next_offset}).to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{attachments::browse_schema, db::Db};
    use std::sync::Arc;

    async fn setup() -> Result<Attachments> {
        Ok(Attachments::new(
            Db::connect("sqlite::memory:").await?,
            Arc::new(object_store::memory::InMemory::new()),
        ))
    }

    #[tokio::test]
    async fn only_visible_transfers_grant_global_access() -> Result<()> {
        let a = setup().await?;
        let chats = crate::chat::Conversations::load(a.db.clone()).await?;
        let current = chats.create("Current", None).await?.id;
        let other = chats.create("Other", None).await?.id;
        let draft = a.upload("draft.txt", vec![1]).await?;
        let queued = a.upload("queue.txt", vec![2]).await?;
        Attachments::reserve(&mut *a.db.pool.acquire().await?, a.db.owner, other, &[queued.id], &[], true)
            .await?;
        let staged = a.stage("stage.txt", vec![3]).await?;
        let deleted = a.deliver(other, "deleted.txt", vec![4]).await?;
        a.remove(deleted.id).await?;
        let expired = a.deliver(other, "expired.txt", vec![5]).await?;
        a.set_days(7).await?;
        sqlx::query("UPDATE attachments SET created_at=0 WHERE id=$1 AND owner_id=$2")
            .bind(expired.id.to_string())
            .bind(a.db.owner.to_string())
            .execute(&a.db.pool)
            .await?;
        a.expire().await?;
        for hidden in [draft, queued, staged, deleted, expired] {
            assert!(a.published(hidden.id).await.is_err());
            assert!(a.published_text(hidden.id, 0).await.is_err());
        }
        let file = a.upload("report.txt", "한글".as_bytes().to_vec()).await?;
        a.claim(other, &[file.id]).await?;
        assert_eq!(a.published(file.id).await?, file);
        assert_eq!(a.published_text(file.id, 1).await?, "글");
        assert!(a.get(current, file.id).await.is_err());

        let page: Value = serde_json::from_str(&a.browse(current, &json!({}), false).await?)?;
        let visible = a.timeline().await?.transfers;
        assert_eq!(visible.len(), 1);
        assert_eq!(page["files"].as_array().unwrap().len(), visible.len());
        let item = &page["files"][0];
        assert_eq!(item["id"], json!(visible[0].file.id));
        assert_eq!(item["conversation_id"], json!(other));
        assert_eq!(item["origin"], "user");
        assert_eq!(item["expires_at"], json!(visible[0].expires_at));
        Attachments::publish(&mut *a.db.pool.acquire().await?, a.db.owner, current, file.id).await?;
        assert_eq!(a.published_text(file.id, 0).await?, "한글");
        Attachments::publish(&mut *a.db.pool.acquire().await?, a.db.owner, current, file.id).await?;
        let page: Value =
            serde_json::from_str(&a.browse(current, &json!({"conversation_id":"current"}), false).await?)?;
        assert_eq!(page["files"].as_array().unwrap().len(), 2);
        a.remove(file.id).await?;
        assert!(a.published(file.id).await.is_err());
        assert!(a.get(current, file.id).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn filters_precede_stable_pagination() -> Result<()> {
        let a = setup().await?;
        let chats = crate::chat::Conversations::load(a.db.clone()).await?;
        let current = chats.create("Current", None).await?.id;
        let other = chats.create("Other", None).await?.id;
        let chat = chats.create("Trip", None).await?;
        let first = a.deliver(current, "Été.txt", b"secret".to_vec()).await?;
        let second = a.deliver(current, "été.md", vec![1]).await?;
        a.deliver(current, "ÉTÉ.pdf", b"%PDF-".to_vec()).await?;
        a.deliver(other, "été.txt", vec![1]).await?;
        let audio = a.deliver(chat.id, "recording.MP3", vec![0, 1]).await?;
        sqlx::query("UPDATE attachments SET created_at=42 WHERE owner_id=$1")
            .bind(a.db.owner.to_string())
            .execute(&a.db.pool)
            .await?;
        let mut args = json!({"type":"text","query":" ÉTÉ ","conversation_id":"current","limit":1});
        let one: Value = serde_json::from_str(&a.browse(current, &args, true).await?)?;
        assert_eq!(one["next_offset"], 1);
        args["offset"] = one["next_offset"].clone();
        args["conversation_id"] = json!(current);
        let two: Value = serde_json::from_str(&a.browse(other, &args, true).await?)?;
        assert!(two["next_offset"].is_null());
        assert_eq!(one["files"][0]["id"], json!(first.id.max(second.id)));
        assert_eq!(two["files"][0]["id"], json!(first.id.min(second.id)));
        let hits: Value =
            serde_json::from_str(&a.browse(current, &json!({"type":"audio","query":"trip"}), true).await?)?;
        assert_eq!(hits["files"][0]["id"], json!(audio.id));
        let hits: Value = serde_json::from_str(&a.browse(current, &json!({"query":"secret"}), true).await?)?;
        assert_eq!(hits["files"], json!([]));
        assert_eq!(browse_schema(true)["required"], json!(["query"]));
        assert!(a.browse(current, &json!({}), true).await.is_err());
        for args in [
            json!({"query":" "}),
            json!({"type":"bad"}),
            json!({"conversation_id":"bad"}),
            json!({"conversation_id":null}),
            json!({"offset":-1}),
            json!({"limit":101}),
            json!({"limit":0}),
            json!({"chat":other}),
        ] {
            assert!(a.browse(current, &args, false).await.is_err());
        }
        Ok(())
    }
}
