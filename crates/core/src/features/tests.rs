use super::*;
use crate::{db::Db, policy::Decision};
use notes::Notes;
use unum_proto::features::{Access, SearchNotes, WriteNote};
use unum_proto::instructions::Instructions;
use uuid::Uuid;

#[test]
fn feature_patch_only_accepts_note_access() {
    use unum_proto::features::FeaturePatch;
    let patch = serde_json::from_str::<FeaturePatch>(r#"{"notes":"read"}"#).unwrap();
    let settings = FeatureSettings::default().patched(patch);
    assert_eq!(serde_json::to_value(settings).unwrap(), serde_json::json!({"notes":"read"}));
    assert!(serde_json::from_str::<FeaturePatch>(r#"{"subagents":{"enabled":true}}"#).is_err());
}

fn access<'a>(settings: &'a FeatureSettings, policy: &'a Policy) -> super::Access<'a> {
    super::Access { settings, policy, unattended: false }
}

fn prompt(prepared: &Prepared) -> String {
    let specs: Vec<_> = prepared.specs().collect();
    crate::prompts::default_for(specs.iter().map(|s| s.function.name.as_str()))
}

#[test]
fn prompt_follows_policy() {
    let settings = FeatureSettings { notes: Access::ReadWrite };
    let mut p = Policy::default();
    let writable = prompt(&Prepared::prepare(&access(&settings, &p)));
    assert!(writable.contains("Never store secrets or copies"));
    assert!(!writable.contains("Save durable"));
    p.rules.insert("notes_write".into(), Decision::Deny);
    let turn = Prepared::prepare(&access(&settings, &p));
    let notes = |t: &Prepared| t.specs().filter(|s| s.function.name.starts_with("notes_")).count();
    assert_eq!(notes(&turn), 2);
    assert!(!prompt(&turn).contains("Never store secrets or copies"));
    p.rules.insert("notes_*".into(), Decision::Deny);
    let turn = Prepared::prepare(&access(&settings, &p));
    assert_eq!(notes(&turn), 0);
    assert!(!prompt(&turn).contains("Persistent notes"));
    p.rules.insert("chats_*".into(), Decision::Deny);
    p.rules.insert("instructions_*".into(), Decision::Deny);
    let turn = Prepared::prepare(&access(&settings, &p));
    assert_eq!(turn.specs().count(), 0);
    assert_eq!(prompt(&turn), crate::prompts::default_for([]));
}

#[test]
fn prompt_does_not_advertise_denied_siblings() {
    let mut p = Policy::default();
    p.rules.insert("*".into(), Decision::Deny);
    p.rules.insert("chats_search".into(), Decision::Auto);
    p.rules.insert("instructions_write".into(), Decision::Ask);
    let prompt = prompt(&Prepared::prepare(&access(&FeatureSettings::default(), &p)));
    assert!(prompt.contains("chats_search") && prompt.contains("instructions_write"));
    assert!(!prompt.contains("chats_read") && !prompt.contains("agent_read"));
}

#[test]
fn only_permissions_and_attendance_limit_instruction_tools() {
    let settings = FeatureSettings { notes: Access::Off };
    let mut p = Policy::default();
    // Past chat tools are always offered; keep only instruction tools in view.
    p.rules.insert("chats_*".into(), Decision::Deny);
    let names =
        |a: &super::Access<'_>| Prepared::prepare(a).specs().map(|s| s.function.name).collect::<Vec<_>>();
    assert_eq!(names(&access(&settings, &p)), ["agent_read", "instructions_write"]);
    assert!(prompt(&Prepared::prepare(&access(&settings, &p))).contains("explicitly asks"));
    // Scheduled runs cannot change them.
    assert!(names(&super::Access { unattended: true, ..access(&settings, &p) }).is_empty());
    p.rules.insert("instructions_write".into(), Decision::Deny);
    assert_eq!(names(&access(&settings, &p)), ["agent_read"]);
    assert!(!prompt(&Prepared::prepare(&access(&settings, &p))).contains("instructions_write"));
    // A block saved for the tool agent_read replaced still holds.
    for key in ["instructions_read", "instructions_*"] {
        let mut old = Policy::default();
        old.rules.insert(key.into(), Decision::Deny);
        assert_eq!(crate::policy::decide(&old, "agent_read", None, false, &Value::Null), Decision::Deny);
        old.rules.insert("agent_read".into(), Decision::Auto);
        assert_eq!(crate::policy::decide(&old, "agent_read", None, false, &Value::Null), Decision::Auto);
    }
    // Smart mode reads freely and asks before writing.
    let p = Policy { mode: crate::policy::Mode::Smart, ..Default::default() };
    let decide = |name| crate::policy::decide(&p, name, None, false, &Value::Null);
    assert_eq!(decide("agent_read"), Decision::Auto);
    assert_eq!(decide("chats_search"), Decision::Auto);
    assert_eq!(decide("instructions_write"), Decision::Ask);
}

#[tokio::test]
async fn instruction_edits_compare_revisions() -> Result<()> {
    use crate::store::{Store, instructions_revision};
    let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
    let initial = Instructions { content: "Be brief.".into(), agent_edit: true, ..Default::default() };
    store.set_instructions(&initial).await?;
    let stale = instructions_revision("Be brief.");
    let saved = store
        .edit_instructions(&stale, |v| {
            v.content.push_str("\nUse Korean.");
            Ok(())
        })
        .await?;
    assert_eq!(saved.content, "Be brief.\nUse Korean.");
    assert!(saved.enabled);
    assert!(
        store
            .edit_instructions(&stale, |v| {
                v.content.clear();
                Ok(())
            })
            .await
            .is_err()
    );
    let current = instructions_revision(&saved.content);
    let long = "x".repeat(unum_proto::instructions::MAX_CHARS + 1);
    assert!(
        store
            .edit_instructions(&current, |v| {
                v.content = long;
                Ok(())
            })
            .await
            .is_err()
    );
    assert!(store.edit_instructions(&current, |_| anyhow::bail!("rejected")).await.is_err());
    assert_eq!(store.instructions().await?.content, saved.content);
    Ok(())
}

#[tokio::test]
async fn scopes_and_revisions() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let id = Uuid::new_v4();
    sqlx::query("INSERT INTO projects(owner_id,id,name,env,path,created_at,updated_at) VALUES($2,$1,'test','env','/',0,0)")
        .bind(id.to_string())
        .bind(db.owner.to_string()).execute(&db.pool)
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
    let foreign_db = db.scoped(Uuid::new_v4());
    let foreign = Notes { db: &foreign_db, project: Some(id) };
    assert!(foreign.read_any(n.id).await?.is_none());
    assert!(foreign.search_all(SearchNotes::default()).await?.results.is_empty());
    assert!(foreign.write(write(None)).await?.is_none());
    assert!(foreign.write(write(Some(n.id))).await?.is_none());
    assert!(!foreign.delete(n.id, 1).await?);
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

#[test]
fn overrides_restore_aliases_but_not_disabled_features() {
    use crate::policy::{apply_agent, delegate};
    use Decision::*;
    let mut p = Policy::default();
    p.rules.insert("*".into(), Deny);
    apply_agent(&mut p, &[("instructions_read".into(), Auto), ("notes_write".into(), Auto)].into());
    let names = |p: &Policy, notes| {
        Prepared::prepare(&access(&FeatureSettings { notes }, p))
            .specs()
            .map(|s| s.function.name)
            .collect::<Vec<_>>()
    };
    assert_eq!(names(&p, Access::Off), ["agent_read"]);
    assert_eq!(names(&p, Access::Read), ["agent_read"]);
    assert!(names(&p, Access::ReadWrite).iter().any(|n| n == "notes_write"));
    delegate(&mut p, &[("chats_search".into(), Auto)].into());
    assert!(names(&p, Access::ReadWrite).is_empty());
}
