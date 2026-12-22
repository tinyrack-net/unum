use super::*;
use crate::{db::Db, policy::Decision};
use notes::Notes;
use unum_proto::features::{Access, SearchNotes, WriteNote};
use uuid::Uuid;

#[test]
fn feature_patch_preserves_other_settings() {
    use unum_proto::features::FeaturePatch;
    let initial = FeatureSettings { notes: Access::Off, ..Default::default() };
    let patch = |text: &str| serde_json::from_str::<FeaturePatch>(text).unwrap();
    let settings = initial.patched(patch(r#"{"subagents":{"enabled":false}}"#));
    assert_eq!(settings.notes, Access::Off);
    let settings = settings.patched(patch(r#"{"notes":"read"}"#));
    assert_eq!(settings.notes, Access::Read);
    assert!(!settings.subagents.enabled);
}

#[test]
fn stored_delegation_settings_discard_obsolete_fields() {
    let old = r#"{"notes":"read","subagents":{"enabled":false,"obsolete":3}}"#;
    let settings: FeatureSettings = serde_json::from_str(old).unwrap();
    assert_eq!(serde_json::to_value(settings.subagents).unwrap(), serde_json::json!({"enabled":false}));
    assert!(serde_json::from_str::<unum_proto::features::FeaturePatch>(old).is_err());
}

#[test]
fn prompt_follows_policy() {
    let settings = FeatureSettings { notes: Access::ReadWrite, ..Default::default() };
    let mut p = Policy::default();
    let writable = Prepared::prepare(&settings, &p).instructions();
    assert!(writable.contains("Never store secrets"));
    assert!(!writable.contains("Save durable"));
    p.rules.insert("notes_write".into(), Decision::Deny);
    let turn = Prepared::prepare(&settings, &p);
    let notes = |t: &Prepared| t.specs().filter(|s| s.function.name.starts_with("notes_")).count();
    assert_eq!(notes(&turn), 2);
    assert!(!turn.instructions().contains("Never store secrets"));
    p.rules.insert("notes_*".into(), Decision::Deny);
    let turn = Prepared::prepare(&settings, &p);
    assert_eq!(notes(&turn), 0);
    assert!(!turn.instructions().contains("Persistent notes"));
    p.rules.insert("chats_*".into(), Decision::Deny);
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
    let chats = crate::chat::Conversations::load(db.clone()).await?;
    let (_, mut events) = chats.sidebar.subscribe(false).await?;
    let g = global.write(write(None)).await?.unwrap();
    let n = local.write(write(None)).await?.unwrap();
    assert!(local.read(g.id).await?.is_some());
    assert!(local.write(write(Some(g.id))).await?.is_none());
    assert!(global.read(n.id).await?.is_none());
    assert_eq!(global.read_any(n.id).await?.unwrap().project_id, Some(id));
    assert_eq!(other.search_all(SearchNotes::default()).await?.results.len(), 2);
    assert!(other.read(n.id).await?.is_none());
    assert!(!other.delete(n.id, 1).await?);
    assert!(other.write(write(Some(n.id))).await?.is_none());
    assert_eq!(other.search(SearchNotes::default()).await?.results.len(), 1);
    assert_eq!(local.search(SearchNotes::default()).await?.results.len(), 2);
    assert_eq!(local.write(write(Some(n.id))).await?.unwrap().revision, 2);
    assert!(local.write(write(Some(n.id))).await?.is_none());
    assert!(!local.delete(n.id, 1).await?);
    for revision in 1..=3 {
        assert!(
            matches!(events.try_recv()?, unum_proto::client::ActivityEvent::ResourcesChanged {resources} if resources.collections["notes"] == revision)
        );
    }
    assert!(events.is_empty());
    let projects = crate::projects::Projects::new(db.clone(), chats.sidebar.clone());
    assert!(projects.delete(id).await?);
    assert!(
        matches!(chats.sidebar.heartbeat(),unum_proto::client::ActivityEvent::Heartbeat {resources} if resources.collections["notes"]==4)
    );
    assert!(local.read(n.id).await?.is_none());
    Ok(())
}
