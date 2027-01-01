use super::*;
#[tokio::test]
async fn claim_and_restart() -> Result<()> {
    let url = std::env::var("SCHEDULER_TEST_DB").unwrap_or(unum_test_db::fresh().await?);
    let db = Db::connect(&url).await?;
    let d: Definition = serde_json::from_value(
        json!({"name":"test","action":{"type":"reminder","message":"Hi"},"trigger":{"frequency":"interval","minutes":5,"date":"2026-01-01","time":"09:00","timezone":"Asia/Seoul"},"notify":"always"}),
    )?;
    let t = Calendar::parse(&d.trigger)?.next(0)?.unwrap();
    let chats = crate::chat::Conversations::load(db.clone()).await?;
    let (_, mut events) = chats.sidebar.subscribe(false).await?;
    let id = create(&db, &d, t).await?;
    collect(&db, t - 1).await?;
    assert!(history(&db, id, 0).await?.is_empty());
    collect(&db, t + 600).await?;
    collect(&db, t + 600).await?;
    let tasks = list(&db).await?;
    let task = tasks.iter().find(|x| x.id == id).unwrap();
    assert_eq!(task.definition.timeout_minutes, Some(0));
    assert_eq!(task.next_at, t + 900);
    assert_eq!(task.occurrences, 3);
    let runs = history(&db, id, 0).await?;
    assert_eq!(runs.len(), 1);
    assert_eq!(runs[0].state, "queued");
    collect(&db, t + 900).await?;
    assert_eq!(history(&db, id, 0).await?[0].state, "skipped");
    sqlx::query("UPDATE scheduled_runs SET state='running' WHERE id=$1")
        .bind(runs[0].id.to_string())
        .execute(&db.pool)
        .await?;
    recover(&db).await?;
    assert_eq!(history(&db, id, 0).await?[1].state, "interrupted");
    recover(&db).await?;
    configure(&db, &settings(&db).await?).await?;
    // Creation, enqueue, skipped slot and recovery; no idle polling or repeated recovery.
    for version in 1..=4 {
        assert!(
            matches!(events.try_recv()?, unum_proto::client::ActivityEvent::ResourcesChanged {resources} if resources.collections["schedules"] == version)
        );
    }
    assert!(events.is_empty());
    sqlx::query("DELETE FROM scheduled_tasks WHERE id=$1").bind(id.to_string()).execute(&db.pool).await?;
    assert!(history(&db, id, 0).await?.is_empty());
    Ok(())
}

#[test]
fn scheduled_deadlines() -> Result<()> {
    use std::time::Duration;
    assert_eq!(timeout(None)?, Some(Duration::from_secs(900)));
    assert_eq!(timeout(Some(0))?, None);
    assert_eq!(timeout(Some(1))?, Some(Duration::from_secs(60)));
    assert_eq!(timeout(Some(60))?, Some(Duration::from_secs(3600)));
    assert!(timeout(Some(-1)).is_err());
    assert!(timeout(Some(61)).is_err());
    Ok(())
}

#[test]
fn edits_preserve_stored_limits_unless_explicitly_changed() -> Result<()> {
    let mut old: Definition = serde_json::from_value(json!({
        "name":"test", "action":{"type":"agent","prompt":"Hi"}, "notify":"always",
        "trigger":{"frequency":"daily","date":"2026-01-01","time":"09:00","timezone":"UTC"}
    }))?;
    let mut edit = old.clone();
    default_timeout(&mut edit, Some(&old));
    assert_eq!(edit.timeout_minutes, Some(15));
    old.timeout_minutes = Some(22);
    edit.timeout_minutes = None;
    default_timeout(&mut edit, Some(&old));
    assert_eq!(edit.timeout_minutes, Some(22));
    edit.timeout_minutes = Some(0);
    default_timeout(&mut edit, Some(&old));
    assert_eq!(edit.timeout_minutes, Some(0));
    Ok(())
}

#[tokio::test]
async fn global_poll_respects_owner_settings_and_suspension() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let other = db.scoped(Uuid::new_v4());
    let owner = other.owner.to_string();
    sqlx::query("INSERT INTO accounts(id,email,display_name,role,status) VALUES($1,'other@example.invalid','Other','user','disabled')")
        .bind(&owner).execute(&db.pool).await?;
    let mut d: Definition = serde_json::from_value(json!({
        "name":"test", "action":{"type":"reminder","message":"Hi"}, "notify":"always",
        "trigger":{"frequency":"daily","date":"2026-01-01","time":"09:00","timezone":"UTC"}
    }))?;
    let t = Calendar::parse(&d.trigger)?.next(0)?.unwrap();
    let first = create(&db, &d, t).await?;
    let second = create(&other, &d, t).await?;
    assert_eq!(list(&other).await?.len(), 1);
    assert_eq!(list(&db).await?[0].id, first);
    collect(&db, t).await?;
    assert_eq!(history(&db, first, 0).await?.len(), 1);
    assert!(history(&other, first, 0).await?.is_empty());
    assert_eq!(list(&other).await?[0].occurrences, 0);
    let mut config = settings(&db).await?;
    config.enabled = false;
    configure(&db, &config).await?;
    assert!(settings(&other).await?.enabled);
    assert!(queued(&db).await?.is_none());
    sqlx::query("UPDATE accounts SET status='active' WHERE id=$1").bind(&owner).execute(&db.pool).await?;
    collect(&db, t).await?;
    assert_eq!(queued(&db).await?.unwrap().try_get::<String, _>("task_id")?, second.to_string());
    assert!(history(&db, second, 0).await?.is_empty());
    let run = history(&other, second, 0).await?[0].id.to_string();
    assert!(!claim(&db, &run, false).await?);
    sqlx::query("UPDATE accounts SET status='disabled' WHERE id=$1").bind(&owner).execute(&db.pool).await?;
    assert!(queued(&db).await?.is_none());
    assert!(!claim(&other, &run, false).await?);
    sqlx::query("UPDATE accounts SET status='active' WHERE id=$1").bind(&owner).execute(&db.pool).await?;
    assert!(claim(&other, &run, false).await?);
    assert!(!claim(&other, &run, false).await?);
    assert!(
        sqlx::query("UPDATE scheduled_runs SET owner_id=$1 WHERE task_id=$2")
            .bind(&owner)
            .bind(first.to_string())
            .execute(&db.pool)
            .await
            .is_err()
    );
    let project = Uuid::new_v4();
    sqlx::query("INSERT INTO projects(id,name,env,path,created_at,updated_at,owner_id) VALUES($1,'test','test','/',0,0,$2)")
        .bind(project.to_string()).bind(&owner).execute(&db.pool).await?;
    d.project_id = Some(project);
    assert!(create(&db, &d, t).await.is_err());
    create(&other, &d, t).await?;
    Ok(())
}

#[tokio::test]
async fn task_pages_filter_before_limiting_and_seek_past_deleted_ties() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let mut d: Definition = serde_json::from_value(json!({
        "name":"Report %_", "action":{"type":"reminder","message":"Report %_"}, "notify":"always",
        "trigger":{"frequency":"daily","date":"2026-01-01","time":"09:00","timezone":"UTC"}
    }))?;
    let mut ids = [create(&db, &d, 1).await?, create(&db, &d, 1).await?];
    ids.sort_unstable();
    let paused = create(&db, &d, 1).await?;
    sqlx::query("UPDATE scheduled_tasks SET state='paused' WHERE id=$1")
        .bind(paused.to_string())
        .execute(&db.pool)
        .await?;
    d.name = "Report abc".into();
    create(&db, &d, 1).await?;
    sqlx::query("UPDATE scheduled_tasks SET created_at=1").execute(&db.pool).await?;
    let query = |cursor| IndexQuery {
        q: Some(" REPORT %_ ".into()),
        state: Some("active".into()),
        limit: Some(1),
        cursor,
        ..Default::default()
    };
    let (first, cursor) = task_page(&db, query(None).try_into()?).await?;
    assert_eq!(first.len(), 1);
    assert_eq!(first[0].id, ids[1]);
    assert!(cursor.is_some());
    assert!(TaskRequest::try_from(IndexQuery { state: None, ..query(cursor.clone()) }).is_err());
    assert!(TaskRequest::try_from(IndexQuery { limit: Some(0), ..query(None) }).is_err());
    sqlx::query("DELETE FROM scheduled_tasks WHERE id=$1").bind(ids[1].to_string()).execute(&db.pool).await?;
    d.name = "Report %_".into();
    create(&db, &d, 1).await?;
    let (last, end) = task_page(&db, query(cursor).try_into()?).await?;
    assert_eq!(last.len(), 1);
    assert_eq!(last[0].id, ids[0]);
    assert!(end.is_none());
    let lookup = || TaskRequest::try_from(IndexQuery { id: Some(paused), ..Default::default() });
    assert_eq!(task_page(&db, lookup()?).await?.0[0].id, paused);
    assert!(task_page(&db.scoped(Uuid::new_v4()), lookup()?).await?.0.is_empty());
    Ok(())
}

#[tokio::test]
async fn history_sequence_survives_prepends_with_identical_timestamps() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let d: Definition = serde_json::from_value(json!({
        "name":"test", "action":{"type":"reminder","message":"Hi"}, "notify":"always",
        "trigger":{"frequency":"daily","date":"2026-01-01","time":"09:00","timezone":"UTC"}
    }))?;
    let id = create(&db, &d, 1).await?;
    for _ in 0..3 {
        let mut tx = db.pool.begin().await?;
        enqueue(&mut tx, (&id.to_string(), 1), &d, 1, true, db.owner, Some("skip")).await?;
        tx.commit().await?;
    }
    let first = run_page(&db, id, None, 0, 2).await?;
    let mut tx = db.pool.begin().await?;
    enqueue(&mut tx, (&id.to_string(), 1), &d, 1, true, db.owner, Some("skip")).await?;
    tx.commit().await?;
    let before = Some(first[1].sequence);
    let tail = run_page(&db, id, before, 0, 2).await?;
    assert_eq!(tail.len(), 1);
    assert_eq!(tail[0].id, history(&db, id, 0).await?[3].id);
    assert!(run_page(&db.scoped(Uuid::new_v4()), id, before, 0, 2).await?.is_empty());
    Ok(())
}
