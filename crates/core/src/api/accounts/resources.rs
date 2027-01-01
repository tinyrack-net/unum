//! Server-wide resource policy. Each successful CAS is also its own audit record.
use super::*;
use unum_proto::runtime::{ResourcePolicy, ResourceReport, ResourceUpdate};

pub(crate) async fn load_resources(db: &Db) -> anyhow::Result<(i64, ResourcePolicy)> {
    let row: Option<(i64, String)> = sqlx::query_as(
        "SELECT revision,values_json FROM runtime_resource_history ORDER BY revision DESC LIMIT 1",
    )
    .fetch_optional(&db.pool)
    .await?;
    let Some((revision, json)) = row else {
        return Ok((0, ResourcePolicy::default()));
    };
    // Stored revisions preserve prior explicit values. Only newly introduced
    // settings inherit defaults. Unknown names and invalid stored values fail closed.
    let mut values: std::collections::BTreeMap<String, u64> = serde_json::from_str(&json)?;
    for field in ResourcePolicy::default().settings() {
        values.entry(field.key).or_insert(field.default_value);
    }
    let policy = ResourcePolicy::from_values(&values)
        .ok_or_else(|| anyhow::anyhow!("invalid runtime resource policy at revision {revision}"))?;
    Ok((revision, policy))
}

pub(super) async fn read(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
) -> ApiResult<ResourceReport> {
    let control = &app.runtime.control;
    let _guard = control.write.lock().await;
    authorize(&app, session, true).await?;
    let (revision, policy) = load_resources(&app.accounts.db).await.map_err(unavailable)?;
    Ok(Json(ResourceReport {
        catalog: crate::runtime::catalog::boundaries(),
        revision,
        settings: policy.settings(),
        recent: control.recent(),
    }))
}

pub(super) async fn update(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
    Json(req): Json<ResourceUpdate>,
) -> ApiResult<ResourceReport> {
    // A disconnected HTTP client must not cancel the task between persistence and apply.
    tokio::spawn(async move {
        let control = &app.runtime.control;
        let _guard = control.write.lock().await;
        let _accounts = app.accounts.write.lock().await;
        authorize(&app, session, true).await?;
        let policy =
            ResourcePolicy::from_values(&req.values).ok_or_else(|| invalid("invalid resource settings"))?;
        let revision = req
            .revision
            .checked_add(1)
            .filter(|r| *r > 0)
            .ok_or_else(|| invalid("invalid resource revision"))?;
        let result = sqlx::query(
            "INSERT INTO runtime_resource_history(revision,occurred_at,actor_id,values_json)
             SELECT $1,$2,$3,$4
             WHERE COALESCE((SELECT MAX(revision) FROM runtime_resource_history),0)=$5
             ON CONFLICT(revision) DO NOTHING",
        )
        .bind(revision)
        .bind(crate::store::now() as i64)
        .bind(app.owner.to_string())
        .bind(serde_json::to_string(&req.values).map_err(unavailable)?)
        .bind(req.revision)
        .execute(&app.accounts.db.pool)
        .await
        .map_err(unavailable)?;
        if result.rows_affected() != 1 {
            return Err(ApiError::new(StatusCode::CONFLICT, "resource settings changed; reload and retry"));
        }
        let settings = policy.settings();
        control.apply(revision, policy);
        Ok(Json(ResourceReport {
            catalog: crate::runtime::catalog::boundaries(),
            revision,
            settings,
            recent: control.recent(),
        }))
    })
    .await
    .map_err(unavailable)?
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_app::TestApp;

    fn request(revision: i64, tool_calls: u64) -> Json<ResourceUpdate> {
        let policy = ResourcePolicy { tool_calls, ..Default::default() };
        let values = policy.settings().into_iter().map(|s| (s.key, s.value)).collect();
        Json(ResourceUpdate { revision, values })
    }

    #[tokio::test]
    async fn previous_eight_settings_inherit_only_new_defaults() -> anyhow::Result<()> {
        let test = TestApp::new().await?;
        let db = &test.app.accounts.db;
        let mut values = ResourcePolicy::default()
            .settings()
            .into_iter()
            .take(8)
            .map(|s| (s.key, s.value))
            .collect::<std::collections::BTreeMap<_, _>>();
        values.insert("toolCalls".into(), 32);
        values.insert("dataCalls".into(), 64);
        sqlx::query("INSERT INTO runtime_resource_history(revision,occurred_at,actor_id,values_json) VALUES(1,1,$1,$2)").bind(db.owner.to_string()).bind(serde_json::to_string(&values)?).execute(&db.pool).await?;
        let (_, policy) = load_resources(db).await?;
        assert_eq!(policy.tool_calls, 32);
        assert_eq!(policy.data_calls, 64);
        assert_eq!(policy.browser_tabs, ResourcePolicy::default().browser_tabs);
        assert_eq!(policy.settings().len(), 17);
        Ok(())
    }
    #[tokio::test]
    async fn resources_require_a_live_admin_session() -> anyhow::Result<()> {
        let test = TestApp::new().await?;
        let app = test.app.clone();
        let (session, _) = app.store.create_session("admin", None).await?;
        let db = &app.accounts.db;
        sqlx::query("UPDATE accounts SET role='user' WHERE is_primary=1").execute(&db.pool).await?;
        assert!(matches!(
            read(Extension(app.clone()), Authed(session.clone())).await,
            Err(ApiError(StatusCode::FORBIDDEN, ..))
        ));
        assert!(matches!(
            update(Extension(app.clone()), Authed(session.clone()), request(0, 48)).await,
            Err(ApiError(StatusCode::FORBIDDEN, ..))
        ));
        sqlx::query("UPDATE accounts SET role='admin' WHERE is_primary=1").execute(&db.pool).await?;
        app.store.delete_session(session.id).await?;
        assert!(matches!(
            update(Extension(app.clone()), Authed(session), request(0, 48)).await,
            Err(ApiError(StatusCode::UNAUTHORIZED, ..))
        ));
        assert_eq!(load_resources(db).await?, (0, ResourcePolicy::default()));
        Ok(())
    }

    #[tokio::test]
    async fn resource_cas_preserves_history_and_restores_latest_policy() -> anyhow::Result<()> {
        let dir = tempfile::tempdir()?;
        let url = unum_test_db::for_path(&dir.path().join("resources.db")).await?;
        let db = Db::connect_until(&url, 53).await?;
        db.pool.close().await;
        let test = TestApp::open(&url, None).await?;
        let app = &test.app;
        let (session, _) = app.store.create_session("admin", None).await?;
        let get = || read(Extension(app.clone()), Authed(session.clone()));
        let put = |rev, calls| update(Extension(app.clone()), Authed(session.clone()), request(rev, calls));
        let initial = get().await.ok().unwrap();
        assert_eq!(initial.revision, 0);
        assert_eq!(initial.settings, ResourcePolicy::default().settings());
        assert!(matches!(put(0, u64::MAX).await, Err(ApiError(StatusCode::BAD_REQUEST, ..))));
        assert!(matches!(put(1, 48).await, Err(ApiError(StatusCode::CONFLICT, ..))));
        let (first, second) = tokio::join!(put(0, 48), put(0, 64));
        let (saved, rejected) = if first.is_ok() { (first, second) } else { (second, first) };
        assert!(matches!(rejected, Err(ApiError(StatusCode::CONFLICT, ..))));
        let saved = saved.ok().unwrap();
        assert_eq!(saved.revision, 1);
        assert_eq!(get().await.ok().unwrap().settings, saved.settings);
        assert_eq!(put(1, 96).await.ok().unwrap().revision, 2);
        app.accounts.db.pool.close().await;
        drop(test);
        let db = Db::connect(&url).await?;
        let (revision, policy) = load_resources(&db).await?;
        assert_eq!((revision, policy.tool_calls), (2, 96));
        let rows: Vec<(i64, String, String)> = sqlx::query_as(
            "SELECT revision,actor_id,values_json FROM runtime_resource_history ORDER BY revision",
        )
        .fetch_all(&db.pool)
        .await?;
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].0, 1);
        assert_eq!(rows[0].1, crate::PRIMARY.to_string());
        let previous = ResourcePolicy::from_values(&serde_json::from_str(&rows[0].2)?).unwrap();
        assert_eq!(previous.settings(), saved.settings);
        Ok(())
    }
}
