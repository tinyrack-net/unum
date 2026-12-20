use super::*;
#[tokio::test]
async fn claim_and_restart() -> Result<()> {
    let url = std::env::var("SCHEDULER_TEST_DB").unwrap_or("sqlite::memory:".into());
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
