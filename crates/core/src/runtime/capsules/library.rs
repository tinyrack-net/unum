use super::*;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use futures::TryStreamExt;
use serde::{Deserialize, Serialize};
use unum_proto::capsules::{CapsuleLibraryQuery, CapsulePage};

#[derive(Serialize, Deserialize)]
struct Cursor {
    q: String,
    title: String,
    id: String,
}

pub(crate) struct PageRequest {
    q: String,
    after: Option<Cursor>,
    id: Option<String>,
    limit: u32,
}

pub(crate) enum LibraryRequest {
    Legacy,
    Tools,
    Page(PageRequest),
}

impl TryFrom<CapsuleLibraryQuery> for LibraryRequest {
    type Error = &'static str;

    fn try_from(query: CapsuleLibraryQuery) -> Result<Self, Self::Error> {
        let CapsuleLibraryQuery { q, cursor, limit, id, tools } = query;
        let paged = q.is_some() || cursor.is_some() || limit.is_some();
        if !paged && id.is_none() {
            return Ok(if tools { Self::Tools } else { Self::Legacy });
        }
        let q = q.unwrap_or_default().trim().to_owned();
        let limit = limit.unwrap_or(48);
        if tools
            || (paged && id.is_some())
            || !(1..=100).contains(&limit)
            || q.len() > 512
            || q.contains('\0')
            || id.as_deref().is_some_and(|v| check_existing_id(v).is_err())
        {
            return Err("invalid capsule query");
        }
        let after = if let Some(token) = cursor {
            let bytes = URL_SAFE_NO_PAD.decode(token).map_err(|_| "invalid cursor")?;
            let cursor: Cursor = serde_json::from_slice(&bytes).map_err(|_| "invalid cursor")?;
            if cursor.q != q || cursor.title.contains('\0') || cursor.id.contains('\0') {
                return Err("invalid capsule cursor");
            }
            Some(cursor)
        } else {
            None
        };
        Ok(Self::Page(PageRequest { q, after, id, limit }))
    }
}

const SELECT: &str = "SELECT id,title,description,icon,color,revision,internet,browser,files,personal_data,has_view,refresh_digest,
    has_view=0 AND EXISTS(SELECT 1 FROM capsule_history h WHERE h.owner_id=$1 AND h.id=capsule_projects.id) AS has_history FROM capsule_projects WHERE owner_id=$1";

impl Resources {
    pub(crate) async fn capsule_page(&self, request: PageRequest) -> Result<CapsulePage> {
        let PageRequest { q, after, id, limit } = request;
        let mut sql = SELECT.to_owned();
        if id.is_some() {
            sql.push_str(" AND id=$2");
        } else if after.is_some() {
            sql.push_str(" AND (title,id)>($2,$3)");
        }
        if !q.is_empty() {
            let n = if after.is_some() { 4 } else { 2 };
            sql.push_str(&format!(" AND (lower(title) LIKE lower(${n}) ESCAPE '!' OR lower(description) LIKE lower(${n}) ESCAPE '!')"));
        }
        sql.push_str(&format!(" ORDER BY title,id LIMIT {}", limit + 1));
        let mut query = sqlx::query(sqlx::AssertSqlSafe(sql)).bind(self.db.owner.to_string());
        if let Some(id) = id {
            query = query.bind(id);
        } else if let Some(cursor) = after {
            query = query.bind(cursor.title).bind(cursor.id);
        }
        if !q.is_empty() {
            query = query.bind(format!("%{}%", q.replace('!', "!!").replace('%', "!%").replace('_', "!_")));
        }
        // Decode only visible rows and release each source bundle immediately.
        let mut rows = query.fetch(&self.db.pool);
        let mut items: Vec<CapsuleSummary> = Vec::new();
        let mut next_cursor = None;
        while let Some(row) = rows.try_next().await? {
            if items.len() == limit as usize {
                let last = items.last().context("missing capsule cursor")?;
                let cursor = Cursor { q, title: last.title.clone(), id: last.id.clone() };
                next_cursor = Some(URL_SAFE_NO_PAD.encode(serde_json::to_vec(&cursor)?));
                break;
            }
            items.push(summary(row)?);
        }
        drop(rows);
        Ok(CapsulePage { items: self.resolve_refreshes(items).await?, next_cursor })
    }

    pub(crate) async fn capsules(&self) -> Result<Vec<CapsuleSummary>> {
        self.collect_capsules(false).await
    }

    // Permission and schedule selectors need every tool, but not view-only cards.
    pub(crate) async fn tool_capsules(&self) -> Result<Vec<CapsuleSummary>> {
        self.collect_capsules(true).await
    }

    async fn collect_capsules(&self, tools: bool) -> Result<Vec<CapsuleSummary>> {
        let mut sql = SELECT.to_owned();
        if tools {
            sql.push_str(r#" AND (has_view=0 OR files LIKE '%"capsule.json"%')"#);
        }
        sql.push_str(" ORDER BY title,id");
        let mut rows =
            sqlx::query(sqlx::AssertSqlSafe(sql)).bind(self.db.owner.to_string()).fetch(&self.db.pool);
        let mut items = Vec::new();
        while let Some(row) = rows.try_next().await? {
            let item = summary(row)?;
            if !tools || !item.tools.is_empty() {
                items.push(item);
            }
        }
        drop(rows);
        self.resolve_refreshes(items).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn request(value: Value) -> Result<PageRequest> {
        let query: CapsuleLibraryQuery = serde_json::from_value(value)?;
        let Ok(LibraryRequest::Page(page)) = LibraryRequest::try_from(query) else {
            bail!("expected page");
        };
        Ok(page)
    }

    #[tokio::test]
    async fn library_keyset_search_and_lookup_are_owner_scoped() -> Result<()> {
        let r = Resources::memory().await?;
        let other = r.test_user().await?;
        for (id, title, description) in
            [("b", "Same", "A!%_"), ("a", "Same", "A!%_"), ("c", "Same", "A!xyz"), ("d", "Zed", "")]
        {
            sqlx::query(
                "INSERT INTO capsule_projects(owner_id,id,title,description,code) VALUES($1,$2,$3,$4,'')",
            )
            .bind(r.db.owner.to_string())
            .bind(id)
            .bind(title)
            .bind(description)
            .execute(&r.db.pool)
            .await?;
        }
        let first = r.capsule_page(request(json!({"limit":1,"q":" a!%_ "}))?).await?;
        assert_eq!(first.items.len(), 1);
        assert_eq!(first.items[0].id, "a");
        let cursor = first.next_cursor.unwrap();
        assert!(request(json!({"cursor":cursor,"q":"other"})).is_err());
        let next = r.capsule_page(request(json!({"limit":1,"cursor":cursor,"q":"a!%_"}))?).await?;
        assert_eq!(next.items[0].id, "b");
        assert!(next.next_cursor.is_none());
        let all = r.capsule_page(request(json!({"q":"sAMe"}))?).await?;
        assert_eq!(all.items.len(), 3);
        assert!(r.tool_capsules().await?.is_empty());
        let detail = json!({"id":"d"});
        assert_eq!(r.capsule_page(request(detail.clone())?).await?.items[0].title, "Zed");
        assert!(other.capsule_page(request(detail)?).await?.items.is_empty());
        assert!(other.capsule_page(request(json!({"limit":1}))?).await?.items.is_empty());
        Ok(())
    }

    #[test]
    fn library_rejects_mixed_scope_and_invalid_ranges() {
        for query in [
            json!({"limit":0}),
            json!({"limit":101}),
            json!({"id":"x","limit":1}),
            json!({"tools":true,"q":"foo"}),
            json!({"cursor":"?"}),
            json!({"q":"x".repeat(513)}),
        ] {
            let query: CapsuleLibraryQuery = serde_json::from_value(query).unwrap();
            assert!(LibraryRequest::try_from(query).is_err());
        }
        assert!(matches!(
            LibraryRequest::try_from(CapsuleLibraryQuery::default()),
            Ok(LibraryRequest::Legacy)
        ));
    }
}
