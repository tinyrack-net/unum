use super::*;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use futures::TryStreamExt;
use serde::{Deserialize, Serialize};
use unum_proto::client::{FileTimeline, FileTimelineQuery, FileTransfer, GalleryPage, GalleryQuery};

fn encode(cursor: impl Serialize) -> Result<String> {
    Ok(URL_SAFE_NO_PAD.encode(serde_json::to_vec(&cursor)?))
}
fn decode<T: serde::de::DeserializeOwned>(s: &str) -> Result<T> {
    ensure!(s.len() <= 8192, "invalid file cursor");
    Ok(serde_json::from_slice(&URL_SAFE_NO_PAD.decode(s)?)?)
}
fn limit(n: Option<u32>) -> Result<usize> {
    let n = n.unwrap_or(60);
    ensure!((1..=200).contains(&n), "limit must be 1 to 200");
    Ok(n as usize)
}

#[derive(Serialize, Deserialize)]
struct TimelineCursor {
    q: String,
    filters: String,
    deleted_label: String,
    cutoff: i64,
    sent: i64,
    id: Uuid,
    matches: i64,
    count: i64,
    bytes: i64,
}

pub(crate) struct TimelineRequest {
    query: FileTimelineQuery,
    after: Option<TimelineCursor>,
    limit: usize,
}

const FORMATS: &[&str] = &["image", "video", "audio", "document", "archive", "other"];
impl TimelineRequest {
    pub(crate) fn new(mut query: FileTimelineQuery) -> Result<Self> {
        let limit = limit(query.limit)?;
        query.q = query.q.trim().to_lowercase();
        ensure!(
            query.q.len() <= 512 && query.deleted_label.len() <= 128 && query.filters.len() <= 128,
            "invalid search"
        );
        for filter in query.filters.split_terminator(',') {
            ensure!(
                FORMATS.contains(&filter)
                    || matches!(filter, "received" | "sent" | "kept" | "soon" | "deleted"),
                "invalid file filter"
            );
        }
        let after = query.cursor.as_deref().map(decode::<TimelineCursor>).transpose()?;
        if let Some(c) = &after {
            ensure!(
                c.q == query.q
                    && c.filters == query.filters
                    && c.deleted_label == query.deleted_label
                    && c.matches >= 0
                    && c.count >= 0
                    && c.bytes >= 0,
                "cursor belongs to another search"
            );
        }
        Ok(Self { query, limit, after })
    }
}

// Keep extension fallbacks in sync with the Files grid icons, including legacy uploads.
fn format(file: &Attachment) -> &'static str {
    let ext = file.name.rsplit('.').next().unwrap_or_default().to_ascii_lowercase();
    let ext = ext.as_str();
    if file.mime.starts_with("image/")
        || matches!(ext, "png" | "jpg" | "jpeg" | "gif" | "svg" | "webp" | "bmp" | "heic" | "avif" | "tiff")
    {
        "image"
    } else if file.mime.starts_with("video/") || matches!(ext, "mov" | "webm" | "mp4" | "avi" | "mkv" | "m4v")
    {
        "video"
    } else if file.mime.starts_with("audio/")
        || matches!(ext, "wav" | "mp3" | "flac" | "ogg" | "m4a" | "opus" | "aac")
    {
        "audio"
    } else if matches!(ext, "zip" | "7z" | "rar" | "gz" | "bz2" | "tar" | "tgz" | "xz") {
        "archive"
    } else if file.mime.starts_with("text/")
        || matches!(
            ext,
            "pdf"
                | "txt"
                | "doc"
                | "docx"
                | "xls"
                | "xlsx"
                | "ppt"
                | "pptx"
                | "csv"
                | "tsv"
                | "odt"
                | "ods"
                | "odp"
                | "md"
                | "json"
                | "html"
                | "rtf"
                | "xml"
                | "hwp"
                | "hwpx"
        )
    {
        "document"
    } else {
        "other"
    }
}

// Expiry follows the latest send across *all* chats, never the visible page.
// Keep the order and seek predicate on each side of UNION ALL. Joining the
// file_transfers view first forces SQLite to sort the owner's entire history.
const ORIGINALS: &str =
    "SELECT a.*,a.id AS transfer_id,a.conversation_id AS transfer_chat,a.origin AS direction,
    a.created_at AS sent_at,c.title AS chat_title,
    (SELECT MAX(x.sent_at) FROM file_resends x WHERE x.owner_id=a.owner_id AND x.file_id=a.id) AS latest
    FROM attachments a LEFT JOIN conversations c ON a.conversation_id=c.id AND c.owner_id=a.owner_id
    WHERE a.owner_id=$1 AND a.removal='' AND a.conversation_id IS NOT NULL";
const RESENDS: &str =
    " UNION ALL SELECT a.*,t.id AS transfer_id,t.conversation_id AS transfer_chat,'assistant' AS direction,
    t.sent_at AS sent_at,c.title AS chat_title,
    (SELECT MAX(x.sent_at) FROM file_resends x WHERE x.owner_id=a.owner_id AND x.file_id=a.id) AS latest
    FROM file_resends t JOIN attachments a ON a.id=t.file_id AND a.owner_id=t.owner_id
    LEFT JOIN conversations c ON t.conversation_id=c.id AND c.owner_id=t.owner_id
    WHERE t.owner_id=$1 AND a.removal=''";

fn transfer(row: &sqlx::any::AnyRow, days: i64) -> Result<FileTransfer> {
    let kept = row.get::<i64, _>("kept") != 0;
    Ok(FileTransfer {
        transfer_id: row.get("transfer_id"),
        file: row_to(row)?,
        conversation: row.get("transfer_chat"),
        title: row.try_get("chat_title")?,
        received: row.get::<String, _>("direction") == "assistant",
        sent_at: row.get("sent_at"),
        kept,
        expires_at: (days > 0 && !kept).then(|| {
            row.get::<Option<i64>, _>("latest").unwrap_or(i64::MIN).max(row.get("created_at")) + days * 86400
        }),
    })
}

impl Attachments {
    pub(crate) async fn file_detail(&self, id: Uuid) -> Result<Option<FileTransfer>> {
        let days = self.days().await?;
        let sql = format!("{ORIGINALS} AND a.id=$2");
        sqlx::query(sqlx::AssertSqlSafe(sql))
            .bind(self.db.owner.to_string())
            .bind(id.to_string())
            .fetch_optional(&self.db.pool)
            .await?
            .map(|r| transfer(&r, days))
            .transpose()
    }

    // Capsule file_list retains its original complete-array contract.
    pub async fn timeline(&self) -> Result<FileTimeline> {
        self.timeline_page(TimelineRequest {
            query: Default::default(),
            after: None,
            limit: u32::MAX as usize,
        })
        .await
    }

    pub(crate) async fn timeline_page(&self, request: TimelineRequest) -> Result<FileTimeline> {
        let TimelineRequest { query, after, limit } = request;
        let days = self.days().await?;
        let owner = self.db.owner.to_string();
        // Continuations retain the first page's aggregate snapshot. These are
        // display values only, never used for authorization or query bounds.
        let (count, bytes) = if let Some(cursor) = after.as_ref().filter(|_| !query.summary) {
            (cursor.count, cursor.bytes)
        } else {
            let totals = sqlx::query("SELECT COUNT(*) AS n, CAST(COALESCE(SUM(size),0) AS BIGINT) AS bytes FROM attachments WHERE owner_id=$1 AND conversation_id IS NOT NULL AND removal=''")
            .bind(&owner).fetch_one(&self.db.pool).await?;
            (totals.get("n"), totals.get("bytes"))
        };
        let mut page =
            FileTimeline { days, count, bytes, transfers: Vec::new(), next_cursor: None, matches: 0 };
        if query.summary {
            return Ok(page);
        }
        let filters: Vec<_> = query.filters.split_terminator(',').collect();
        let formats = filters.iter().any(|f| FORMATS.contains(f));
        let filtered = !filters.is_empty() || !query.q.is_empty();
        let cutoff = after.as_ref().map_or_else(|| crate::chat::now() as i64 + 7 * 86400, |c| c.cutoff);
        let mut sql = ORIGINALS.to_owned();
        if let Some(c) = &after {
            sql.push_str(" AND (a.created_at,a.id)<($2,$3)");
            page.matches = c.matches;
        } else if !filtered {
            let resends: i64 = sqlx::query_scalar(
                "SELECT COUNT(*) FROM file_resends r JOIN attachments a
                 ON a.owner_id=r.owner_id AND a.id=r.file_id WHERE r.owner_id=$1 AND a.removal=''",
            )
            .bind(&owner)
            .fetch_one(&self.db.pool)
            .await?;
            page.matches = page.count + resends;
        }
        sql.push_str(RESENDS);
        if after.is_some() {
            sql.push_str(" AND (t.sent_at,t.id)<($2,$3)");
        }
        sql.push_str(" ORDER BY sent_at DESC,transfer_id DESC");
        if !filtered {
            sql.push_str(&format!(" LIMIT {}", limit as i64 + 1));
        }
        let mut rows = sqlx::query(sqlx::AssertSqlSafe(sql)).bind(&owner);
        if let Some(c) = &after {
            rows = rows.bind(c.sent).bind(c.id.to_string());
        }
        // SQLite lower() is ASCII-only. Stream metadata for exact Unicode results;
        // count only on the first filtered page, never collect the filtered set.
        let mut rows = rows.fetch(&self.db.pool);
        let mut more = false;
        while let Some(row) = rows.try_next().await? {
            let t = transfer(&row, days)?;
            if filtered {
                if filters.contains(&if t.received { "sent" } else { "received" })
                    || filters.contains(&"kept") && !t.kept
                    || filters.contains(&"soon") && t.expires_at.is_none_or(|e| e >= cutoff)
                    || filters.contains(&"deleted") && t.title.is_some()
                    || formats && !filters.contains(&format(&t.file))
                    || !query.q.is_empty()
                        && !t.file.name.to_lowercase().contains(&query.q)
                        && !t
                            .title
                            .as_deref()
                            .unwrap_or(&query.deleted_label)
                            .to_lowercase()
                            .contains(&query.q)
                {
                    continue;
                }
                if after.is_none() {
                    page.matches += 1;
                }
            }
            if page.transfers.len() < limit {
                page.transfers.push(t);
            } else {
                more = true;
                if !filtered || after.is_some() {
                    break;
                }
            }
        }
        if more {
            let last = page.transfers.last().context("missing transfer")?;
            page.next_cursor = Some(encode(TimelineCursor {
                q: query.q,
                filters: query.filters,
                deleted_label: query.deleted_label,
                cutoff,
                sent: last.sent_at,
                id: last.transfer_id.parse()?,
                matches: page.matches,
                count,
                bytes,
            })?);
        }
        Ok(page)
    }
}

#[derive(Serialize, Deserialize)]
struct GalleryCursor {
    chat: Uuid,
    position: i64,
    slot: i64,
    backwards: bool,
}
pub(crate) struct GalleryRequest {
    chat: Uuid,
    around: Option<Uuid>,
    cursor: Option<GalleryCursor>,
    limit: usize,
}
impl GalleryRequest {
    pub(crate) fn new(chat: Uuid, q: GalleryQuery) -> Result<Self> {
        let cursor = q.cursor.as_deref().map(decode::<GalleryCursor>).transpose()?;
        if let Some(c) = &cursor {
            ensure!(q.around.is_none() && c.chat == chat, "invalid gallery cursor");
        }
        Ok(Self { chat, around: q.around, cursor, limit: limit(q.limit)? })
    }
}

// Extract only references. Use the first transcript occurrence (including
// inherited files), not the upload timestamp or the most recent resend.
const SQLITE_REFS: &str = "SELECT e.position AS pos, j.key AS slot,json_extract(j.value,'$.id') AS file_id
    FROM entries e,json_each(e.payload,'$.attachments') j WHERE json_extract(e.payload,'$.type')='user'
    UNION ALL SELECT position,0,json_extract(payload,'$.file.id') FROM entries WHERE json_extract(payload,'$.type')='assistant_attachment'";
const PG_REFS: &str = "SELECT e.position AS pos,j.ord-1 AS slot,j.val->>'id' AS file_id
    FROM entries e,json_array_elements(e.payload::json->'attachments') WITH ORDINALITY AS j(val,ord) WHERE e.payload::json->>'type'='user'
    UNION ALL SELECT position,0,payload::json->'file'->>'id' FROM entries WHERE payload::json->>'type'='assistant_attachment'";

impl Attachments {
    #[cfg(test)]
    pub async fn gallery(&self, chat: Uuid) -> Result<Vec<Attachment>> {
        Ok(self.gallery_page(GalleryRequest::new(chat, Default::default())?).await?.items)
    }

    pub(crate) async fn gallery_page(&self, request: GalleryRequest) -> Result<GalleryPage> {
        let GalleryRequest { chat, around, cursor, limit } = request;
        let (refs, kind) = if self.db.sqlite {
            (SQLITE_REFS, "json_extract(payload,'$.type')")
        } else {
            (PG_REFS, "payload::json->>'type'")
        };
        let mut sql = format!("WITH entries AS (
             SELECT position,payload FROM conversation_entries WHERE owner_id=$1 AND conversation_id=$2 AND stream='items'
             AND (turn_number IS NOT NULL OR {kind}='assistant_attachment')),
             refs AS ({refs}), occurrences AS (
             SELECT pos,slot,file_id,ROW_NUMBER() OVER(PARTITION BY file_id ORDER BY pos,slot) AS occurrence FROM refs),
             ranked AS (SELECT r.pos,r.slot,r.file_id,ROW_NUMBER() OVER(ORDER BY r.pos,r.slot)-1 AS idx,COUNT(*) OVER() AS total
             FROM occurrences r JOIN attachments a ON a.owner_id=$1 AND a.id=r.file_id AND a.removal=''
             WHERE occurrence=1 AND EXISTS(SELECT 1 FROM conversation_file_access f WHERE f.owner_id=$1 AND f.conversation_id=$2 AND f.file_id=r.file_id))
             SELECT a.*,r.pos,r.slot,r.idx,r.total FROM ranked r JOIN attachments a ON a.owner_id=$1 AND a.id=r.file_id");
        let backwards = cursor.as_ref().is_some_and(|c| c.backwards);
        if cursor.is_some() {
            sql.push_str(if backwards {
                " WHERE (r.pos,r.slot)<($3,$4)"
            } else {
                " WHERE (r.pos,r.slot)>($3,$4)"
            });
        } else if around.is_some() {
            sql.push_str(&format!(
                " WHERE r.idx>=COALESCE((SELECT idx FROM ranked WHERE file_id=$3),0)-{}",
                limit / 2
            ));
        }
        sql.push_str(if backwards { " ORDER BY r.idx DESC" } else { " ORDER BY r.idx" });
        sql.push_str(&format!(" LIMIT {limit}"));
        let mut rows =
            sqlx::query(sqlx::AssertSqlSafe(sql)).bind(self.db.owner.to_string()).bind(chat.to_string());
        if let Some(c) = cursor {
            rows = rows.bind(c.position).bind(c.slot);
        } else if let Some(id) = around {
            rows = rows.bind(id.to_string());
        }
        let mut rows = rows.fetch_all(&self.db.pool).await?;
        if backwards {
            rows.reverse();
        }
        let mut page = GalleryPage {
            items: rows.iter().map(row_to).collect::<Result<_>>()?,
            start: 0,
            total: 0,
            previous_cursor: None,
            next_cursor: None,
        };
        if let (Some(first), Some(last)) = (rows.first(), rows.last()) {
            page.start = first.get("idx");
            page.total = first.get("total");
            let token = |r: &sqlx::any::AnyRow, backwards| {
                encode(GalleryCursor { chat, position: r.get("pos"), slot: r.get("slot"), backwards })
            };
            if page.start > 0 {
                page.previous_cursor = Some(token(first, true)?);
            }
            if last.get::<i64, _>("idx") + 1 < page.total {
                page.next_cursor = Some(token(last, false)?);
            }
        }
        Ok(page)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn tied_transfers_and_transcript_slots_seek_independently() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let files = Attachments::new(db.clone(), Arc::new(object_store::memory::InMemory::new()));
        let chat = crate::chat::Conversations::load(db.clone()).await?.create("Été 100%_", None).await?.id;
        let a = files.deliver(chat, "a.txt", vec![65]).await?;
        let b = files.deliver(chat, "b.txt", vec![66]).await?;
        let c = files.deliver(chat, "c.txt", vec![67]).await?;
        let draft = files.upload("draft.txt", vec![68]).await?;
        assert!(files.file_detail(draft.id).await?.is_none());
        sqlx::query("UPDATE attachments SET created_at=42 WHERE conversation_id IS NOT NULL")
            .execute(&db.pool)
            .await?;
        files.keep(b.id, true).await?;
        let summary = files
            .timeline_page(TimelineRequest::new(FileTimelineQuery { summary: true, ..Default::default() })?)
            .await?;
        assert_eq!((summary.count, summary.bytes, summary.transfers.len()), (3, 3, 0));
        let query = |cursor| FileTimelineQuery {
            q: "ÉTÉ 100%_".into(),
            filters: "document,image,received".into(),
            limit: Some(1),
            cursor,
            ..Default::default()
        };
        let mut page = files.timeline_page(TimelineRequest::new(query(None))?).await?;
        assert_eq!(page.matches, 3);
        assert!(
            TimelineRequest::new(FileTimelineQuery {
                cursor: page.next_cursor.clone(),
                ..Default::default()
            })
            .is_err()
        );
        let mut ids = vec![page.transfers[0].file.id];
        files.deliver(chat, "newer.txt", vec![69]).await?;
        while let Some(cursor) = page.next_cursor {
            page = files.timeline_page(TimelineRequest::new(query(Some(cursor)))?).await?;
            assert_eq!(page.transfers.len(), 1);
            ids.push(page.transfers[0].file.id);
        }
        let mut expected = vec![a.id, b.id, c.id];
        expected.sort_unstable_by(|x, y| y.cmp(x));
        assert_eq!(ids, expected);
        let kept = files
            .timeline_page(TimelineRequest::new(FileTimelineQuery {
                filters: "kept".into(),
                ..Default::default()
            })?)
            .await?;
        assert_eq!(kept.matches, 1);
        assert_eq!(kept.transfers[0].file.id, b.id);
        let payload = serde_json::json!({"type":"user","text":"","attachments":[c,a,b,a,draft]});
        sqlx::query("INSERT INTO conversation_entries(owner_id,conversation_id,stream,position,turn_number,payload) VALUES($1,$2,'items',0,1,$3)")
            .bind(db.owner.to_string()).bind(chat.to_string()).bind(payload.to_string()).execute(&db.pool).await?;
        let gallery =
            |around, cursor| GalleryRequest::new(chat, GalleryQuery { around, cursor, limit: Some(1) });
        let middle = files.gallery_page(gallery(Some(a.id), None)?).await?;
        assert_eq!((middle.start, middle.total, middle.items[0].id), (1, 3, a.id));
        assert_eq!(files.gallery_page(gallery(None, middle.previous_cursor)?).await?.items[0].id, c.id);
        assert_eq!(files.gallery_page(gallery(None, middle.next_cursor)?).await?.items[0].id, b.id);
        Ok(())
    }
}
