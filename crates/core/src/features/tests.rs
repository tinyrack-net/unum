use super::*;
use crate::{db::Db, policy::Decision};
use agent_proto::features::{Access, SearchNotes, WriteNote};
use notes::Notes;
use uuid::Uuid;

#[test]
fn prompt_follows_policy() {
    let settings = FeatureSettings { notes: Access::ReadWrite };
    let mut p = Policy::default();
    p.rules.insert("notes_write".into(), Decision::Deny);
    let turn = Prepared::prepare(&settings, &p);
    assert_eq!(turn.specs().count(), 2);
    assert!(!turn.instructions().contains("Save durable"));
    p.rules.insert("notes_*".into(), Decision::Deny);
    let turn = Prepared::prepare(&settings, &p);
    assert_eq!(turn.specs().count(), 0);
    assert!(turn.instructions().is_empty());
}

#[tokio::test]
async fn scopes_and_revisions() -> Result<()> {
    let db = Db::connect("sqlite::memory:").await?;
    let id = Uuid::new_v4();
    sqlx::query("INSERT INTO projects VALUES($1,'test','env','/',0,0)")
        .bind(id.to_string())
        .execute(&db.pool)
        .await?;
    let global = Notes { db: &db, project: None };
    let local = Notes { db: &db, project: Some(id) };
    let other = Notes { db: &db, project: Some(Uuid::new_v4()) };
    let write = |id: Option<Uuid>| WriteNote {
        id,
        revision: id.map(|_| 1),
        title: "Title".into(),
        content: "content".into(),
    };
    let g = global.write(write(None)).await?.unwrap();
    let n = local.write(write(None)).await?.unwrap();
    assert!(local.read(g.id).await?.is_some());
    assert!(local.write(write(Some(g.id))).await?.is_none());
    assert!(global.read(n.id).await?.is_none());
    assert!(other.read(n.id).await?.is_none());
    assert!(!other.delete(n.id, 1).await?);
    assert!(other.write(write(Some(n.id))).await?.is_none());
    assert_eq!(other.search(SearchNotes::default()).await?.results.len(), 1);
    assert_eq!(local.search(SearchNotes::default()).await?.results.len(), 2);
    assert_eq!(local.write(write(Some(n.id))).await?.unwrap().revision, 2);
    assert!(local.write(write(Some(n.id))).await?.is_none());
    assert!(!local.delete(n.id, 1).await?);
    sqlx::query("DELETE FROM projects").execute(&db.pool).await?;
    assert!(local.read(n.id).await?.is_none());
    Ok(())
}
