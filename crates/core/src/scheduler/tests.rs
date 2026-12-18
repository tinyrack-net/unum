use super::*;
#[tokio::test]
async fn claim_and_restart() -> Result<()> {
    let url = std::env::var("SCHEDULER_TEST_DB").unwrap_or("sqlite::memory:".into());
    let db = Db::connect(&url).await?;
    let d: Definition = serde_json::from_value(
        json!({"name":"test","action":{"type":"reminder","message":"Hi"},"trigger":{"frequency":"interval","minutes":5,"date":"2026-01-01","time":"09:00","timezone":"Asia/Seoul"},"notify":"always"}),
    )?;
    let t = Calendar::parse(&d.trigger)?.next(0)?.unwrap();
    let id = create(&db, &d, t).await?;
    collect(&db, t - 1).await?;
    assert!(history(&db, id, 0).await?.is_empty());
    collect(&db, t + 600).await?;
    collect(&db, t + 600).await?;
    let tasks = list(&db).await?;
    let task = tasks.iter().find(|x| x.id == id).unwrap();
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
    sqlx::query("DELETE FROM scheduled_tasks WHERE id=$1").bind(id.to_string()).execute(&db.pool).await?;
    assert!(history(&db, id, 0).await?.is_empty());
    Ok(())
}
