//! Only the active account set lives in capsule_projects. Swap both stores
//! under the same project lock as the grant write. Never infer ownership from
//! key names or execute a capsule's SQL to partition its data.
use super::*;
use crate::runtime::script_digest;
use serde_json::json;

fn prefix(id: &str) -> String {
    // Literal LIKE prefix, including for capsule IDs containing underscores.
    format!("capsule-data:{}:", script_digest(&json!(id)))
}

pub(crate) async fn clear(conn: &mut AnyConnection, owner: &str, id: &str) -> Result<()> {
    sqlx::query("DELETE FROM settings WHERE owner_id=$1 AND key LIKE $2")
        .bind(owner)
        .bind(format!("{}%", prefix(id)))
        .execute(conn)
        .await?;
    Ok(())
}

use std::sync::{Arc, Mutex, Weak};
use tokio::sync::{OwnedRwLockWriteGuard, RwLock};
use uuid::Uuid;

// The server has a single writer process. Serialize new bindings with the
// gap between rotating the account and editing the separate Vault DB.
pub(super) fn edits(owner: Uuid) -> Arc<RwLock<()>> {
    static LOCKS: Mutex<BTreeMap<Uuid, Weak<RwLock<()>>>> = Mutex::new(BTreeMap::new());
    let mut locks = LOCKS.lock().unwrap();
    if let Some(lock) = locks.get(&owner).and_then(Weak::upgrade) {
        return lock;
    }
    locks.retain(|_, lock| lock.strong_count() != 0);
    let lock = Arc::new(RwLock::new(()));
    locks.insert(owner, Arc::downgrade(&lock));
    lock
}

fn version_key(id: Uuid) -> String {
    format!("capsule-account:{id}")
}

// Account identity is independent of source hints and destination permissions.
async fn scope(conn: &mut AnyConnection, owner: &str, access: &CapsuleAccess) -> Result<String> {
    let bindings: Vec<_> =
        access.credentials.iter().filter_map(|(alias, c)| c.id.map(|id| (alias, id, &c.kind))).collect();
    let mut versions = Vec::new();
    for (_, id, ..) in &bindings {
        let version: Option<String> =
            sqlx::query_scalar("SELECT value FROM settings WHERE owner_id=$1 AND key=$2")
                .bind(owner)
                .bind(version_key(*id))
                .fetch_optional(&mut *conn)
                .await?;
        versions.push(version);
    }
    Ok(script_digest(&json!([bindings, versions])))
}

pub(super) async fn switch(
    conn: &mut AnyConnection,
    owner: &str,
    id: &str,
    old: &CapsuleAccess,
    new: &CapsuleAccess,
) -> Result<bool> {
    let from = scope(conn, owner, old).await?;
    let to = scope(conn, owner, new).await?;
    swap(conn, owner, id, from, to).await
}

async fn swap(conn: &mut AnyConnection, owner: &str, id: &str, from: String, to: String) -> Result<bool> {
    if from == to {
        return Ok(false);
    }
    let (kv, sql, epoch, view): (String, String, String, i64) = sqlx::query_as(
        "SELECT storage,db_image,epoch,has_view FROM capsule_projects WHERE owner_id=$1 AND id=$2",
    )
    .bind(owner)
    .bind(id)
    .fetch_one(&mut *conn)
    .await?;
    let prefix = format!("{}{}:", prefix(id), script_digest(&json!(epoch)));
    // An inactive scope has at most one parked copy. Refuse to overwrite an
    // unexpected copy; a failed swap rolls the whole access transaction back.
    if kv != "{}" || !sql.is_empty() {
        sqlx::query("INSERT INTO settings(owner_id,key,value) VALUES($1,$2,$3)")
            .bind(owner)
            .bind(format!("{prefix}{from}"))
            .bind(serde_json::to_string(&(kv, sql))?)
            .execute(&mut *conn)
            .await?;
    }
    let parked: Option<String> =
        sqlx::query_scalar("DELETE FROM settings WHERE owner_id=$1 AND key=$2 RETURNING value")
            .bind(owner)
            .bind(format!("{prefix}{to}"))
            .fetch_optional(&mut *conn)
            .await?;
    let (kv, sql): (String, String) = match parked {
        Some(raw) => serde_json::from_str(&raw)?,
        None => ("{}".into(), String::new()),
    };
    ensure!(
        kv.len() <= if view == 1 { 262144 } else { 1048576 } && sql.len() <= 349528,
        "stored capsule account exceeds storage limit"
    );
    // Never restore a generation, even on A -> B -> A. This also fences
    // browser requests, automation snapshots and staged refresh writes.
    sqlx::query("UPDATE capsule_projects SET storage=$3,db_image=$4,generation=generation+1 WHERE owner_id=$1 AND id=$2")
        .bind(owner).bind(id).bind(kv).bind(sql).execute(conn).await?;
    Ok(true)
}

pub(crate) struct CredentialEdit {
    _guard: OwnedRwLockWriteGuard<()>,
    id: Uuid,
    previous: Option<String>,
}

/// Commit the isolation fence BEFORE mutating Vault. A crash or cancellation
/// between the two databases leaves a fresh active scope, never stale data.
pub(crate) async fn begin_credential_edit(app: &UserScope, id: Uuid) -> Result<CredentialEdit> {
    let guard = edits(app.store.db.owner).write_owned().await;
    let next = Uuid::new_v4().to_string();
    let previous = rotate(app, id, Some(next), false).await?;
    Ok(CredentialEdit { _guard: guard, id, previous })
}

impl CredentialEdit {
    pub(crate) async fn finish(self, app: &UserScope, success: bool, deleted: bool) -> Result<()> {
        if !success || deleted {
            rotate(app, self.id, self.previous, success && deleted).await?;
        }
        Ok(())
    }
}

async fn rotate(app: &UserScope, id: Uuid, next: Option<String>, unlink: bool) -> Result<Option<String>> {
    let db = &app.store.db;
    let owner = db.owner.to_string();
    let mut tx = db.pool.begin().await?;
    let rows: Vec<(String, String)> = sqlx::query_as(
        "SELECT key,value FROM settings WHERE owner_id=$1 AND key LIKE 'capsule_access:%' ORDER BY key",
    )
    .bind(&owner)
    .fetch_all(&mut *tx)
    .await?;
    let mut changes = Vec::new();
    for (key, value) in rows {
        let Some(name) = key.strip_prefix("capsule_access:") else { continue };
        let linked = |a: &CapsuleAccess| a.credentials.values().any(|c| c.id == Some(id));
        if !linked(&serde_json::from_str(&value)?) {
            continue;
        }
        let lock = sqlx::query("UPDATE capsule_projects SET title=title WHERE owner_id=$1 AND id=$2")
            .bind(&owner)
            .bind(name)
            .execute(&mut *tx)
            .await?;
        if lock.rows_affected() == 0 {
            continue;
        }
        let Some(raw) = read(&mut tx, &owner, name).await?.saved else { continue };
        let old: CapsuleAccess = serde_json::from_str(&raw)?;
        if !linked(&old) {
            continue;
        }
        let mut new = old.clone();
        if unlink {
            for c in new.credentials.values_mut().filter(|c| c.id == Some(id)) {
                c.id = None;
                c.bound_origins.clear();
            }
        }
        let from = scope(&mut tx, &owner, &old).await?;
        changes.push((name.to_owned(), new, from));
    }
    let previous: Option<String> =
        sqlx::query_scalar("DELETE FROM settings WHERE owner_id=$1 AND key=$2 RETURNING value")
            .bind(&owner)
            .bind(version_key(id))
            .fetch_optional(&mut *tx)
            .await?;
    if let Some(version) = next.filter(|_| !unlink) {
        sqlx::query("INSERT INTO settings(owner_id,key,value) VALUES($1,$2,$3)")
            .bind(&owner)
            .bind(version_key(id))
            .bind(version)
            .execute(&mut *tx)
            .await?;
    }
    let changed = !changes.is_empty();
    if changed {
        let revision = db.bump_policy(&mut tx).await?.try_into()?;
        for (name, mut access, from) in changes {
            let to = scope(&mut tx, &owner, &access).await?;
            swap(&mut tx, &owner, &name, from, to).await?;
            access.revision = revision;
            write(&mut tx, &owner, &name, &access).await?;
        }
    }
    tx.commit().await?;
    if changed {
        db.changed("policy");
        app.runtime.changed();
    }
    Ok(previous)
}

#[cfg(test)]
mod tests {
    use super::*;
    use unum_proto::vault::PutSecret;

    async fn setup(app: &UserScope) -> Result<(Uuid, Uuid)> {
        app.runtime.create_automation("demo", "first").await?;
        let manifest = json!({"tools":{},"permissions":{"credentials":{"mail":{"title":"Mail","kind":"login","origins":["https://mail.example"]}}}});
        app.runtime
            .manage(
                "capsule_write",
                &json!({"capsule":"demo","path":"capsule.json","content":manifest.to_string()}),
            )
            .await?;
        let login = PutSecret {
            kind: SecretKind::Login,
            name: "First".into(),
            origins: vec!["https://mail.example".into()],
            fields: [("username".into(), "fixture".into())].into(),
        };
        let a = app.vault.create(&login).await?.id;
        let b = app.vault.create(&PutSecret { name: "Second".into(), ..login }).await?.id;
        Ok((a, b))
    }

    async fn bind(app: &UserScope, id: Option<Uuid>) -> Result<()> {
        let mut grant = load(app, "demo").await?;
        grant.credentials.get_mut("mail").unwrap().id = id;
        save(app, "demo", grant).await?;
        Ok(())
    }

    async fn store(app: &UserScope, data: &str) -> Result<()> {
        let r = &app.runtime;
        let mut s = r.snapshot("demo").await?;
        s.storage.insert("key".into(), json!(data));
        r.commit_capsule("demo", &s.generation, &s.storage, Some(data)).await
    }

    async fn check(app: &UserScope, data: &str) -> Result<()> {
        let s = app.runtime.snapshot("demo").await?;
        assert_eq!(s.db_image, data);
        if data.is_empty() {
            assert!(s.storage.is_empty())
        } else {
            assert_eq!(s.storage["key"], data)
        }
        Ok(())
    }

    #[tokio::test]
    async fn account_survives_hint_changes_and_destination_changes() -> Result<()> {
        let fixture = crate::test_app::TestApp::new().await?;
        let app = &fixture.app;
        let (a, _) = setup(app).await?;
        bind(app, Some(a)).await?;
        store(app, "current").await?;
        let destination = "https://api.example";
        let manifest = json!({"tools":{},"permissions":{"network":[destination],"credentials":{"mail":{
            "title":"Updated","kind":"login","origins":["https://hint.example"],"fields":["password"]}}}});
        app.runtime
            .manage(
                "capsule_write",
                &json!({"capsule":"demo","path":"capsule.json","content":manifest.to_string()}),
            )
            .await?;
        let mut grant = load(app, "demo").await?;
        assert_eq!(grant.credentials["mail"].id, Some(a));
        assert!(grant.credentials["mail"].bound_origins.is_empty());
        grant.credentials.get_mut("mail").unwrap().bound_origins = vec!["https://hint.example".into()];
        assert!(save(app, "demo", grant.clone()).await.is_err());
        grant.credentials.get_mut("mail").unwrap().bound_origins = vec![destination.into()];
        let saved = save(app, "demo", grant).await?;
        assert_eq!(load(app, "demo").await?, saved);
        check(app, "current").await?;
        Ok(())
    }

    #[tokio::test]
    async fn account_switch_preserves_both_stores_but_never_restores_a_stamp() -> Result<()> {
        let fixture = crate::test_app::TestApp::new().await?;
        let app = &fixture.app;
        let r = &app.runtime;
        let (a, b) = setup(app).await?;
        store(app, "local").await?;
        bind(app, Some(a)).await?;
        check(app, "").await?;
        store(app, "account A").await?;
        let stale = r.snapshot("demo").await?;
        bind(app, Some(a)).await?;
        assert_eq!(stale.generation, r.snapshot("demo").await?.generation);
        bind(app, Some(b)).await?;
        check(app, "").await?;
        store(app, "account B").await?;
        bind(app, None).await?;
        check(app, "local").await?;
        bind(app, Some(a)).await?;
        check(app, "account A").await?;
        assert!(r.commit_capsule("demo", &stale.generation, &stale.storage, Some("late")).await.is_err());
        bind(app, Some(b)).await?;
        check(app, "account B").await?;
        r.manage(
            "capsule_write",
            &json!({"capsule":"demo","path":"capsule.json","content":"{\"tools\":{}}"}),
        )
        .await?;
        check(app, "local").await?;
        r.remove_capsule("demo", false).await?;
        let count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM settings WHERE key LIKE 'capsule-data:%'")
            .fetch_one(&app.store.db.pool)
            .await?;
        assert_eq!(count, 0);
        Ok(())
    }

    #[tokio::test]
    async fn credential_edits_fence_active_and_parked_accounts_and_restore_on_failure() -> Result<()> {
        let fixture = crate::test_app::TestApp::new().await?;
        let app = &fixture.app;
        let (a, b) = setup(app).await?;
        bind(app, Some(a)).await?;
        store(app, "old").await?;
        let stale = app.runtime.snapshot("demo").await?;
        begin_credential_edit(app, a).await?.finish(app, false, false).await?;
        check(app, "old").await?;
        begin_credential_edit(app, a).await?.finish(app, true, false).await?;
        assert_eq!(load(app, "demo").await?.credentials["mail"].id, Some(a));
        check(app, "").await?;
        assert!(app.runtime.commit_capsule("demo", &stale.generation, &stale.storage, None).await.is_err());
        store(app, "new").await?;
        bind(app, Some(b)).await?;
        begin_credential_edit(app, a).await?.finish(app, true, false).await?;
        bind(app, Some(a)).await?;
        check(app, "").await?;
        begin_credential_edit(app, a).await?.finish(app, true, true).await?;
        assert_eq!(load(app, "demo").await?.credentials["mail"].id, None);
        Ok(())
    }
}
