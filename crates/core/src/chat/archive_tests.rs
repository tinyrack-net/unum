use super::*;

async fn send(c: &Conversation) -> Result<()> {
    let route = TurnModel {
        agent_id: None,
        provider: Uuid::nil(),
        model: "test".into(),
        context_window: None,
        effort: None,
    };
    prepare_turn(c, "message".into(), None, route, false, vec![]).await
}

#[tokio::test]
async fn main_conversation_is_permanent_and_owner_scoped() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let ordinary = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO conversations(id,owner_id,title,created_at,updated_at) VALUES($1,$2,'Unum',1,1)",
    )
    .bind(ordinary.to_string())
    .bind(db.owner.to_string())
    .execute(&db.pool)
    .await?;
    db.migrate().await?;
    let other = Uuid::new_v4();
    sqlx::query("INSERT INTO accounts(id,email,display_name,role,status) VALUES($1,'second@example.invalid','Second','user','active')")
        .bind(other.to_string()).execute(&db.pool).await?;
    let chats = Conversations::load(db.clone()).await?;
    let page = chats
        .page(PageRequest::try_from(unum_proto::client::ConversationPageQuery::default()).unwrap())
        .await?;
    assert!(matches!(page.items.as_slice(), [s] if s.id == ordinary && !s.is_main));
    let main = page.main.unwrap();
    assert!(main.is_main && main.project.is_none() && main.title == "Unum");
    let second = chats.scoped(other);
    assert!(matches!(second.list().await?.as_slice(), [s] if s.is_main && s.id != main.id));
    assert!(second.get(main.id).await?.is_none());
    assert!(!chats.delete(main.id).await?);
    let c = chats.get(main.id).await?.unwrap();
    send(&c).await?;
    c.finish(Some(TurnOutcome::Completed)).await?;
    assert!(!chats.archive(c.id).await? && !chats.delete(c.id).await?);
    let files =
        crate::attachments::Attachments::new(db.clone(), Arc::new(object_store::memory::InMemory::new()));
    let req = serde_json::from_value(serde_json::json!({"turn":0,"regenerate":false}))?;
    let fork = chats.branch(&c, &req, &files).await?;
    assert!(!fork.summary().is_main && chats.delete(fork.id).await?);
    db.migrate().await?;
    let restored = Conversations::load(db).await?;
    let reopened = restored.get(main.id).await?.unwrap();
    assert!(reopened.summary().is_main && reopened.summary().title == "Unum");
    assert_eq!(reopened.active_history().2.len(), 1);
    assert_eq!(restored.list().await?.iter().filter(|s| s.is_main).count(), 1);
    Ok(())
}

#[tokio::test]
async fn archive_windows_are_exclusive_and_never_read_restored_chats() -> Result<()> {
    let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
    let c = chats.create("many turns", None).await?;
    for _ in 0..3 {
        send(&c).await?;
        c.finish(Some(TurnOutcome::Completed)).await?;
    }
    assert!(chats.archive(c.id).await?);
    let latest = chats.transcript_window(c.id, true, None, 2, Window::Turns).await?.unwrap();
    assert_eq!((latest.item_start, latest.turn_start, latest.items.len()), (1, 1, 2));
    let first =
        chats.transcript_window(c.id, true, Some(latest.item_start), 2, Window::Turns).await?.unwrap();
    assert_eq!((first.item_start, first.turn_start, first.items.len()), (0, 0, 1));
    assert!(chats.transcript_window(c.id, true, Some(4), 2, Window::Turns).await?.is_none());
    assert!(chats.restore(c.id).await?);
    assert!(chats.transcript_window(c.id, true, None, 2, Window::Turns).await?.is_none());
    Ok(())
}

#[tokio::test]
async fn archive_retires_handles_and_restores_history_after_restart() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let chats = Conversations::load(db.clone()).await?;
    let old = chats.create("title", None).await?;
    let id = old.id;
    send(&old).await?;
    assert!(chats.archive(id).await.is_err());
    old.finish(Some(TurnOutcome::Completed)).await?;
    let seq = old.open().result_seq;
    assert!(seq > 0);
    assert!(old.mark_read(seq).await?);
    assert!(chats.archive(id).await?);
    assert!(!chats.archive(id).await?);
    assert!(chats.get(id).await?.is_none());
    assert!(send(&old).await.is_err());
    let chats = Conversations::load(db).await?;
    assert!(matches!(chats.list().await?.as_slice(), [main] if main.is_main));
    let listing = chats.archived().await?;
    assert_eq!(listing.days, 0);
    assert_eq!(listing.conversations[0].conversation.id, id);
    assert_eq!(chats.archived_items(id).await?.unwrap().len(), 1);
    assert!(chats.restore(id).await?);
    assert!(!chats.restore(id).await?);
    assert!(chats.archived_items(id).await?.is_none());
    let fresh = chats.get(id).await?.unwrap();
    assert_eq!(fresh.with(|s| (s.status.result_seq, s.status.read_seq)), (seq, seq));
    assert_eq!(fresh.active_history().2.len(), 1);
    assert!(send(&old).await.is_err());
    send(&fresh).await?;
    fresh.finish(Some(TurnOutcome::Completed)).await?;
    old.persist().await?;
    assert_eq!(Conversations::load(chats.db.clone()).await?.get(id).await?.unwrap().open().items.len(), 2);
    Ok(())
}

#[tokio::test]
async fn archive_and_turn_admission_are_exclusive() -> Result<()> {
    let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
    let scheduled = chats.create_run("task", None, true).await?;
    assert!(chats.archive(scheduled.id).await.is_err());
    let c = chats.create("chat", None).await?;
    let (archive, turn) = tokio::join!(chats.archive(c.id), send(&c));
    assert!(matches!((archive, turn), (Ok(true), Err(_)) | (Err(_), Ok(()))));
    Ok(())
}

#[tokio::test]
async fn archive_cleanup_is_scoped_and_keeps_attachments() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let chats = Conversations::load(db.clone()).await?;
    let project = Uuid::new_v4();
    seed_project(&db, project).await?;
    let scoped = chats.create("project", Some(project)).await?.id;
    let global = chats.create("global", None).await?.id;
    sqlx::query("INSERT INTO attachments (id, conversation_id, name, mime, size, created_at,owner_id) VALUES ('file',$1,'a','text/plain',1,0,$2)")
        .bind(global.to_string()).bind(db.owner.to_string()).execute(&db.pool).await?;
    assert!(chats.archive(scoped).await?);
    assert!(chats.archive(global).await?);
    chats.delete_project_archives(project).await?;
    assert!(chats.archived_items(scoped).await?.is_none());
    assert!(!chats.delete_scheduled(global).await?);
    assert!(chats.delete(global).await?);
    assert!(!chats.delete(global).await?);
    assert_eq!(
        sqlx::query_scalar::<_, String>("SELECT conversation_id FROM attachments WHERE removal='' ")
            .fetch_one(&db.pool)
            .await?,
        global.to_string()
    );
    Ok(())
}

#[tokio::test]
async fn retention_rolls_back_and_worker_rechecks_policy() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let chats = Conversations::load(db.clone()).await?;
    let active = chats.create("active", None).await?.id;
    for _ in 0..2 {
        assert!(chats.archive(chats.create("old", None).await?.id).await?);
    }
    sqlx::query("UPDATE conversations SET archived_at=$1 WHERE archived_at IS NOT NULL")
        .bind(now() as i64 - 7 * 86400)
        .execute(&db.pool)
        .await?;
    let recent = chats.create("recent", None).await?.id;
    assert!(chats.archive(recent).await?);
    for days in [365, 180, 90, 30, 0] {
        chats.set_archive_days(days, 0).await?;
    }
    assert!(chats.set_archive_days(1, 5).await.is_err());
    assert!(chats.set_archive_days(7, -1).await.is_err());
    assert!(chats.set_archive_days(7, 1).await.is_err());
    chats.expire_if_current(7).await?;
    let listing = chats.archived().await?;
    assert_eq!(listing.days, 0);
    assert_eq!(listing.conversations.len(), 3);
    chats.set_archive_days(7, 2).await?;
    assert_eq!(chats.archived().await?.conversations.len(), 1);
    sqlx::query("UPDATE conversations SET archived_at=1 WHERE id=$1")
        .bind(recent.to_string())
        .execute(&db.pool)
        .await?;
    let chats = Conversations::load(db).await?;
    chats.expire_archives().await?;
    assert!(chats.archived().await?.conversations.is_empty());
    assert!(chats.get(active).await?.is_some());
    Ok(())
}
