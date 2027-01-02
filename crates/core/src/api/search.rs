//! Owner search over persisted, client-visible data. Never match raw JSON, model
//! history, tool payloads, schedule actions, connection strings or credentials.
use super::*;
use crate::chat::search::{MessageText, candidates, excerpt};
use crate::db::Db;
use axum::extract::Query;
use futures::TryStreamExt;
use sqlx::Row;
use unum_proto::client::{SearchHit, SearchPage, SearchQuery, SearchScope, SearchScope::*};

pub(super) async fn search(
    Extension(app): Extension<AppState>,
    _: Authed,
    Query(query): Query<SearchQuery>,
) -> Result<impl IntoResponse, ApiError> {
    if query.q.chars().count() > 256 {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "search query too long"));
    }
    let page = collect(&app, query)
        .await
        .map_err(|_| ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "search unavailable"))?;
    Ok(([(axum::http::header::CACHE_CONTROL, "private, no-store")], Json(page)))
}

async fn collect(app: &UserScope, query: SearchQuery) -> anyhow::Result<SearchPage> {
    let mut result = SearchPage::default();
    let phrase = normalize(&query.q);
    for mut page in windows(&query, &phrase) {
        scan(app, &mut page).await?;
        if page.seek() {
            scan(app, &mut page).await?;
        }
        page.finish(&mut result);
    }
    Ok(result)
}

fn normalize(q: &str) -> String {
    q.split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase()
}

fn windows<'a>(query: &SearchQuery, phrase: &'a str) -> impl Iterator<Item = Window<'a>> {
    let scope = query.scope;
    let offset = query.offset;
    [Chat, Note, File, Project, Capsule, Skill, Schedule, Env, Mcp]
        .into_iter()
        .filter(move |kind| scope == All || *kind == scope)
        .map(move |kind| Window::new(kind, phrase, if scope == All { 4 } else { 25 }, offset))
}

async fn scan(app: &UserScope, page: &mut Window<'_>) -> anyhow::Result<()> {
    let db = &app.store.db;
    match page.kind {
        Chat => chats(db, page).await?,
        Note | File => documents(db, page).await?,
        Skill => {
            // Includes built-ins and excludes shadowed user skills.
            let mut skills = app.skills.list().await?;
            skills.sort_by_key(|s| (std::cmp::Reverse(s.updated_at), s.id));
            for s in skills {
                if page.metadata(s.id, s.name, s.description, None) {
                    break;
                }
            }
        }
        Env => {
            let mut envs = app.hub.all().await?;
            envs.sort_by(|a, b| a.name.cmp(&b.name));
            for e in envs {
                if page.metadata(
                    &e.name,
                    e.display_name,
                    format!("{} {}", e.name, e.description).trim_end().into(),
                    None,
                ) {
                    break;
                }
            }
        }
        Project | Capsule | Schedule | Mcp => metadata(db, page).await?,
        All => unreachable!(),
    }
    Ok(())
}

async fn metadata(db: &Db, page: &mut Window<'_>) -> anyhow::Result<()> {
    #[derive(serde::Deserialize)]
    struct TaskName {
        name: String,
        project_id: Option<Uuid>,
    }
    let sql = match page.kind {
        Project => {
            "SELECT id,name AS title,env || ': ' || path AS detail FROM projects WHERE owner_id=$1 ORDER BY updated_at DESC,id"
        }
        Capsule => {
            "SELECT id,title,CASE WHEN title=id THEN description WHEN description='' THEN id ELSE id || ' · ' || description END AS detail FROM capsule_projects WHERE owner_id=$1 ORDER BY title,id"
        }
        Schedule => "SELECT id,definition FROM scheduled_tasks WHERE owner_id=$1 ORDER BY updated_at DESC,id",
        Mcp => {
            "SELECT id,title,name AS detail FROM mcp_servers WHERE owner_id=$1 ORDER BY updated_at DESC,id"
        }
        _ => unreachable!(),
    };
    let mut rows = page.rows(db, sql).fetch(&db.pool);
    while let Some(row) = rows.try_next().await? {
        let (title, detail, project) = if page.kind == Schedule {
            let task: TaskName = serde_json::from_str(&row.try_get::<String, _>("definition")?)?;
            (task.name, String::new(), task.project_id)
        } else {
            (row.try_get("title")?, row.try_get("detail")?, None)
        };
        if page.metadata(row.try_get::<String, _>("id")?, title, detail, project) {
            break;
        }
    }
    Ok(())
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Rank {
    Exact,
    Prefix,
    Contains,
    Metadata,
    Body,
}

#[derive(Default)]
struct Bucket {
    seen: usize,
    skip: usize,
    items: Vec<SearchHit>,
}
struct Window<'a> {
    kind: SearchScope,
    needle: &'a str,
    terms: Vec<&'a str>,
    limit: usize,
    buckets: [Bucket; 5],
    more: bool,
    replay: Option<Rank>,
}

impl<'a> Window<'a> {
    fn new(kind: SearchScope, needle: &'a str, limit: usize, offset: usize) -> Self {
        let mut buckets: [Bucket; 5] = Default::default();
        // No rank precedes an exact match, even before the scan finishes.
        buckets[Rank::Exact as usize].skip = offset;
        Self {
            kind,
            needle,
            terms: needle.split_whitespace().collect(),
            limit,
            buckets,
            more: false,
            replay: None,
        }
    }

    // Only empty searches preserve SQL order without filtering or ranking.
    // Consume the offset once and retain one lookahead row for `more`.
    fn rows(
        &mut self,
        db: &Db,
        sql: &'static str,
    ) -> sqlx::query::Query<'static, sqlx::Postgres, sqlx::postgres::PgArguments> {
        if !self.needle.is_empty() {
            return sqlx::query(sql).bind(db.owner.to_string());
        }
        let offset = std::mem::take(&mut self.buckets[Rank::Exact as usize].skip);
        sqlx::query(sqlx::AssertSqlSafe(format!("{sql} LIMIT $2 OFFSET $3")))
            .bind(db.owner.to_string())
            .bind((self.limit + 1) as i64)
            .bind(i64::try_from(offset).unwrap_or(i64::MAX))
    }

    fn item(&self, id: String, title: String, detail: String, project: Option<Uuid>) -> SearchHit {
        SearchHit {
            kind: self.kind,
            id,
            title,
            detail,
            project,
            index: None,
            count: 0,
            snippet: String::new(),
        }
    }

    fn metadata(&mut self, id: impl ToString, title: String, detail: String, project: Option<Uuid>) -> bool {
        self.push(self.item(id.to_string(), title, detail, project))
    }

    fn rank(&self, hit: &SearchHit) -> Option<Rank> {
        if self.needle.is_empty() {
            return Some(Rank::Exact);
        }
        let title = hit.title.to_lowercase();
        if title == self.needle {
            return Some(Rank::Exact);
        }
        if title.starts_with(self.needle) {
            return Some(Rank::Prefix);
        }
        if self.terms.iter().all(|t| title.contains(t)) {
            return Some(Rank::Contains);
        }
        if !hit.detail.is_empty() {
            let detail = hit.detail.to_lowercase();
            if self.terms.iter().all(|t| title.contains(t) || detail.contains(t)) {
                return Some(Rank::Metadata);
            }
        }
        (!hit.snippet.is_empty()).then_some(Rank::Body)
    }

    fn push(&mut self, hit: SearchHit) -> bool {
        let Some(rank) = self.rank(&hit) else {
            return false;
        };
        if let Some(target) = self.replay
            && target != rank
        {
            return false;
        }
        let bucket = &mut self.buckets[rank as usize];
        bucket.seen += 1;
        if bucket.seen > bucket.skip && bucket.items.len() < self.limit {
            bucket.items.push(hit);
        }
        if self.replay.is_some() {
            return bucket.items.len() == self.limit;
        }
        rank == Rank::Exact && bucket.seen.saturating_sub(bucket.skip) > self.limit
    }

    // Keep just the first page per rank in source order. Only the rank containing
    // a nonzero offset can need another scan; never allocate based on user offset.
    fn seek(&mut self) -> bool {
        let mut offset = self.buckets[Rank::Exact as usize].skip;
        let total: usize = self.buckets.iter().map(|b| b.seen).sum();
        self.more = total.saturating_sub(offset) > self.limit;
        for rank in [Rank::Exact, Rank::Prefix, Rank::Contains, Rank::Metadata, Rank::Body] {
            let b = &mut self.buckets[rank as usize];
            if offset >= b.seen {
                offset -= b.seen;
                b.items.clear();
                continue;
            }
            if offset == 0 || rank == Rank::Exact {
                break;
            }
            if b.seen <= self.limit {
                b.items.drain(..offset);
                break;
            }
            self.replay = Some(rank);
            *b = Bucket { skip: offset, ..Default::default() };
            return true;
        }
        false
    }

    fn finish(self, result: &mut SearchPage) {
        if self.more {
            result.more.push(self.kind);
        }
        result.items.extend(self.buckets.into_iter().flat_map(|b| b.items).take(self.limit));
    }
}

fn project(row: &sqlx::postgres::PgRow) -> anyhow::Result<Option<Uuid>> {
    Ok(row.try_get::<Option<String>, _>("project_id")?.map(|s| s.parse()).transpose()?)
}

async fn documents(db: &Db, page: &mut Window<'_>) -> anyhow::Result<()> {
    let sql = if page.kind == File {
        "SELECT a.id,a.name AS title,c.title AS detail,c.project_id FROM attachments a
         JOIN conversations c ON c.id=a.conversation_id
         WHERE a.owner_id=$1 AND c.owner_id=$1 AND a.removal='' AND c.archived_at IS NULL AND c.scheduled=0
         ORDER BY a.created_at DESC,a.id"
    } else if page.needle.is_empty() {
        "SELECT id,title,'' AS detail,project_id FROM notes WHERE owner_id=$1 ORDER BY updated_at DESC,id"
    } else {
        "SELECT id,title,content,'' AS detail,project_id FROM notes WHERE owner_id=$1 ORDER BY updated_at DESC,id"
    };
    let mut rows = page.rows(db, sql).fetch(&db.pool);
    while let Some(row) = rows.try_next().await? {
        let mut hit =
            page.item(row.try_get("id")?, row.try_get("title")?, row.try_get("detail")?, project(&row)?);
        if page.kind == Note && !page.needle.is_empty() {
            hit.snippet = excerpt(&row.try_get::<String, _>("content")?, &page.terms).unwrap_or_default();
        }
        if page.push(hit) {
            break;
        }
    }
    Ok(())
}

fn record(item: &MessageText, hit: &mut SearchHit, index: usize, terms: &[&str]) {
    let Some(text) = item.matching(terms) else { return };
    if hit.index.is_some() {
        hit.count += 1;
    } else if let Some(snippet) = excerpt(text, terms) {
        hit.snippet = snippet;
        hit.index = Some(index);
        hit.count = 1;
    }
}

async fn chats(db: &Db, page: &mut Window<'_>) -> anyhow::Result<()> {
    if page.needle.is_empty() {
        let mut rows = page.rows(db,
            "SELECT id,title,project_id FROM conversations WHERE owner_id=$1 AND archived_at IS NULL AND scheduled=0
            ORDER BY updated_at DESC,created_at DESC,id",
        )
        .fetch(&db.pool);
        while let Some(row) = rows.try_next().await? {
            if page.metadata(
                row.try_get::<String, _>("id")?,
                row.try_get("title")?,
                String::new(),
                project(&row)?,
            ) {
                break;
            }
        }
        return Ok(());
    }
    // One ordered stream, one hit per chat. Join only indexed candidate entries,
    // never whole conversations (or the live runtime cache). A left join
    // preserves title-only hits.
    let (filter, binds) = candidates(db, &page.terms, 1);
    let sql = format!(
        "SELECT c.id,c.title,c.project_id,e.position,e.payload FROM conversations c
        LEFT JOIN conversation_entries e ON e.conversation_id=c.id AND {filter}
        WHERE c.owner_id=$1 AND c.archived_at IS NULL AND c.scheduled=0
        ORDER BY c.updated_at DESC,c.created_at DESC,c.id,e.position DESC"
    );
    // Only generated placeholders enter the SQL; terms are bound.
    let mut query = sqlx::query(sqlx::AssertSqlSafe(sql));
    for b in binds {
        query = query.bind(b);
    }
    let mut rows = query.fetch(&db.pool);
    let mut current: Option<SearchHit> = None;
    while let Some(row) = rows.try_next().await? {
        let id = row.try_get::<String, _>("id")?;
        if current.as_ref().is_none_or(|h| h.id != id) {
            if let Some(hit) = current.take()
                && page.push(hit)
            {
                return Ok(());
            }
            current = Some(page.item(id, row.try_get("title")?, String::new(), project(&row)?));
        }
        if let Some(position) = row.try_get::<Option<i64>, _>("position")? {
            let item: MessageText = serde_json::from_str(&row.try_get::<String, _>("payload")?)?;
            record(&item, current.as_mut().unwrap(), position.try_into()?, &page.terms);
        }
    }
    if let Some(hit) = current {
        page.push(hit);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    async fn find(db: &Db, kind: SearchScope, needle: &str) -> anyhow::Result<Vec<SearchHit>> {
        let mut result = SearchPage::default();
        let mut page = Window::new(kind, needle, 4, 0);
        match kind {
            Chat => chats(db, &mut page).await?,
            Note | File => documents(db, &mut page).await?,
            _ => metadata(db, &mut page).await?,
        }
        page.seek();
        page.finish(&mut result);
        Ok(result.items)
    }

    #[tokio::test]
    async fn main_conversation_is_searchable() -> anyhow::Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let hits = find(&db, Chat, "unum").await?;
        assert_eq!(hits.len(), 1);
        let chats = crate::chat::Conversations::load(db).await?;
        assert!(chats.summary(hits[0].id.parse()?).await?.unwrap().is_main);
        Ok(())
    }

    #[test]
    fn scope_limits_and_offsets_apply_after_ranking_per_kind() {
        let query = SearchQuery { q: "  RED\t  Blue ".into(), ..Default::default() };
        let phrase = normalize(&query.q);
        let mut result = SearchPage::default();
        for mut page in windows(&query, &phrase).take(2) {
            for (id, title, detail, snippet) in [
                ("body", "other", "", "blue and red"),
                ("meta", "red", "blue", ""),
                ("contains", "a Blue and Red", "", ""),
                ("prefix", "Red Blue sky", "", ""),
                ("exact", "RED BLUE", "", ""),
            ] {
                let mut hit = page.item(id.into(), title.into(), detail.into(), None);
                hit.snippet = snippet.into();
                page.push(hit);
            }
            assert!(!page.seek());
            page.finish(&mut result);
        }
        assert_eq!(result.more, [Chat, Note]);
        for group in result.items.chunks(4) {
            assert_eq!(
                group.iter().map(|h| h.id.as_str()).collect::<Vec<_>>(),
                ["exact", "prefix", "contains", "meta"]
            );
        }
        assert_eq!(result.items.len(), 8);
        let scoped = SearchQuery { scope: Note, ..query };
        assert_eq!(windows(&scoped, &phrase).map(|p| (p.kind, p.limit)).collect::<Vec<_>>(), [(Note, 25)]);
    }

    #[tokio::test]
    async fn empty_search_pages_in_sql_with_one_lookahead() -> anyhow::Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        for i in 0..9 {
            sqlx::query("INSERT INTO notes(owner_id,id,title,content,revision,created_at,updated_at) VALUES ($1,$2,'Title','',1,1,1)")
                .bind(db.owner.to_string()).bind(i.to_string()).execute(&db.pool).await?;
        }
        for (offset, expected, more) in [
            (4, vec!["4", "5", "6", "7"], true),
            (5, vec!["5", "6", "7", "8"], false),
            (8, vec!["8"], false),
            (usize::MAX, vec![], false),
        ] {
            let mut page = Window::new(Note, "", 4, offset);
            documents(&db, &mut page).await?;
            assert!(!page.seek());
            let mut result = SearchPage::default();
            page.finish(&mut result);
            assert_eq!(result.items.iter().map(|h| h.id.as_str()).collect::<Vec<_>>(), expected);
            assert_eq!(result.more.contains(&Note), more);
        }
        Ok(())
    }

    #[tokio::test]
    async fn ranked_pages_cross_buckets_in_stable_recency_order() -> anyhow::Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        for i in 0..32_i64 {
            let title = match i {
                0 => "red blue",
                1..=26 => "red blue sky",
                27 => "sky blue red",
                _ => "other",
            };
            sqlx::query("INSERT INTO notes(owner_id,id,title,content,revision,created_at,updated_at) VALUES ('00000000-0000-4000-8000-000000000001',$1,$2,'blue and red',1,1,$3)")
                .bind(format!("{i:02}")).bind(title).bind(i/2).execute(&db.pool).await?;
        }
        for (offset, ids, more) in [
            (0, vec!["00", "26", "24", "25"], true),
            (25, vec!["03", "01", "27", "30", "31", "28", "29"], false),
            (usize::MAX, vec![], false),
        ] {
            let query =
                SearchQuery { scope: if offset == 0 { All } else { Note }, offset, ..Default::default() };
            let mut page = windows(&query, "red blue").find(|p| p.kind == Note).unwrap();
            documents(&db, &mut page).await?;
            if page.seek() {
                documents(&db, &mut page).await?;
            }
            let mut result = SearchPage::default();
            page.finish(&mut result);
            assert_eq!(result.items.iter().map(|h| h.id.as_str()).collect::<Vec<_>>(), ids);
            assert_eq!(result.more.contains(&Note), more);
        }
        Ok(())
    }

    #[tokio::test]
    async fn metadata_projects_only_public_fields() -> anyhow::Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        sqlx::query(r#"INSERT INTO scheduled_tasks(owner_id,id,definition,state,revision,next_at,created_at,updated_at) VALUES ('00000000-0000-4000-8000-000000000001','t','{"name":"red blue","action":"hidden"}','active',1,1,1,1)"#).execute(&db.pool).await?;
        sqlx::query("INSERT INTO mcp_servers(owner_id,id,title,name,url,auth,enabled,source,created_at,updated_at) VALUES ('00000000-0000-4000-8000-000000000001','m','red','blue','https://hidden','none',1,'user',1,1)").execute(&db.pool).await?;
        sqlx::query("INSERT INTO projects(owner_id,id,name,env,path,created_at,updated_at) VALUES ('00000000-0000-4000-8000-000000000001','p','red','env','/blue',1,1)").execute(&db.pool).await?;
        sqlx::query("INSERT INTO capsule_projects(owner_id,id,title,code,files,description) VALUES ('00000000-0000-4000-8000-000000000001','ledger','red blue','hidden','{\"private.js\":\"hidden\"}','expenses')")
            .execute(&db.pool)
            .await?;
        assert_eq!(find(&db, Capsule, "ledger").await?[0].title, "red blue");
        assert_eq!(find(&db, Capsule, "expenses").await?[0].title, "red blue");
        for kind in [Schedule, Mcp, Project, Capsule] {
            assert!(find(&db, kind, "hidden").await?.is_empty());
            assert_eq!(find(&db, kind, "blue red").await?.len(), 1);
        }
        Ok(())
    }

    #[tokio::test]
    async fn matches_only_visible_text_in_both_storage_formats() -> anyhow::Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let project = Uuid::new_v4();
        sqlx::query("INSERT INTO projects(owner_id,id,name,env,path,created_at,updated_at) VALUES ($1,$2,'test','env','/test',1,1)").bind(db.owner.to_string()).bind(project.to_string()).execute(&db.pool).await?;
        let items = json!([
            {"type":"user","text":"Écho 한국어"},
            {"type":"tool","output":"secret", "arguments":{"text":"secret"}},
            {"type":"summary","text":"secret"},
            {"type":"assistant","text":format!("{}ÉCHO 한국어", "🙌İ".repeat(100))},
            {"type":"request","text":"secret"},
            {"type":"user","text":"north"},
            {"type":"assistant","text":"south"}
        ]);
        for id in ["first", "second", "archived", "scheduled"] {
            sqlx::query("INSERT INTO conversations(owner_id,id,title,project_id,created_at,updated_at,history_count,item_count,archived_at,scheduled)
                VALUES ('00000000-0000-4000-8000-000000000001',$1,'週末',$2,1,1,1,7,$3,$4)")
                .bind(id).bind(project.to_string())
                .bind((id=="archived").then_some(2_i64)).bind(i64::from(id=="scheduled"))
                .execute(&db.pool).await?;
            sqlx::query("INSERT INTO attachments(owner_id,id,conversation_id,name,mime,size,created_at) VALUES ('00000000-0000-4000-8000-000000000001',$1,$1,'résumé.pdf','application/pdf',20,1)")
                .bind(id).execute(&db.pool).await?;
            for (i, item) in items.as_array().unwrap().iter().enumerate() {
                sqlx::query("INSERT INTO conversation_entries(owner_id,conversation_id,stream,position,payload) VALUES ('00000000-0000-4000-8000-000000000001',$1,'items',$2,$3)")
                    .bind(id).bind(i as i64).bind(item.to_string()).execute(&db.pool).await?;
            }
            sqlx::query(r#"INSERT INTO conversation_entries(owner_id,conversation_id,stream,position,payload) VALUES ('00000000-0000-4000-8000-000000000001',$1,'history',0,'{"type":"assistant","text":"secret"}')"#).bind(id).execute(&db.pool).await?;
        }
        assert!(find(&db, Chat, "secret").await?.is_empty());
        assert!(find(&db, Chat, "north south").await?.is_empty());
        assert!(find(&db, Chat, "north 週末").await?.is_empty());
        let hits = find(&db, Chat, "한국어  écho").await?;
        assert_eq!(hits.len(), 2);
        for hit in hits {
            assert_eq!((hit.index, hit.count, hit.project), (Some(3), 2, Some(project)));
            assert!(hit.snippet.starts_with('…') && hit.snippet.ends_with("ÉCHO 한국어"));
        }
        let titles = find(&db, Chat, "週末").await?;
        assert_eq!(titles.len(), 2);
        assert!(titles.iter().all(|h| h.index.is_none() && h.count == 0));
        assert_eq!(find(&db, File, "résumé").await?.len(), 2);
        sqlx::query("UPDATE attachments SET removal='deleted' WHERE id='second'").execute(&db.pool).await?;
        assert_eq!(find(&db, File, "résumé").await?.len(), 1);
        Ok(())
    }

    #[tokio::test]
    async fn note_body_is_literal_and_offset_counts_only_matches() -> anyhow::Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        for i in 0..54_i64 {
            sqlx::query("INSERT INTO notes(owner_id,id,title,content,revision,created_at,updated_at) VALUES ('00000000-0000-4000-8000-000000000001',$1,'Title',$2,1,1,$3)")
                .bind(i.to_string()).bind(if i%2==0 {"안녕 %_"} else {"안녕 x"}).bind(i).execute(&db.pool).await?;
        }
        for (skip, remaining, len, more) in
            [(0, 4, 4, true), (0, 25, 25, true), (25, 25, 2, false), (27, 25, 0, false)]
        {
            let mut result = SearchPage::default();
            let mut page = Window::new(Note, "%_", remaining, skip);
            documents(&db, &mut page).await?;
            if page.seek() {
                documents(&db, &mut page).await?;
            }
            page.finish(&mut result);
            assert_eq!(result.items.len(), len);
            assert_eq!(result.more.contains(&Note), more);
            if len > 0 {
                assert_eq!(result.items[0].id, (52 - 2 * skip).to_string());
                assert_eq!(result.items[0].snippet, "안녕 %_");
            }
        }
        Ok(())
    }
}
