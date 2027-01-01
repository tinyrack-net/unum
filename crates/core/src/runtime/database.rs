use super::*;
use sqlx::Row;
#[cfg(test)]
use uuid::Uuid;

#[cfg(test)]
#[tokio::test]
async fn shared_client_separates_files_and_automation_sources() -> Result<()> {
    let primary = Resources::memory().await?;
    let user = primary.test_user().await?;
    assert!(Arc::ptr_eq(&primary.store, &user.store));
    let path = key("capsules", "old")?;
    assert_eq!(user.scoped(crate::PRIMARY).object_path(path.clone()), path);
    assert_eq!(user.object_path(path.clone()), Path::from(format!("users/{}/{path}", user.db.owner)));
    for (r, code) in [(&primary, "return 1"), (&user, "return 2")] {
        assert!(r.list("capsules").await?.is_empty());
        r.store
            .put(
                &r.object_path(key("capsules", "old")?),
                serde_json::to_vec(&json!({"script":{"code":code},"storage":{}}))?.into(),
            )
            .await?;
        assert!(r.snapshot("old").await.is_err());
        r.create_automation("math", "epoch").await?;
        r.manage("capsule_write", &json!({"capsule":"math","path":"main.js","content":code})).await?;
    }
    assert_eq!(user.snapshot("math").await?.files["main.js"], "return 2");
    assert_eq!(primary.snapshot("math").await?.files["main.js"], "return 1");
    user.remove_capsule("math", false).await?;
    assert_eq!(primary.capsule_names().await?, ["math"]);
    assert!(user.capsule_names().await?.is_empty());
    Ok(())
}

#[cfg(test)]
#[tokio::test]
async fn metadata_preserves_automation_identity() -> Result<()> {
    let r = Resources::memory().await?;
    let id = "sample";
    r.create_automation(id, "first").await?;
    let digest = r.capsule_info(id).await?["source_id"].clone();
    let change = serde_json::from_value(
        json!({"op":"metadata","title":"Demo","description":"test","icon":"book","color":"blue","revision":1,"generation":0}),
    )?;
    let card = r.manage_pod(id, change, false).await?.unwrap();
    assert_eq!(card.id, id);
    assert_eq!(r.capsule_info(id).await?["source_id"], digest);
    assert_eq!(r.pod_revision(id, 2).await?.icon.as_deref(), Some("book"));
    assert_eq!(r.capsule_names().await?, [id]);
    Ok(())
}

#[cfg(test)]
#[tokio::test]
async fn reset_rejects_stale_writes() -> Result<()> {
    let r = Resources::memory().await?;
    r.create_automation("old", "epoch").await?;
    let old = r.snapshot("old").await?;
    r.remove_capsule("old", true).await?;
    assert!(r.commit_capsule("old", &old.generation, &old.storage).await.is_err());
    r.remove_capsule("old", false).await?;
    assert!(r.capsule_names().await?.is_empty());
    Ok(())
}

#[cfg(test)]
#[tokio::test]
async fn files_are_live_even_when_broken() -> Result<()> {
    let r = Resources::memory().await?;
    let chats = crate::chat::Conversations::load(r.db.clone()).await?;
    let (_, mut events) = chats.sidebar.subscribe(false).await?;
    r.manage("capsule_create", &json!({"capsule":"math"})).await?;
    events.try_recv()?;
    r.capsule_info("math").await?;
    r.capsule_names().await?;
    let write = |p: &str, c: &str| json!({"capsule":"math","path":p,"content":c});
    assert!(r.manage("capsule_write", &write("../bad.js", "x")).await.is_err());
    assert!(events.is_empty());
    r.manage("capsule_write", &write("capsule.json", "{")).await?;
    assert!(
        matches!(events.try_recv()?, unum_proto::client::ActivityEvent::ResourcesChanged {resources} if resources.collections["capsules"] == 2)
    );
    assert!(r.capsule_info("math").await?["manifest"].is_null());
    let manifest = json!({"tools":{"sum":{"entry":"./index.js","description":"sum","inputSchema":{"type":"object","required":["x"]}},"bad":{}}});
    r.manage("capsule_write", &write("capsule.json", &manifest.to_string())).await?;
    r.manage("capsule_write", &write("index.js", "export default ({x})=>x")).await?;
    let specs = r.capsule_specs().await?;
    assert_eq!(specs.len(), 1);
    assert_eq!(specs[0].function.name, "capsule__math__sum");
    let snap = r.snapshot("math").await?;
    assert!(snap.script(Some("sum"), &json!({}), false).is_err());
    snap.script(Some("sum"), &json!({"x":2}), false)?;
    r.manage("capsule_create", &json!({"capsule":"report"})).await?;
    let relay = json!({"tools":{"run":{"entry":"relay.js","description":"relay","inputSchema":{"type":"object"},"calls":["capsule__math__sum"]}}});
    for (path, content) in [("capsule.json", relay.to_string()), ("relay.js", "export default ()=>1".into())]
    {
        r.manage("capsule_write", &json!({"capsule":"report","path":path,"content":content})).await?;
    }
    let reviewed = r.schedule_digest("report", Some("run"), &json!({})).await?;
    let edit = json!({"capsule":"math","path":"index.js","oldText":"=>x","newText":"=>x+1","revision":snap.revision});
    r.manage("capsule_edit", &edit).await?;
    assert!(r.manage("capsule_edit", &edit).await.is_err());
    assert_ne!(reviewed, r.schedule_digest("report", Some("run"), &json!({})).await?);
    assert_ne!(snap.digest(Some("sum"))?, r.snapshot("math").await?.digest(Some("sum"))?);
    Ok(())
}

#[cfg(test)]
#[tokio::test]
async fn settings_sources_are_atomic_and_cannot_edit_grants() -> Result<()> {
    let r = Resources::memory().await?;
    let chats = crate::chat::Conversations::load(r.db.clone()).await?;
    let (_, mut events) = chats.sidebar.subscribe(false).await?;
    r.manage("capsule_create", &json!({"capsule":"math"})).await?;
    events.try_recv()?;
    r.capsule_info("math").await?;
    r.capsule_names().await?;
    let info = r.capsule_info("math").await?;
    let request = |p: &str| unum_proto::runtime::PutCapsuleSources {
        revision: 1,
        source_id: info["source_id"].as_str().unwrap().into(),
        files: BTreeMap::from([(p.into(), "export default 1".into())]),
    };
    for p in ["capsule.json", "../a.js", "./lib.js", "capsule.json/main.js"] {
        assert!(r.save_sources("math", request(p)).await.is_err());
    }
    assert_eq!(info, r.capsule_info("math").await?);
    r.save_sources("math", request("src/main.js")).await?;
    assert!(r.save_sources("math", request("old.js")).await.is_err());
    let saved = r.capsule_info("math").await?;
    assert_eq!(saved["revision"], 2);
    assert_eq!(saved["manifest"], info["manifest"]);
    assert_eq!(saved["files"]["src/main.js"], "export default 1");
    Ok(())
}

#[cfg(test)]
#[tokio::test]
async fn migration_preserves_both_sides_of_a_name_collision() -> Result<()> {
    let db = crate::db::Db::connect_until(&unum_test_db::fresh().await?, 29).await?;
    let mut pool_conn = db.pool.acquire().await?;
    let conn = &mut *pool_conn;
    sqlx::raw_sql(r#"INSERT INTO capsules(name,generation,storage) VALUES('x','stamp','{"old":1}');
    INSERT INTO capsule_files VALUES('x','lib.js','한글');
    INSERT INTO pod_ids VALUES('x');
    INSERT INTO pods(id,title,code,revision,storage,db_image,browser) VALUES('x','view','code',2,'{"view":1}','base64',1);
    INSERT INTO pod_history VALUES('x',1,'original','first','{}');"#).execute(&mut *conn).await?;
    sqlx::query("INSERT INTO capsule_imports VALUES ('old')").execute(&mut *conn).await?;
    drop(pool_conn);
    db.migrate().await?;
    let mut pool_conn = db.pool.acquire().await?;
    let conn = &mut *pool_conn;
    for query in [
        "SELECT DISTINCT owner_id FROM capsule_projects",
        "SELECT DISTINCT owner_id FROM capsule_history",
        "SELECT DISTINCT owner_id FROM capsule_ids",
        "SELECT DISTINCT owner_id FROM capsule_imports",
    ] {
        let owners: Vec<String> = sqlx::query_scalar(query).fetch_all(&mut *conn).await?;
        assert_eq!(owners, [crate::PRIMARY.to_string()]);
    }
    let row = sqlx::query("SELECT * FROM capsule_projects WHERE id='x' AND has_view=0")
        .fetch_one(&mut *conn)
        .await?;
    assert_eq!(row.get::<String, _>("storage"), r#"{"old":1}"#);
    assert!(row.try_get::<i64, _>("agent_tools").is_err());
    assert_eq!(row.get::<String, _>("description"), "");
    assert_eq!(serde_json::from_str::<Value>(&row.get::<String, _>("files"))?["lib.js"], "한글");
    let count:i64=sqlx::query_scalar("SELECT COUNT(*) FROM capsule_projects p JOIN capsule_history h ON p.owner_id=h.owner_id AND p.id=h.id WHERE p.has_view=1 AND p.id<>'x' AND p.browser=0 AND p.db_image='base64' AND h.code='first' AND h.icon='' AND p.color=''").fetch_one(&mut *conn).await?;
    assert_eq!(count, 1);
    Ok(())
}

/// Another writer committed first. Nothing was overwritten.
#[derive(Debug)]
pub(super) struct Overtaken;
impl std::fmt::Display for Overtaken {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("capsule changed; nothing was saved")
    }
}
impl std::error::Error for Overtaken {}

type State = BTreeMap<String, Value>;
pub(super) struct Snapshot {
    pub files: BTreeMap<String, String>,
    pub epoch: String,
    pub storage: State,
    pub generation: String,
    pub revision: i64,
    pub has_view: bool,
}
impl Snapshot {
    pub fn legacy(&self) -> Result<Script> {
        Ok(serde_json::from_str(self.files.get("script.json").context("missing legacy script")?)?)
    }
}
impl Resources {
    pub async fn capsule_names(&self) -> Result<Vec<String>> {
        Ok(sqlx::query_scalar("SELECT id FROM capsule_projects WHERE owner_id=$1 ORDER BY id")
            .bind(self.db.owner.to_string())
            .fetch_all(&self.db.pool)
            .await?)
    }
    pub(super) async fn check_capsule_stamp(&self, name: &str, stamp: &str) -> Result<()> {
        let active:i64=sqlx::query_scalar("SELECT COUNT(*) FROM capsule_projects WHERE owner_id=$1 AND id=$2 AND (epoch || ':' || revision || ':' || generation)=$3").bind(self.db.owner.to_string()).bind(name).bind(stamp).fetch_one(&self.db.pool).await?;
        ensure!(active == 1, "capsule changed");
        Ok(())
    }
    pub(crate) async fn schedulable_capsules(&self) -> Result<Vec<String>> {
        // Include legacy automations, but never offer a view-only project as a task.
        Ok(self.tool_pods().await?.into_iter().map(|p| p.id).collect())
    }
    // A single statement gives both backends a consistent snapshot, without holding
    // a database connection while waiting for approval or executing JavaScript.
    pub(super) async fn snapshot(&self, name: &str) -> Result<Snapshot> {
        let row=sqlx::query("SELECT revision,storage,files,has_view,epoch,epoch || ':' || revision || ':' || generation AS stamp FROM capsule_projects WHERE owner_id=$1 AND id=$2").bind(self.db.owner.to_string()).bind(name).fetch_optional(&self.db.pool).await?.context("capsule not found")?;
        Ok(Snapshot {
            epoch: row.try_get("epoch")?,
            generation: row.try_get("stamp")?,
            revision: row.try_get("revision")?,
            storage: serde_json::from_str(row.try_get("storage")?)?,
            files: serde_json::from_str(row.try_get("files")?)?,
            has_view: row.try_get::<i64, _>("has_view")? == 1,
        })
    }
    pub async fn capsule_info(&self, name: &str) -> Result<Value> {
        let s = self.snapshot(name).await?;
        Ok(
            json!({"name":name,"has_view":s.has_view,"revision":s.revision,"source_id":script_digest(&json!(s.files)),"script":if s.files.contains_key("capsule.json"){None}else{s.legacy().ok()},"paths":s.files.keys().collect::<Vec<_>>(),"manifest":s.files.get("capsule.json").and_then(|src|serde_json::from_str::<Value>(src).ok()),"files":s.files,"stored_keys":s.storage.len()}),
        )
    }
    pub(super) async fn commit_capsule(&self, name: &str, expected: &str, state: &State) -> Result<()> {
        let mut conn = self.db.pool.acquire().await?;
        self.commit_capsule_on(&mut conn, name, expected, state).await
    }
    pub(super) async fn commit_capsule_on(
        &self,
        conn: &mut sqlx::AnyConnection,
        name: &str,
        expected: &str,
        state: &State,
    ) -> Result<()> {
        let data = serde_json::to_string(state)?;
        catalog::storage(data.len())?;
        let updated=sqlx::query("UPDATE capsule_projects SET storage=$2,generation=generation+1 WHERE owner_id=$1 AND id=$3 AND (epoch || ':' || revision || ':' || generation)=$4").bind(self.db.owner.to_string())
            .bind(&data).bind(name).bind(expected).execute(&mut *conn).await?;
        ensure!(updated.rows_affected() == 1, Overtaken);
        Ok(())
    }
    pub async fn remove_capsule(&self, name: &str, reset: bool) -> Result<()> {
        // Web projects use revision-guarded management, never the legacy shortcuts.
        if reset {
            ensure!(
                !super::pg_store::requested(&self.snapshot(name).await?.files),
                "native store reset requires a new storage identity"
            );
        }
        let stmt = if reset {
            "UPDATE capsule_projects SET storage='{}',generation=generation+1 WHERE owner_id=$1 AND id=$2 AND has_view=0"
        } else {
            "DELETE FROM capsule_projects WHERE owner_id=$1 AND id=$2 AND has_view=0"
        };
        let mut tx = self.db.pool.begin().await?;
        let result = sqlx::query(stmt).bind(self.db.owner.to_string()).bind(name).execute(&mut *tx).await?;
        ensure!(result.rows_affected() == 1, "automation not found");
        if !reset {
            super::access::clear(&mut tx, &self.db.owner.to_string(), name).await?;
            self.db.clear_capsule_rules(&mut tx, name).await?;
        }
        tx.commit().await?;
        if !reset {
            self.db.changed("policy");
            self.db.changed("instructions");
        }
        self.changed();
        Ok(())
    }
}

#[cfg(test)]
#[tokio::test]
async fn automation_deletion_fences_old_grants_across_recreation() -> Result<()> {
    use crate::store::Store;
    use unum_proto::policy::Decision;

    let r = Resources::memory().await?;
    let other = r.test_user().await?;
    let store = Store::new(r.db.clone());
    let outsider = Store::new(other.db.clone());
    r.create_automation("demo", "first").await?;
    let mut policy = store.policy().await?;
    for key in ["capsule:read", "capsule:create", "capsule:run:demo2", "capsule__demo2__go", "capsule__*"] {
        policy.rules.insert(key.into(), Decision::Deny);
    }
    let retained = policy.rules.clone();
    for action in ["read", "edit", "delete", "run", "personal", "credential"] {
        policy.rules.insert(format!("capsule:{action}:demo"), Decision::Auto);
    }
    policy.rules.insert("capsule__demo__go".into(), Decision::Ask);
    policy.rules.insert("capsule__demo__*".into(), Decision::Deny);
    let mut profiles = store.agent_profiles().await?;
    profiles.agents[0].permissions = policy.rules.clone();
    let mut second = profiles.agents[0].clone();
    second.id = Uuid::new_v4();
    second.name = "Second".into();
    profiles.agents.push(second);
    let foreign = outsider.set_policy(policy.clone()).await?;
    let foreign_profiles = outsider.set_agent_profiles(profiles.clone()).await?;
    let policy = store.set_policy(policy).await?;
    let profiles = store.set_agent_profiles(profiles).await?;
    r.remove_capsule("demo", true).await?;
    assert_eq!(store.policy().await?, policy);
    assert_eq!(store.agent_profiles().await?, profiles);
    r.remove_capsule("demo", false).await?;
    r.create_automation("demo", "second").await?;
    let current = store.policy().await?;
    assert_eq!(current.revision, policy.revision + 1);
    assert_eq!(current.rules, retained);
    let agents = store.agent_profiles().await?;
    assert_eq!(agents.revision, profiles.revision + 1);
    assert_eq!(agents.agents.len(), 2);
    assert!(agents.agents.iter().all(|a| a.permissions == retained));
    assert!(store.set_policy(policy).await.is_err());
    assert!(store.set_agent_profiles(profiles).await.is_err());
    assert_eq!(outsider.policy().await?, foreign);
    assert_eq!(outsider.agent_profiles().await?, foreign_profiles);
    Ok(())
}

#[cfg(test)]
#[tokio::test]
async fn failed_rule_cleanup_rolls_back_automation_and_policy() -> Result<()> {
    let r = Resources::memory().await?;
    r.create_automation("demo", "first").await?;
    let store = crate::store::Store::new(r.db.clone());
    let policy = store.policy().await?;
    let mut profiles = store.agent_profiles().await?;
    profiles.revision = u64::MAX;
    sqlx::query("UPDATE settings SET value=$1 WHERE owner_id=$2 AND key='agent_profiles'")
        .bind(serde_json::to_string(&profiles)?)
        .bind(r.db.owner.to_string())
        .execute(&r.db.pool)
        .await?;
    assert!(r.remove_capsule("demo", false).await.is_err());
    assert_eq!(r.capsule_names().await?, ["demo"]);
    assert_eq!(store.policy().await?, policy);
    Ok(())
}
