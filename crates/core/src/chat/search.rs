//! Transcript search over `conversation_entries.search_text`: lowercased user
//! and assistant text, never tool payloads, summaries or model history.
//! SQLite narrows terms of three or more characters through a trigram FTS5
//! index and Postgres through pg_trgm. Shorter terms (e.g. two Korean
//! syllables) fall back to a substring scan of the extracted text.
use crate::db::Db;
use anyhow::Result;
use futures::TryStreamExt;
use sqlx::Row;

/// Matchable text of a transcript item; empty for anything not searchable.
pub(crate) fn search_text(kind: &str, text: Option<&str>) -> String {
    match (kind, text) {
        ("user" | "assistant", Some(text)) => text.to_lowercase(),
        _ => String::new(),
    }
}

/// Minimal projection of a stored transcript item.
#[derive(serde::Deserialize)]
pub(crate) struct MessageText {
    #[serde(rename = "type")]
    pub kind: String,
    pub text: Option<String>,
}

impl MessageText {
    pub fn parse(payload: &str) -> Option<Self> {
        serde_json::from_str(payload).ok()
    }

    /// Visible text containing every (lowercase) term.
    pub fn matching(&self, terms: &[&str]) -> Option<&str> {
        let folded = search_text(&self.kind, self.text.as_deref());
        (!folded.is_empty() && terms.iter().all(|t| folded.contains(t)))
            .then(|| self.text.as_deref().unwrap())
    }
}

/// SQL predicate on `conversation_entries e` selecting candidate rows for the
/// lowercase `terms`. The first bind (`first`) is always the owner UUID;
/// callers may reuse it for the conversation/title filter. Candidates
/// include rows not yet backfilled; callers verify each with
/// [`MessageText::matching`].
pub(crate) fn candidates(db: &Db, terms: &[&str], first: usize) -> (String, Vec<String>) {
    let mut binds = vec![db.owner.to_string()];
    let next = |binds: &Vec<String>| format!("${}", first + binds.len());
    let mut parts = vec![];
    if db.sqlite {
        let long: Vec<_> = terms
            .iter()
            .filter(|t| t.chars().count() >= 3)
            .map(|t| format!("\"{}\"", t.replace('"', "\"\"")))
            .collect();
        if long.is_empty() {
            parts.push("e.stream='items' AND e.search_text<>''".to_string());
        } else {
            parts.push(format!(
                "e.search_id IN (SELECT rowid FROM conversation_search WHERE conversation_search MATCH {})",
                next(&binds)
            ));
            binds.push(long.join(" AND "));
        }
        for t in terms {
            parts.push(format!("instr(e.search_text,{})>0", next(&binds)));
            binds.push(t.to_string());
        }
    } else {
        parts.push("e.stream='items' AND e.search_text<>''".to_string());
        for t in terms {
            parts.push(format!("e.search_text LIKE {} ESCAPE '!'", next(&binds)));
            binds.push(format!("%{}%", t.replace('!', "!!").replace('%', "!%").replace('_', "!_")));
        }
    }
    (
        format!(
            "(e.owner_id=${first} AND ((e.stream='items' AND e.search_text IS NULL) OR ({})))",
            parts.join(" AND ")
        ),
        binds,
    )
}

/// Extract text for entries saved before the search column existed. Resumable:
/// only rows still NULL are read, and concurrent saves take precedence.
pub(crate) async fn backfill(db: &Db) -> Result<u64> {
    let mut total = 0;
    loop {
        let mut tx = db.pool.begin().await?;
        let rows: Vec<(String, i64, String)> = {
            let mut stream = sqlx::query(
                "SELECT conversation_id,position,payload FROM conversation_entries \
                 WHERE owner_id=$1 AND stream='items' AND search_text IS NULL LIMIT 500",
            )
            .bind(db.owner.to_string())
            .fetch(&mut *tx);
            let mut rows = vec![];
            while let Some(row) = stream.try_next().await? {
                rows.push((row.try_get(0)?, row.try_get(1)?, row.try_get(2)?));
            }
            rows
        };
        if rows.is_empty() {
            return Ok(total);
        }
        for (id, position, payload) in rows {
            let text = MessageText::parse(&payload)
                .map(|m| search_text(&m.kind, m.text.as_deref()))
                .unwrap_or_default();
            sqlx::query(
                "UPDATE conversation_entries SET search_text=$1 \
                 WHERE owner_id=$4 AND conversation_id=$2 AND stream='items' AND position=$3 AND search_text IS NULL",
            )
            .bind(text)
            .bind(id)
            .bind(position).bind(db.owner.to_string())
            .execute(&mut *tx)
            .await?;
            total += 1;
        }
        tx.commit().await?;
        tokio::task::yield_now().await;
    }
}

// A lowercase mapping may expand a character. Map the match back to original
// characters instead of using folded byte offsets to slice UTF-8.
pub(crate) fn excerpt(text: &str, terms: &[&str]) -> Option<String> {
    let folded = text.to_lowercase();
    let needle = *terms.first()?;
    let pos = folded.find(needle)?;
    if !terms[1..].iter().all(|t| folded.contains(t)) {
        return None;
    }
    let mut offset = 0;
    let before = text
        .chars()
        .take_while(|c| {
            offset += c.to_lowercase().map(char::len_utf8).sum::<usize>();
            offset <= pos
        })
        .count();
    let start = before.saturating_sub(55);
    let mut chars = text.chars().skip(start);
    let mut snippet = String::new();
    if start > 0 {
        snippet.push('…');
    }
    snippet.extend(chars.by_ref().take(145 + needle.chars().count()));
    if chars.next().is_some() {
        snippet.push('…');
    }
    Some(snippet)
}

/// Append saved items to a chat, for tests elsewhere in the crate.
#[cfg(test)]
pub(crate) async fn seed(
    c: &super::Conversation,
    items: Vec<unum_proto::client::TranscriptItem>,
) -> Result<()> {
    c.with(|st| st.stored.items.extend(items));
    c.persist().await
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::chat::Conversations;
    use unum_proto::client::TranscriptItem;

    async fn found(db: &Db, terms: &[&str]) -> Result<Vec<i64>> {
        let (filter, binds) = candidates(db, terms, 1);
        let sql = format!(
            "SELECT e.position,e.payload FROM conversation_entries e WHERE {filter} ORDER BY e.conversation_id,e.position"
        );
        let mut query = sqlx::query(sqlx::AssertSqlSafe(sql));
        for b in binds {
            query = query.bind(b);
        }
        let mut hits = vec![];
        for row in query.fetch_all(&db.pool).await? {
            if MessageText::parse(&row.try_get::<String, _>(1)?).is_some_and(|m| m.matching(terms).is_some())
            {
                hits.push(row.try_get(0)?);
            }
        }
        Ok(hits)
    }

    #[tokio::test]
    async fn index_follows_writes_rewrites_backfill_and_deletion() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("t", None).await?;
        c.with(|st| {
            for text in ["볼트 설정을 바꿨다", "Capsule 배포 완료", "100% done_ok"] {
                st.stored.items.push(TranscriptItem::User {
                    text: text.into(),
                    attachments: vec![],
                    route: None,
                });
            }
            st.stored.items.push(TranscriptItem::Tool {
                id: uuid::Uuid::new_v4(),
                started_at: None,
                name: "x".into(),
                arguments: serde_json::json!({"text":"볼트 secret"}),
                ok: Some(true),
                output: Some("볼트 secret".into()),
            });
            st.stored.items.push(TranscriptItem::Summary { id: uuid::Uuid::new_v4(), text: "볼트".into() });
        });
        c.persist().await?;
        let other = db.scoped(uuid::Uuid::new_v4());
        assert!(found(&other, &["볼트"]).await?.is_empty());
        assert!(found(&other, &["capsule"]).await?.is_empty());
        assert_eq!(found(&db, &["볼트"]).await?, [0]);
        assert_eq!(found(&db, &["capsule", "배포"]).await?, [1]);
        assert_eq!(found(&db, &["설정을"]).await?, [0]);
        assert_eq!(found(&db, &["% done_"]).await?, [2]);
        assert!(found(&db, &["secret"]).await?.is_empty());
        assert!(found(&db, &["capsule", "볼트"]).await?.is_empty());
        // Old rows without extracted text are candidates until the backfill runs.
        sqlx::query("UPDATE conversation_entries SET search_text=NULL").execute(&db.pool).await?;
        assert_eq!(found(&db, &["capsule"]).await?, [1]);
        assert!(found(&other, &["capsule"]).await?.is_empty());
        assert_eq!(backfill(&other).await?, 0);
        assert_eq!(backfill(&db).await?, 5);
        assert_eq!(backfill(&db).await?, 0);
        assert_eq!(found(&db, &["capsule"]).await?, [1]);
        let indexed: i64 =
            sqlx::query_scalar("SELECT count(*) FROM conversation_search").fetch_one(&db.pool).await?;
        assert_eq!(indexed, 3);
        // A replaced entry drops its old text from the index.
        sqlx::query(r#"UPDATE conversation_entries SET payload='{"type":"assistant","text":"x"}',search_text='x' WHERE position=1 AND stream='items'"#)
            .execute(&db.pool)
            .await?;
        assert!(found(&db, &["capsule"]).await?.is_empty());
        assert!(chats.delete(c.id).await?);
        let indexed: i64 =
            sqlx::query_scalar("SELECT count(*) FROM conversation_search").fetch_one(&db.pool).await?;
        assert_eq!(indexed, 0);
        Ok(())
    }
}
