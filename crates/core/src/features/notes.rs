use crate::db::Db;
use anyhow::{Result, ensure};
use sqlx::{Row, postgres::PgRow};
use unum_proto::features::*;
use uuid::Uuid;

pub struct Notes<'a> {
    pub db: &'a Db,
    pub project: Option<Uuid>,
}
fn note(row: PgRow) -> Result<Note> {
    Ok(Note {
        id: row.get::<String, _>("id").parse()?,
        project_id: row.get::<Option<String>, _>("project_id").map(|p| p.parse()).transpose()?,
        title: row.get("title"),
        content: row.get("content"),
        revision: row.get("revision"),
        created_at: row.get("created_at"),
        updated_at: row.get("updated_at"),
    })
}
impl Notes<'_> {
    fn scope(&self) -> String {
        self.project.map(|p| p.to_string()).unwrap_or_default()
    }
    pub async fn read(&self, id: Uuid) -> Result<Option<Note>> {
        self.read_filtered(id, Some(self.scope())).await
    }
    pub(super) async fn read_any(&self, id: Uuid) -> Result<Option<Note>> {
        self.read_filtered(id, None).await
    }
    async fn read_filtered(&self, id: Uuid, scope: Option<String>) -> Result<Option<Note>> {
        sqlx::query("SELECT * FROM notes WHERE owner_id=$3 AND id=$1 AND (CAST($2 AS TEXT) IS NULL OR project_id IS NULL OR project_id=$2)")
            .bind(id.to_string())
            .bind(scope).bind(self.db.owner.to_string())
            .fetch_optional(&self.db.pool)
            .await?
            .map(note)
            .transpose()
    }
    pub async fn search(&self, q: SearchNotes) -> Result<Hits> {
        self.search_filtered(q, Some(self.scope())).await
    }
    pub(super) async fn search_all(&self, q: SearchNotes) -> Result<Hits> {
        self.search_filtered(q, None).await
    }
    async fn search_filtered(&self, q: SearchNotes, scope: Option<String>) -> Result<Hits> {
        let limit = q.limit.unwrap_or(10).clamp(1, 50) as usize;
        let mut sql = String::from(
            "SELECT id,project_id,title,substr(content,1,180) AS excerpt,updated_at FROM notes WHERE owner_id=$2 AND (CAST($1 AS TEXT) IS NULL OR project_id IS NULL OR project_id=$1)",
        );
        let terms: Vec<_> = q.query.split_whitespace().collect();
        ensure!(terms.len() <= 12 && q.query.len() <= 512, "search query too long");
        let mut rank = vec![];
        let mut patterns = vec![];
        for (i, term) in terms.iter().enumerate() {
            let n = i + 3;
            let title = format!("lower(title) LIKE lower(${n}) ESCAPE '!'");
            sql.push_str(&format!(" AND ({title} OR lower(content) LIKE lower(${n}) ESCAPE '!')"));
            rank.push(format!("CASE WHEN {title} THEN 1 ELSE 0 END"));
            patterns.push(format!("%{}%", term.replace('!', "!!").replace('%', "!%").replace('_', "!_")));
        }
        sql.push_str(" ORDER BY ");
        if !rank.is_empty() {
            sql.push_str(&format!("{} DESC, ", rank.join(" + ")));
        }
        sql.push_str(&format!("updated_at DESC,id LIMIT {} OFFSET {}", limit + 1, q.offset));
        // Only numeric placeholder indexes, bounded numeric pagination and static SQL are interpolated.
        let mut query = sqlx::query(sqlx::AssertSqlSafe(sql)).bind(scope).bind(self.db.owner.to_string());
        for p in patterns {
            query = query.bind(p);
        }
        let rows = query.fetch_all(&self.db.pool).await?;
        let has_more = rows.len() > limit;
        let mut results = vec![];
        for row in rows.into_iter().take(limit) {
            results.push(NoteHit {
                id: row.get::<String, _>("id").parse()?,
                project_id: row.get::<Option<String>, _>("project_id").map(|p| p.parse()).transpose()?,
                title: row.get("title"),
                excerpt: row.get("excerpt"),
                updated_at: row.get("updated_at"),
            });
        }
        Ok(Hits { results, has_more })
    }
    pub async fn write(&self, n: WriteNote) -> Result<Option<Note>> {
        let title = n.title.trim();
        ensure!(
            !title.is_empty()
                && title.chars().count() <= 160
                && !n.content.trim().is_empty()
                && n.content.len() <= 32768
                && !title.contains('\0')
                && !n.content.contains('\0'),
            "expected title (1–160 characters) and content (1–32768 bytes)"
        );
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)?.as_millis() as i64;
        let row =
            match (n.id, n.revision) {
                (None, None) => sqlx::query(
                    "INSERT INTO notes(id,project_id,title,content,revision,created_at,updated_at,owner_id) \
 SELECT $1,$2,$3,$4,1,$5,$5,$6 \
 WHERE CAST($2 AS TEXT) IS NULL OR EXISTS (SELECT 1 FROM projects WHERE id=$2 AND owner_id=$6) RETURNING *",
                )
                .bind(Uuid::new_v4().to_string())
                .bind(self.project.map(|p| p.to_string()))
                .bind(title)
                .bind(n.content)
                .bind(now)
                .bind(self.db.owner.to_string())
                .fetch_optional(&self.db.pool)
                .await?,
                (Some(id), Some(rev)) => {
                    sqlx::query(
                        "UPDATE notes SET title=$1,content=$2,updated_at=$3,revision=revision+1 \
 WHERE owner_id=$7 AND id=$4 AND revision=$5 AND coalesce(project_id,'')=$6 RETURNING *",
                    )
                    .bind(title)
                    .bind(n.content)
                    .bind(now)
                    .bind(id.to_string())
                    .bind(rev)
                    .bind(self.scope())
                    .bind(self.db.owner.to_string())
                    .fetch_optional(&self.db.pool)
                    .await?
                }
                _ => anyhow::bail!("supply both id and revision to update"),
            };
        if row.is_some() {
            self.db.changed("notes");
        }
        row.map(note).transpose()
    }
    pub async fn delete(&self, id: Uuid, revision: i64) -> Result<bool> {
        let deleted = sqlx::query(
            "DELETE FROM notes WHERE owner_id=$4 AND id=$1 AND revision=$2 AND coalesce(project_id,'')=$3",
        )
        .bind(id.to_string())
        .bind(revision)
        .bind(self.scope())
        .bind(self.db.owner.to_string())
        .execute(&self.db.pool)
        .await?
        .rows_affected()
            == 1;
        if deleted {
            self.db.changed("notes");
        }
        Ok(deleted)
    }
}
