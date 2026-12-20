use super::*;
use sqlx::Row;
use uuid::Uuid;

#[cfg(test)]
#[tokio::test]
async fn migrates_once_and_rejects_stale_writes() -> Result<()> {
    let db = crate::db::Db::connect("sqlite::memory:").await?;
    let r = Resources { db, store: Arc::new(object_store::memory::InMemory::new()) };
    r.store
        .put(
            &key("capsules", "old")?,
            serde_json::to_vec(&json!({"script":{"code":"return 42"},"storage":{"counter":2}}))?.into(),
        )
        .await?;
    r.import_capsules().await?;
    let old = r.snapshot("old").await?;
    assert_eq!(old.storage["counter"], 2);
    assert_eq!(old.legacy()?.code, "return 42");
    r.remove_capsule("old", true).await?;
    assert!(r.commit_storage("old", &old.generation, &old.storage).await.is_err());
    r.remove_capsule("old", false).await?;
    r.import_capsules().await?;
    assert!(r.capsule_names().await?.is_empty());
    Ok(())
}

#[cfg(test)]
#[tokio::test]
async fn files_are_live_even_when_broken() -> Result<()> {
    let db = crate::db::Db::connect("sqlite::memory:").await?;
    let r = Resources { db, store: Arc::new(object_store::memory::InMemory::new()) };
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
    let db = crate::db::Db::connect("sqlite::memory:").await?;
    let r = Resources { db, store: Arc::new(object_store::memory::InMemory::new()) };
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

type State = BTreeMap<String, Value>;
pub(super) struct Snapshot {
    pub files: BTreeMap<String, String>,
    pub storage: State,
    pub generation: String,
    pub revision: i64,
}
impl Snapshot {
    pub fn legacy(&self) -> Result<Script> {
        Ok(serde_json::from_str(self.files.get("script.json").context("missing legacy script")?)?)
    }
}
fn generation() -> String {
    Uuid::new_v4().to_string()
}
impl Resources {
    pub(super) async fn import_capsules(&self) -> Result<()> {
        for name in self.list("capsules").await? {
            if sqlx::query("SELECT name FROM capsule_imports WHERE name=$1")
                .bind(&name)
                .fetch_optional(&self.db.pool)
                .await?
                .is_some()
            {
                continue;
            }
            let bytes = self.read("capsules", &name).await?;
            let Ok(old) = serde_json::from_slice::<Capsule>(&bytes) else {
                tracing::warn!(%name,"invalid legacy capsule; retained for recovery");
                continue;
            };
            self.install_legacy(&name, &old.script, &old.storage).await?;
        }
        Ok(())
    }
    pub(super) async fn install_legacy(&self, name: &str, script: &Script, state: &State) -> Result<()> {
        key("capsules", name)?;
        let mut tx = self.db.pool.begin().await?;
        sqlx::query("INSERT INTO capsule_imports(name) VALUES($1)").bind(name).execute(&mut *tx).await?;
        let inserted = sqlx::query(
            "INSERT INTO capsules(name,generation,storage) VALUES($1,$2,$3) ON CONFLICT(name) DO NOTHING",
        )
        .bind(name)
        .bind(generation())
        .bind(serde_json::to_string(state)?)
        .execute(&mut *tx)
        .await?
        .rows_affected();
        if inserted == 1 {
            sqlx::query("INSERT INTO capsule_files(capsule,path,content) VALUES($1,'script.json',$2) ON CONFLICT(capsule,path) DO UPDATE SET content=excluded.content").bind(name).bind(serde_json::to_string(script)?).execute(&mut *tx).await?;
        }
        tx.commit().await?;
        self.db.changed("capsules");
        Ok(())
    }
    pub async fn capsule_names(&self) -> Result<Vec<String>> {
        Ok(sqlx::query_scalar("SELECT name FROM capsules ORDER BY name").fetch_all(&self.db.pool).await?)
    }
    // A single statement gives both backends a consistent snapshot, without holding
    // a database connection while waiting for approval or executing JavaScript.
    pub(super) async fn snapshot(&self, name: &str) -> Result<Snapshot> {
        let rows=sqlx::query("SELECT generation,revision,storage,NULL AS path,NULL AS content FROM capsules WHERE name=$1 UNION ALL SELECT NULL,NULL,NULL,path,content FROM capsule_files WHERE capsule=$1").bind(name).fetch_all(&self.db.pool).await?;
        let header = rows
            .iter()
            .find(|r| r.get::<Option<String>, _>("path").is_none())
            .context("capsule not found")?;
        Ok(Snapshot {
            generation: header.try_get("generation")?,
            revision: header.try_get("revision")?,
            storage: serde_json::from_str(header.try_get("storage")?)?,
            files: rows
                .iter()
                .filter_map(|r| Some((r.get::<Option<String>, _>("path")?, r.get("content"))))
                .collect(),
        })
    }
    pub async fn capsule_info(&self, name: &str) -> Result<Value> {
        let s = self.snapshot(name).await?;
        Ok(
            json!({"name":name,"revision":s.revision,"source_id":script_digest(&json!(s.files)),"script":if s.files.contains_key("capsule.json"){None}else{s.legacy().ok()},"paths":s.files.keys().collect::<Vec<_>>(),"manifest":s.files.get("capsule.json").and_then(|src|serde_json::from_str::<Value>(src).ok()),"files":s.files,"stored_keys":s.storage.len()}),
        )
    }
    pub(super) async fn commit_storage(&self, name: &str, expected: &str, state: &State) -> Result<()> {
        let data = serde_json::to_string(state)?;
        ensure!(data.len() <= 1024 * 1024, "storage too large");
        let updated =
            sqlx::query("UPDATE capsules SET storage=$1,generation=$2 WHERE name=$3 AND generation=$4")
                .bind(data)
                .bind(generation())
                .bind(name)
                .bind(expected)
                .execute(&self.db.pool)
                .await?;
        ensure!(updated.rows_affected() == 1, "capsule changed during execution");
        Ok(())
    }
    pub async fn remove_capsule(&self, name: &str, reset: bool) -> Result<()> {
        let result = if reset {
            sqlx::query("UPDATE capsules SET storage='{}',generation=$2 WHERE name=$1")
                .bind(name)
                .bind(generation())
                .execute(&self.db.pool)
                .await?
        } else {
            sqlx::query("DELETE FROM capsules WHERE name=$1").bind(name).execute(&self.db.pool).await?
        };
        ensure!(result.rows_affected() == 1, "capsule not found");
        self.db.changed("capsules");
        Ok(())
    }
}
