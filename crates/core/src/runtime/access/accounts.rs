use super::*;
use std::sync::{Arc, Mutex, Weak};
use tokio::sync::{OwnedRwLockWriteGuard, RwLock};
use uuid::Uuid;

// The server has a single writer process. Serialize new bindings with the
// gap between rotating the account and editing the Vault schema.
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

pub(crate) struct CredentialEdit {
    _guard: OwnedRwLockWriteGuard<()>,
    id: Uuid,
}

/// Commit the isolation fence BEFORE mutating Vault.
pub(crate) async fn begin_credential_edit(app: &UserScope, id: Uuid) -> Result<CredentialEdit> {
    let guard = edits(app.store.db.owner).write_owned().await;
    rotate(app, id, false).await?;
    Ok(CredentialEdit { _guard: guard, id })
}

impl CredentialEdit {
    pub(crate) async fn finish(self, app: &UserScope, success: bool, deleted: bool) -> Result<()> {
        if success && deleted {
            rotate(app, self.id, true).await?;
        }
        Ok(())
    }
}

async fn rotate(app: &UserScope, id: Uuid, unlink: bool) -> Result<()> {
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
        let mut new = old;
        if unlink {
            for c in new.credentials.values_mut().filter(|c| c.id == Some(id)) {
                c.id = None;
                c.bound_origins.clear();
            }
        }
        changes.push((name.to_owned(), new));
    }
    // Inline scripts may use an authorized Vault alias without a capsule row.
    // Rotate the policy fence even when no installed capsule references it.
    let changed = !changes.is_empty() || !unlink;
    if changed {
        let revision = db.bump_policy(&mut tx).await?.try_into()?;
        for (name, mut access) in changes {
            access.revision = revision;
            write(&mut tx, &owner, &name, &access).await?;
        }
    }
    tx.commit().await?;
    if changed {
        db.changed("policy");
        app.runtime.changed();
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use unum_proto::vault::PutSecret;

    #[tokio::test]
    async fn unbound_credential_rotation_fences_inline_scripts() -> Result<()> {
        let test = crate::test_app::TestApp::new().await?;
        let app = &test.app;
        let before = app.store.policy().await?.revision;
        let edit = begin_credential_edit(app, Uuid::new_v4()).await?;
        assert!(app.store.policy().await?.revision > before);
        edit.finish(app, true, false).await?;
        Ok(())
    }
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

    #[tokio::test]
    async fn account_survives_hint_changes_and_destination_changes() -> Result<()> {
        let fixture = crate::test_app::TestApp::new().await?;
        let app = &fixture.app;
        let (a, _) = setup(app).await?;
        bind(app, Some(a)).await?;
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
        Ok(())
    }

    #[tokio::test]
    async fn account_changes_never_restore_a_stamp() -> Result<()> {
        let fixture = crate::test_app::TestApp::new().await?;
        let app = &fixture.app;
        let (a, b) = setup(app).await?;
        bind(app, Some(a)).await?;
        let stale = load(app, "demo").await?;
        bind(app, Some(b)).await?;
        bind(app, Some(a)).await?;
        assert!(check_stamp(&app.store.db, "demo", stale.revision).await.is_err());
        Ok(())
    }
    #[tokio::test]
    async fn credential_edits_invalidate_access_and_deletion_unlinks_bindings() -> Result<()> {
        let fixture = crate::test_app::TestApp::new().await?;
        let app = &fixture.app;
        let (a, b) = setup(app).await?;
        bind(app, Some(a)).await?;
        let stale = load(app, "demo").await?;
        begin_credential_edit(app, a).await?.finish(app, false, false).await?;
        begin_credential_edit(app, a).await?.finish(app, true, false).await?;
        assert_eq!(load(app, "demo").await?.credentials["mail"].id, Some(a));
        assert!(check_stamp(&app.store.db, "demo", stale.revision).await.is_err());
        bind(app, Some(b)).await?;
        begin_credential_edit(app, a).await?.finish(app, true, false).await?;
        bind(app, Some(a)).await?;
        begin_credential_edit(app, a).await?.finish(app, true, true).await?;
        assert_eq!(load(app, "demo").await?.credentials["mail"].id, None);
        Ok(())
    }
}
