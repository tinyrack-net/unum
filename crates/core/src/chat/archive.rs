use super::*;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use unum_proto::client::ArchiveQuery;

#[derive(Serialize, Deserialize)]
struct Cursor {
    q: String,
    archived_at: i64,
    id: Uuid,
}

pub(crate) struct ArchiveRequest {
    q: String,
    after: Option<Cursor>,
    limit: u32,
}

impl TryFrom<ArchiveQuery> for ArchiveRequest {
    type Error = &'static str;

    fn try_from(query: ArchiveQuery) -> Result<Self, Self::Error> {
        let limit = query.limit.unwrap_or(50);
        let q = query.q.trim().to_owned();
        if !(1..=200).contains(&limit) || q.len() > 512 || q.contains('\0') {
            return Err("invalid archive query");
        }
        let after = if let Some(token) = query.cursor {
            let bytes = URL_SAFE_NO_PAD.decode(token).map_err(|_| "invalid cursor")?;
            let cursor: Cursor = serde_json::from_slice(&bytes).map_err(|_| "invalid cursor")?;
            if cursor.q != q {
                return Err("cursor belongs to a different search");
            }
            Some(cursor)
        } else {
            None
        };
        Ok(Self { q, after, limit })
    }
}

impl Conversations {
    // The capsule archive_list contract still returns the entire array.
    pub async fn archived(&self) -> Result<ArchiveList> {
        self.archive_page(ArchiveRequest { q: String::new(), after: None, limit: u32::MAX }).await
    }

    pub(crate) async fn archive_page(&self, request: ArchiveRequest) -> Result<ArchiveList> {
        let ArchiveRequest { q, after, limit } = request;
        let days = self.archive_days().await?;
        let mut sql = String::from(
            "SELECT c.id,c.is_main,c.title,c.created_at,c.updated_at,c.project_id,c.archived_at,p.name AS project_name \
             FROM conversations c LEFT JOIN projects p ON p.owner_id=c.owner_id AND p.id=c.project_id \
             WHERE c.owner_id=$1 AND c.archived_at IS NOT NULL",
        );
        if after.is_some() {
            sql.push_str(" AND (c.archived_at<$2 OR (c.archived_at=$2 AND c.id>$3))");
        }
        if !q.is_empty() {
            let n = if after.is_some() { 4 } else { 2 };
            sql.push_str(&format!(
                " AND (lower(c.title) LIKE lower(${n}) ESCAPE '!' OR lower(p.name) LIKE lower(${n}) ESCAPE '!')"
            ));
        }
        sql.push_str(&format!(" ORDER BY c.archived_at DESC,c.id LIMIT {}", i64::from(limit) + 1));
        let mut query = sqlx::query(sqlx::AssertSqlSafe(sql)).bind(self.db.owner.to_string());
        if let Some(cursor) = after {
            query = query.bind(cursor.archived_at).bind(cursor.id.to_string());
        }
        if !q.is_empty() {
            query = query.bind(format!("%{}%", q.replace('!', "!!").replace('%', "!%").replace('_', "!_")));
        }
        let rows = query.fetch_all(&self.db.pool).await?;
        let more = rows.len() > limit as usize;
        let mut conversations = Vec::with_capacity(rows.len());
        for row in rows.into_iter().take(limit as usize) {
            conversations.push(ArchivedConversation {
                conversation: summary_from(&row)?,
                archived_at: row.try_get("archived_at")?,
                project_name: row.try_get("project_name")?,
            });
        }
        let next_cursor = if more {
            let last = conversations.last().context("missing archive cursor")?;
            let cursor = Cursor { q, archived_at: last.archived_at, id: last.conversation.id };
            Some(URL_SAFE_NO_PAD.encode(serde_json::to_vec(&cursor)?))
        } else {
            None
        };
        Ok(ArchiveList { days, conversations, next_cursor })
    }

    pub(crate) async fn project_archive_count(&self, project: Uuid) -> Result<i64> {
        Ok(sqlx::query_scalar("SELECT COUNT(*) FROM conversations WHERE owner_id=$1 AND project_id=$2 AND archived_at IS NOT NULL")
            .bind(self.db.owner.to_string()).bind(project.to_string()).fetch_one(&self.db.pool).await?)
    }

    pub(crate) async fn due_count(&self, days: i64) -> Result<i64> {
        Ok(sqlx::query_scalar("SELECT COUNT(*) FROM conversations WHERE owner_id=$1 AND archived_at <= $2")
            .bind(self.db.owner.to_string())
            .bind(now() as i64 - days * 86400)
            .fetch_one(&self.db.pool)
            .await?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn archive_cursor_search_and_counts_cover_all_pages() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let project = Uuid::new_v4();
        seed_project(&db, project).await?;
        let mut ids = vec![];
        for title in ["%_!", "one", "two"] {
            let id = chats.create(title, Some(project)).await?.id;
            assert!(chats.archive(id).await?);
            ids.push(id);
        }
        ids.sort();
        let global = chats.create("global", None).await?.id;
        assert!(chats.archive(global).await?);
        sqlx::query("UPDATE conversations SET archived_at=1 WHERE project_id=$1")
            .bind(project.to_string())
            .execute(&db.pool)
            .await?;
        assert_eq!(chats.project_archive_count(project).await?, 3);
        assert_eq!(chats.due_count(7).await?, 3);
        let page = |q: &str, cursor| {
            ArchiveRequest::try_from(ArchiveQuery { q: q.into(), cursor, limit: Some(2) }).unwrap()
        };
        let first = chats.archive_page(page("TeSt", None)).await?;
        assert_eq!(first.conversations.iter().map(|c| c.conversation.id).collect::<Vec<_>>(), ids[..2]);
        assert_eq!(first.conversations[0].project_name.as_deref(), Some("test"));
        assert!(first.next_cursor.is_some());
        assert!(
            ArchiveRequest::try_from(ArchiveQuery {
                cursor: first.next_cursor.clone(),
                ..Default::default()
            })
            .is_err()
        );
        assert!(chats.restore(ids[1]).await?);
        let last = chats.archive_page(page("TeSt", first.next_cursor)).await?;
        assert_eq!(last.conversations.len(), 1);
        assert_eq!(last.conversations[0].conversation.id, ids[2]);
        assert!(last.next_cursor.is_none());
        assert!(chats.archive(ids[1]).await?);
        assert_eq!(chats.archive_page(page("%_!", None)).await?.conversations.len(), 1);
        Ok(())
    }
}
