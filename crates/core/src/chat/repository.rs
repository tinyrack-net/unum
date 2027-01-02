use super::*;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use unum_proto::client::ConversationPageQuery;

#[derive(Serialize, Deserialize)]
struct Cursor {
    project: Option<Uuid>,
    updated_at: i64,
    created_at: i64,
    id: Uuid,
}

pub(crate) struct PageRequest {
    project: Option<Uuid>,
    after: Option<Cursor>,
    limit: u32,
}

impl TryFrom<ConversationPageQuery> for PageRequest {
    type Error = &'static str;

    fn try_from(query: ConversationPageQuery) -> Result<Self, Self::Error> {
        let limit = query.limit.unwrap_or(50);
        if !(1..=200).contains(&limit) {
            return Err("limit must be between 1 and 200");
        }
        let after = if let Some(token) = query.cursor {
            let bytes = URL_SAFE_NO_PAD.decode(token).map_err(|_| "invalid cursor")?;
            let cursor: Cursor = serde_json::from_slice(&bytes).map_err(|_| "invalid cursor")?;
            if cursor.project != query.project {
                return Err("cursor belongs to a different scope");
            }
            Some(cursor)
        } else {
            None
        };
        Ok(Self { project: query.project, after, limit })
    }
}

/// A project is a filter, not a tenant boundary. Only startup recovery is global.
pub(super) struct ConversationRepository(pub(super) Db);

macro_rules! interrupted_ids {
    () => {
        "SELECT owner_id,id FROM conversations WHERE running <> 0 AND archived_at IS NULL"
    };
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Recovery {
    Foreground,
    DetachedOnly,
}

impl ConversationRepository {
    pub(super) async fn interrupted(&self) -> Result<Vec<(String, String)>> {
        Ok(sqlx::query_as(interrupted_ids!()).fetch_all(&self.0.pool).await?)
    }

    pub(super) async fn load(
        &self,
        id: Uuid,
    ) -> Result<Option<(Stored, entries::Progress, ConversationActivity, Option<Recovery>)>> {
        let mut tx = self.0.pool.begin().await?;
        let Some(row) = sqlx::query(
            "SELECT id, is_main, title, created_at, updated_at, history_count, item_count, project_id, scheduled, running, usage, activity, background_reports, goal FROM conversations WHERE id=$1 AND owner_id=$2 AND archived_at IS NULL",
        )
        .bind(id.to_string()).bind(self.0.owner.to_string())
        .fetch_optional(&mut *tx)
        .await? else { return Ok(None) };
        let (mut stored, mut progress) = entries::decode(&mut tx, self.0.owner, &row).await?;
        tx.commit().await?;
        let status = activity_from(&row, id)?;
        // Old records can contain an unfinished delegation even without the running bit.
        let running = row.try_get::<i64, _>("running")?;
        let mut interrupted = running != 0;
        // A detached-only crash must not turn an already completed parent
        // into an interrupted, resumable turn or increment its unread badge.
        let recovery = if running == 2 { Recovery::DetachedOnly } else { Recovery::Foreground };
        for (index, item) in stored.items.iter_mut().enumerate() {
            match item {
                TranscriptItem::Tool { name, ok: None, .. }
                    if matches!(name.as_str(), "subagent_run" | "subagent_spawn" | "subagent_resume") =>
                {
                    interrupted = true
                }
                TranscriptItem::Subagent { run } if run.status.active() => {
                    run.status = unum_proto::subagents::Status::Interrupted;
                    run.finished_at = Some(now());
                    progress.mark(index);
                    interrupted = true;
                }
                _ => {}
            }
        }
        if interrupted {
            stored.interrupt(&mut progress, recovery);
        }
        Ok(Some((stored, progress, status, interrupted.then_some(recovery))))
    }

    pub(super) async fn list(&self) -> Result<Vec<ConversationSummary>> {
        let rows = sqlx::query(
            "SELECT id, is_main, title, created_at, updated_at, project_id FROM conversations \
             WHERE owner_id=$1 AND archived_at IS NULL AND scheduled=0 ORDER BY updated_at DESC, created_at DESC, id",
        ).bind(self.0.owner.to_string())
        .fetch_all(&self.0.pool)
        .await?;
        rows.iter().map(summary_from).collect()
    }

    pub(super) async fn summary(&self, id: Uuid) -> Result<Option<ConversationSummary>> {
        sqlx::query(
            "SELECT id, is_main, title, created_at, updated_at, project_id FROM conversations \
             WHERE id=$1 AND owner_id=$2 AND archived_at IS NULL AND scheduled=0",
        )
        .bind(id.to_string())
        .bind(self.0.owner.to_string())
        .fetch_optional(&self.0.pool)
        .await?
        .as_ref()
        .map(summary_from)
        .transpose()
    }

    pub(super) async fn project_count(&self, project: Uuid) -> Result<i64> {
        Ok(sqlx::query_scalar(
            "SELECT COUNT(*) FROM conversations WHERE project_id=$1 AND owner_id=$2 AND archived_at IS NULL AND scheduled=0",
        )
        .bind(project.to_string()).bind(self.0.owner.to_string())
        .fetch_one(&self.0.pool)
        .await?)
    }

    pub(super) async fn page(&self, request: PageRequest) -> Result<ConversationPage> {
        let PageRequest { project, after, limit } = request;
        macro_rules! page_sql {
            ($scope:literal, $seek:expr, $limit:literal) => {
                concat!(
                    "SELECT id, is_main, title, created_at, updated_at, project_id FROM conversations ",
                    "WHERE owner_id=$1 AND archived_at IS NULL AND scheduled=0 AND is_main=0 AND ",
                    $scope,
                    $seek,
                    " ORDER BY updated_at DESC, created_at DESC, id LIMIT ",
                    $limit
                )
            };
        }
        // Timestamps descend, but the final tie-breaker ascends.
        macro_rules! seek {
            ($u:literal, $c:literal, $id:literal) => {
                concat!(
                    " AND (updated_at, created_at) <= (",
                    $u,
                    ",",
                    $c,
                    ") AND ((updated_at, created_at) < (",
                    $u,
                    ",",
                    $c,
                    ") OR id > ",
                    $id,
                    ")"
                )
            };
        }
        let sql = match (project.is_some(), after.is_some()) {
            (false, false) => page_sql!("project_id IS NULL", "", "$2"),
            (false, true) => page_sql!("project_id IS NULL", seek!("$2", "$3", "$4"), "$5"),
            (true, false) => page_sql!("project_id=$2", "", "$3"),
            (true, true) => page_sql!("project_id=$2", seek!("$3", "$4", "$5"), "$6"),
        };
        let main = if project.is_none() && after.is_none() {
            let row = sqlx::query(
                "SELECT id, is_main, title, created_at, updated_at, project_id FROM conversations WHERE owner_id=$1 AND is_main=1",
            )
            .bind(self.0.owner.to_string())
            .fetch_one(&self.0.pool)
            .await?;
            Some(summary_from(&row)?)
        } else {
            None
        };
        let mut query = sqlx::query(sql).bind(self.0.owner.to_string());
        if let Some(project) = project {
            query = query.bind(project.to_string());
        }
        if let Some(cursor) = after {
            query = query.bind(cursor.updated_at).bind(cursor.created_at).bind(cursor.id.to_string());
        }
        let rows = query.bind(i64::from(limit) + 1).fetch_all(&self.0.pool).await?;
        let mut items = rows.iter().map(summary_from).collect::<Result<Vec<_>>>()?;
        let next_cursor = if items.len() > limit as usize {
            items.pop();
            let last = &items[limit as usize - 1];
            Some(URL_SAFE_NO_PAD.encode(serde_json::to_vec(&Cursor {
                project,
                updated_at: last.updated_at as i64,
                created_at: last.created_at as i64,
                id: last.id,
            })?))
        } else {
            None
        };
        Ok(ConversationPage { main, items, next_cursor })
    }

    pub(super) async fn project_ids(&self, project: Uuid) -> Result<Vec<Uuid>> {
        let ids: Vec<String> = sqlx::query_scalar(
            "SELECT id FROM conversations WHERE project_id=$1 AND owner_id=$2 AND archived_at IS NULL AND scheduled=0",
        )
        .bind(project.to_string()).bind(self.0.owner.to_string())
        .fetch_all(&self.0.pool)
        .await?;
        ids.into_iter().map(|id| Ok(id.parse()?)).collect()
    }
}

pub(super) fn activity_from(row: &sqlx::postgres::PgRow, id: Uuid) -> Result<ConversationActivity> {
    // The conversation row is authoritative even for activity saved before project attribution.
    let project = row.try_get::<Option<String>, _>("project_id")?.map(|p| p.parse()).transpose()?;
    let Some(data) = row.try_get::<Option<String>, _>("activity")? else {
        return Ok(ConversationActivity { id, project, ..Default::default() });
    };
    let status: ConversationActivity = serde_json::from_str(&data)?;
    anyhow::ensure!(status.id == id, "activity id mismatch");
    Ok(ConversationActivity { project, ..status })
}

#[cfg(test)]
#[tokio::test]
async fn recovery_uses_partial_index_with_many_idle_rows() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    sqlx::query(
        "WITH RECURSIVE ids(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM ids WHERE i<100000) \
         INSERT INTO conversations(id,title,created_at,updated_at,owner_id) \
         SELECT '00000000-0000-4000-8000-' || lpad(i::text,12,'0'),'cold',0,0,$1 FROM ids",
    )
    .bind(db.owner.to_string())
    .execute(&db.pool)
    .await?;
    sqlx::query("ANALYZE conversations").execute(&db.pool).await?;
    let plan = sqlx::query(concat!("EXPLAIN ", interrupted_ids!())).fetch_all(&db.pool).await?;
    assert!(plan.iter().any(|row| row.get::<String, _>(0).contains("conversations_interrupted")));
    let chats = Conversations::load(db).await?;
    assert!(chats.repository.interrupted().await?.is_empty());
    Ok(())
}

#[cfg(test)]
mod page_tests {
    use super::*;

    fn request(project: Option<Uuid>, cursor: Option<String>, limit: u32) -> PageRequest {
        ConversationPageQuery { project, cursor, limit: Some(limit) }.try_into().unwrap()
    }

    #[test]
    fn validates_page_parameters() {
        assert_eq!(PageRequest::try_from(ConversationPageQuery::default()).unwrap().limit, 50);
        for limit in [0, 201] {
            assert!(
                PageRequest::try_from(ConversationPageQuery { limit: Some(limit), ..Default::default() })
                    .is_err()
            );
        }
        for token in ["", "!", "e30"] {
            assert!(
                PageRequest::try_from(ConversationPageQuery {
                    cursor: Some(token.into()),
                    ..Default::default()
                })
                .is_err()
            );
        }
    }

    #[tokio::test]
    async fn scopes_and_seeks_without_loading_transcripts() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let project = Uuid::new_v4();
        let other = Uuid::new_v4();
        seed_project(&db, project).await?;
        seed_project(&db, other).await?;
        let id = Uuid::from_u128;
        for (n, created, updated, scope) in [
            (1, 1, 4, None),
            (2, 2, 4, None),
            (3, 2, 4, None),
            (4, 3, 3, None),
            (5, 1, 9, Some(project)),
            (6, 1, 8, Some(project)),
            (7, 1, 9, Some(other)),
            (8, 1, 9, None),
            (9, 1, 9, Some(project)),
        ] {
            sqlx::query("INSERT INTO conversations (id,title,created_at,updated_at,project_id,item_count,scheduled,archived_at,owner_id) \
                VALUES ($1,'cold',$2,$3,$4,1,$5,$6,$7)")
                .bind(id(n).to_string()).bind(created).bind(updated).bind(scope.map(|p| p.to_string()))
                .bind(i64::from(n == 8)).bind((n == 9).then_some(10_i64)).bind(db.owner.to_string()).execute(&db.pool).await?;
        }
        let chats = Conversations::load(db.clone()).await?;
        assert_eq!(chats.list().await?.len(), 8);
        let mut cursor = None;
        for n in [2, 3, 1, 4] {
            let page = chats.page(request(None, cursor, 1)).await?;
            assert_eq!(page.main.is_some(), n == 2);
            assert_eq!(page.items.len(), 1);
            assert_eq!(page.items[0].id, id(n));
            cursor = page.next_cursor;
            assert_eq!(cursor.is_some(), n != 4);
        }
        let first = chats.page(request(Some(project), None, 1)).await?;
        assert_eq!(chats.project_count(project).await?, 2);
        assert!(first.main.is_none());
        assert_eq!(first.items[0].id, id(5));
        let cursor = first.next_cursor.unwrap();
        assert!(
            PageRequest::try_from(ConversationPageQuery {
                cursor: Some(cursor.clone()),
                ..Default::default()
            })
            .is_err()
        );
        let second = chats.page(request(Some(project), Some(cursor.clone()), 1)).await?;
        assert_eq!(second.items[0].id, id(6));
        assert!(second.next_cursor.is_none());
        assert_eq!(chats.summary(id(6)).await?.unwrap().project, Some(project));
        assert!(chats.current(id(6)).is_none());
        for n in [8, 9, 10] {
            assert!(chats.summary(id(n)).await?.is_none());
        }
        sqlx::query("UPDATE conversations SET archived_at=10 WHERE id=$1")
            .bind(id(6).to_string())
            .execute(&db.pool)
            .await?;
        let empty = chats.page(request(Some(project), Some(cursor), 1)).await?;
        assert_eq!(chats.project_count(project).await?, 1);
        assert!(empty.items.is_empty() && empty.next_cursor.is_none());
        let unknown = chats.page(request(Some(Uuid::new_v4()), None, 50)).await?;
        assert!(unknown.items.is_empty() && unknown.next_cursor.is_none());
        Ok(())
    }
}
