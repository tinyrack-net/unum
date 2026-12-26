//! Secret rows. Values are sealed as one JSON object per secret; the id and
//! kind are the associated data, so a sealed value only opens on its own row.

use std::{
    collections::BTreeMap,
    sync::{Arc, OnceLock},
    time::{SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result};
use sqlx::{
    AnyPool, Row,
    any::{AnyConnectOptions, AnyPoolOptions, AnyRow, install_default_drivers},
};
use unum_proto::vault::{SecretInfo, SecretKind};
use uuid::Uuid;
use zeroize::Zeroizing;

use crate::seal::Sealer;

const PRIMARY: Uuid = uuid::uuid!("00000000-0000-4000-8000-000000000001");
type Notify = Box<dyn Fn(Uuid) + Send + Sync>;

#[derive(Clone)]
pub struct Store {
    pub(super) owner: Uuid,
    pub(super) on_change: Arc<OnceLock<Notify>>,
    pool: AnyPool,
    sealer: Arc<Sealer>,
}

/// An opened secret. Values are wiped from memory on drop.
pub struct Opened {
    pub kind: SecretKind,
    pub origin: String,
    pub fields: BTreeMap<String, String>,
}

impl Drop for Opened {
    fn drop(&mut self) {
        for v in self.fields.values_mut() {
            zeroize::Zeroize::zeroize(v);
        }
    }
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

fn kind_str(kind: SecretKind) -> &'static str {
    match kind {
        SecretKind::Login => "login",
        SecretKind::ApiToken => "api_token",
        SecretKind::OAuth => "o_auth",
        SecretKind::BrowserState => "browser_state",
    }
}

fn kind_from(s: &str) -> Result<SecretKind> {
    serde_json::from_value(serde_json::Value::String(s.to_string())).context("unknown secret kind")
}

fn aad(owner: Uuid, id: Uuid, kind: SecretKind) -> Vec<u8> {
    // Preserve the existing authenticated data for migrated primary rows only.
    if owner != PRIMARY {
        return format!("unum-vault/v2/{owner}/{id}/{}", kind_str(kind)).into_bytes();
    }
    format!("unum-vault/v1/{id}/{}", kind_str(kind)).into_bytes()
}

fn info_from(row: &AnyRow) -> Result<SecretInfo> {
    Ok(SecretInfo {
        id: row.get::<String, _>("id").parse()?,
        kind: kind_from(&row.get::<String, _>("kind"))?,
        name: row.get("name"),
        origin: row.get("origin"),
        fields: serde_json::from_str(&row.get::<String, _>("fields"))?,
        created_at: row.get::<i64, _>("created_at") as u64,
        updated_at: row.get::<i64, _>("updated_at") as u64,
        last_used_at: row.get::<Option<i64>, _>("last_used_at").map(|v| v as u64),
    })
}

impl Store {
    pub(super) fn changed(&self) {
        if let Some(notify) = self.on_change.get() {
            notify(self.owner);
        }
    }

    pub async fn connect(url: &str, sealer: Sealer) -> Result<Self> {
        install_default_drivers();
        let sqlite = url.starts_with("sqlite:");
        let url = if sqlite && !url.contains("mode=") {
            format!("{url}{}mode=rwc", if url.contains('?') { "&" } else { "?" })
        } else {
            url.to_string()
        };
        if let Some(path) = unum_proto::sqlite::path(&url)
            && let Some(dir) = path.parent()
            && !dir.as_os_str().is_empty()
        {
            tokio::fs::create_dir_all(dir).await.ok();
        }
        let options: AnyConnectOptions = url.parse().context("invalid database URL")?;
        let pool = AnyPoolOptions::new()
            .max_connections(if sqlite { 1 } else { 5 })
            .connect_with(options)
            .await
            .context("connect vault database")?;
        let migrator = if sqlite {
            sqlx::migrate!("./migrations/sqlite")
        } else {
            sqlx::migrate!("./migrations/postgres")
        };
        migrator.run(&pool).await?;
        Ok(Self { owner: PRIMARY, pool, sealer: Arc::new(sealer), on_change: Default::default() })
    }

    pub(super) fn scoped(&self, owner: Uuid) -> Self {
        Self { owner, ..self.clone() }
    }

    pub async fn list(&self) -> Result<Vec<SecretInfo>> {
        let rows = sqlx::query(
            "SELECT id, kind, name, origin, fields, created_at, updated_at, last_used_at FROM secrets WHERE owner_id = $1 AND kind <> 'browser_state' AND draft = 0 ORDER BY name",
        )
            .bind(self.owner.to_string())
            .fetch_all(&self.pool)
            .await?;
        rows.iter().map(info_from).collect()
    }

    /// The newest secret of `kind` bound to `origin`.
    pub async fn find(&self, kind: SecretKind, origin: &str) -> Result<Option<Uuid>> {
        let row =
            sqlx::query("SELECT id FROM secrets WHERE kind = $1 AND origin = $2 AND owner_id = $3 ORDER BY updated_at DESC LIMIT 1")
                .bind(kind_str(kind))
                .bind(origin)
                .bind(self.owner.to_string())
                .fetch_optional(&self.pool)
                .await?;
        row.map(|r| r.get::<String, _>("id").parse().map_err(Into::into)).transpose()
    }

    pub async fn info(&self, id: Uuid) -> Result<Option<SecretInfo>> {
        let row = sqlx::query(
            "SELECT id, kind, name, origin, fields, created_at, updated_at, last_used_at FROM secrets WHERE id = $1 AND owner_id = $2",
        )
            .bind(id.to_string())
            .bind(self.owner.to_string())
            .fetch_optional(&self.pool)
            .await?;
        row.as_ref().map(info_from).transpose()
    }

    fn seal_fields(
        &self,
        id: Uuid,
        kind: SecretKind,
        fields: &BTreeMap<String, String>,
    ) -> Result<(String, Vec<u8>)> {
        let names: Vec<&String> = fields.keys().collect();
        let plain = Zeroizing::new(serde_json::to_vec(fields)?);
        Ok((serde_json::to_string(&names)?, self.sealer.seal(&plain, &aad(self.owner, id, kind))?))
    }

    pub async fn create(
        &self,
        kind: SecretKind,
        name: &str,
        origin: &str,
        fields: &BTreeMap<String, String>,
    ) -> Result<SecretInfo> {
        self.insert(kind, name, origin, fields, false).await
    }

    /// Stored like any other secret, but unlisted until [`Self::promote`].
    pub async fn create_draft(
        &self,
        kind: SecretKind,
        name: &str,
        origin: &str,
        fields: &BTreeMap<String, String>,
    ) -> Result<Uuid> {
        Ok(self.insert(kind, name, origin, fields, true).await?.id)
    }

    /// Turns a draft into a regular secret. False when `id` is not a draft.
    pub async fn promote(&self, id: Uuid, name: &str) -> Result<bool> {
        let n = sqlx::query(
            "UPDATE secrets SET draft = 0, name = $3 WHERE id = $1 AND owner_id = $2 AND draft <> 0",
        )
        .bind(id.to_string())
        .bind(self.owner.to_string())
        .bind(name)
        .execute(&self.pool)
        .await?
        .rows_affected();
        if n > 0 {
            self.changed();
        }
        Ok(n > 0)
    }

    /// Deletes `id` only while it is still a draft.
    pub async fn discard_draft(&self, id: Uuid) -> Result<bool> {
        let mut tx = self.pool.begin().await?;
        let n = sqlx::query("DELETE FROM secrets WHERE id = $1 AND owner_id = $2 AND draft <> 0")
            .bind(id.to_string())
            .bind(self.owner.to_string())
            .execute(&mut *tx)
            .await?
            .rows_affected();
        if n > 0 {
            sqlx::query("DELETE FROM secret_uses WHERE secret_id = $1 AND owner_id = $2")
                .bind(id.to_string())
                .bind(self.owner.to_string())
                .execute(&mut *tx)
                .await?;
        }
        tx.commit().await?;
        Ok(n > 0)
    }

    /// Drafts of every owner.
    pub async fn drafts(&self) -> Result<Vec<(Uuid, Uuid)>> {
        sqlx::query("SELECT owner_id, id FROM secrets WHERE draft <> 0")
            .fetch_all(&self.pool)
            .await?
            .iter()
            .map(|r| Ok((r.get::<String, _>("owner_id").parse()?, r.get::<String, _>("id").parse()?)))
            .collect()
    }

    async fn insert(
        &self,
        kind: SecretKind,
        name: &str,
        origin: &str,
        fields: &BTreeMap<String, String>,
        draft: bool,
    ) -> Result<SecretInfo> {
        let id = Uuid::new_v4();
        let (names, sealed) = self.seal_fields(id, kind, fields)?;
        let now = now() as i64;
        sqlx::query(
            "INSERT INTO secrets (id, kind, name, origin, fields, sealed, created_at, updated_at, owner_id, draft) \
             VALUES ($1, $2, $3, $4, $5, $6, $7, $7, $8, $9)",
        )
        .bind(id.to_string())
        .bind(kind_str(kind))
        .bind(name)
        .bind(origin)
        .bind(names)
        .bind(sealed)
        .bind(now)
        .bind(self.owner.to_string())
        .bind(i64::from(draft))
        .execute(&self.pool)
        .await?;
        if kind != SecretKind::BrowserState && !draft {
            self.changed();
        }
        Ok(self.info(id).await?.expect("just inserted"))
    }

    pub async fn replace(
        &self,
        id: Uuid,
        kind: SecretKind,
        name: &str,
        origin: &str,
        fields: &BTreeMap<String, String>,
    ) -> Result<Option<SecretInfo>> {
        let (names, sealed) = self.seal_fields(id, kind, fields)?;
        let n = sqlx::query(
            "UPDATE secrets SET kind = $2, name = $3, origin = $4, fields = $5, sealed = $6, updated_at = $7 \
             WHERE id = $1 AND owner_id = $8 AND kind <> 'browser_state'",
        )
        .bind(id.to_string())
        .bind(kind_str(kind))
        .bind(name)
        .bind(origin)
        .bind(names)
        .bind(sealed)
        .bind(now() as i64)
        .bind(self.owner.to_string())
        .execute(&self.pool)
        .await?
        .rows_affected();
        if n == 0 {
            Ok(None)
        } else {
            self.changed();
            self.info(id).await
        }
    }

    /// Re-seals new values (e.g. refreshed tokens) without touching metadata.
    pub async fn update_fields(
        &self,
        id: Uuid,
        kind: SecretKind,
        fields: &BTreeMap<String, String>,
    ) -> Result<()> {
        let mut conn = self.pool.acquire().await?;
        self.write_fields(&mut conn, id, kind, fields).await
    }

    async fn write_fields(
        &self,
        conn: &mut sqlx::AnyConnection,
        id: Uuid,
        kind: SecretKind,
        fields: &BTreeMap<String, String>,
    ) -> Result<()> {
        let (names, sealed) = self.seal_fields(id, kind, fields)?;
        let result = sqlx::query("UPDATE secrets SET fields = $2, sealed = $3, updated_at = $4 WHERE id = $1 AND owner_id = $5 AND kind = $6")
            .bind(id.to_string())
            .bind(names)
            .bind(sealed)
            .bind(now() as i64)
            .bind(self.owner.to_string())
            .bind(kind_str(kind))
            .execute(conn)
            .await?;
        anyhow::ensure!(result.rows_affected() == 1, "secret not found");
        Ok(())
    }

    // The namespace is metadata, not part of the sealed row's AAD. Move it
    // and the encrypted index together, never opening individual site data.
    pub(super) async fn rename_profile(
        &self,
        index: Uuid,
        fields: &BTreeMap<String, String>,
        old: &str,
        new: &str,
    ) -> Result<()> {
        let mut tx = self.pool.begin().await?;
        let owner = self.owner.to_string();
        let target = format!("profile:{new}:");
        let collision = sqlx::query("SELECT id FROM secrets WHERE owner_id = $1 AND kind = 'browser_state' AND substr(origin, 1, length($2)) = $2 LIMIT 1")
            .bind(&owner).bind(&target).fetch_optional(&mut *tx).await?;
        anyhow::ensure!(collision.is_none(), "destination contains site data");
        sqlx::query("UPDATE secrets SET origin = $3 || substr(origin, length($2) + 1) WHERE owner_id = $1 AND kind = 'browser_state' AND substr(origin, 1, length($2)) = $2")
            .bind(owner).bind(format!("profile:{old}:")).bind(target).execute(&mut *tx).await?;
        self.write_fields(&mut tx, index, SecretKind::BrowserState, fields).await?;
        tx.commit().await?;
        Ok(())
    }

    pub(super) async fn purge_profile(
        &self,
        name: &str,
        index: Option<(Uuid, BTreeMap<String, String>)>,
    ) -> Result<()> {
        // Default still uses legacy site origins. Never match the profile index or another namespace.
        let prefix = if name == "default" { "https://".to_owned() } else { format!("profile:{name}:") };
        let mut tx = self.pool.begin().await?;
        sqlx::query("DELETE FROM secrets WHERE owner_id = $1 AND kind = 'browser_state' AND substr(origin, 1, length($2)) = $2")
            .bind(self.owner.to_string()).bind(prefix).execute(&mut *tx).await?;
        if let Some((id, fields)) = index {
            self.write_fields(&mut tx, id, SecretKind::BrowserState, &fields).await?;
        }
        tx.commit().await?;
        Ok(())
    }
    pub(super) async fn reset_browser(&self) -> Result<()> {
        let mut tx = self.pool.begin().await?;
        sqlx::query("DELETE FROM secret_uses WHERE owner_id = $1 AND secret_id IN (SELECT id FROM secrets WHERE owner_id = $1 AND kind = 'browser_state')")
            .bind(self.owner.to_string()).execute(&mut *tx).await?;
        sqlx::query("DELETE FROM secrets WHERE owner_id = $1 AND kind = 'browser_state' AND origin <> 'browser:profiles'")
            .bind(self.owner.to_string())
            .execute(&mut *tx)
            .await?;
        tx.commit().await?;
        Ok(())
    }

    pub async fn delete(&self, id: Uuid) -> Result<bool> {
        let mut tx = self.pool.begin().await?;
        let n = sqlx::query("DELETE FROM secrets WHERE id = $1 AND owner_id = $2")
            .bind(id.to_string())
            .bind(self.owner.to_string())
            .execute(&mut *tx)
            .await?
            .rows_affected();
        sqlx::query("DELETE FROM secret_uses WHERE secret_id = $1 AND owner_id = $2")
            .bind(id.to_string())
            .bind(self.owner.to_string())
            .execute(&mut *tx)
            .await?;
        tx.commit().await?;
        if n > 0 {
            self.changed();
        }
        Ok(n > 0)
    }

    /// Opens a secret for use inside the vault. Never returned over the API.
    pub async fn open(&self, id: Uuid) -> Result<Option<Opened>> {
        let Some(row) =
            sqlx::query("SELECT kind, origin, sealed FROM secrets WHERE id = $1 AND owner_id = $2")
                .bind(id.to_string())
                .bind(self.owner.to_string())
                .fetch_optional(&self.pool)
                .await?
        else {
            return Ok(None);
        };
        let kind = kind_from(&row.get::<String, _>("kind"))?;
        let plain = self.sealer.open(&row.get::<Vec<u8>, _>("sealed"), &aad(self.owner, id, kind))?;
        Ok(Some(Opened { kind, origin: row.get("origin"), fields: serde_json::from_slice(&plain)? }))
    }

    pub async fn record_use(&self, id: Uuid, purpose: &str, target: &str) -> Result<()> {
        let now = now() as i64;
        let mut tx = self.pool.begin().await?;
        let result = sqlx::query("UPDATE secrets SET last_used_at = $2 WHERE id = $1 AND owner_id = $3")
            .bind(id.to_string())
            .bind(now)
            .bind(self.owner.to_string())
            .execute(&mut *tx)
            .await?;
        anyhow::ensure!(result.rows_affected() == 1, "secret not found");
        sqlx::query(
            "INSERT INTO secret_uses (secret_id, purpose, target, at, owner_id) VALUES ($1, $2, $3, $4, $5)",
        )
        .bind(id.to_string())
        .bind(purpose)
        .bind(target)
        .bind(now)
        .bind(self.owner.to_string())
        .execute(&mut *tx)
        .await?;
        tx.commit().await?;
        Ok(())
    }
}

#[tokio::test]
async fn notify_only_committed_secret_changes() -> Result<()> {
    let store = Store::connect("sqlite::memory:", Sealer::new([1; 32])).await?;
    let (tx, mut events) = tokio::sync::mpsc::unbounded_channel();
    assert!(store.on_change.set(Box::new(move |owner| tx.send(owner).unwrap())).is_ok());
    let fields = BTreeMap::new();
    let info = store.create(SecretKind::ApiToken, "test", "https://example.org", &fields).await?;
    assert_eq!(events.try_recv()?, PRIMARY);
    store.info(info.id).await?;
    store.list().await?;
    store.record_use(info.id, "test", "https://example.org").await?;
    assert!(events.is_empty());
    store.replace(info.id, info.kind, "new", &info.origin, &fields).await?;
    assert_eq!(events.try_recv()?, PRIMARY);
    assert!(store.delete(info.id).await?);
    assert_eq!(events.try_recv()?, PRIMARY);
    assert!(!store.delete(info.id).await?);
    assert!(events.is_empty());
    Ok(())
}

#[tokio::test]
async fn drafts_are_unlisted_and_only_drafts_can_be_discarded() -> Result<()> {
    exercise_drafts("sqlite::memory:").await
}

#[tokio::test]
#[ignore = "requires an empty disposable UNUM_TEST_POSTGRES_URL"]
async fn drafts_postgres() -> Result<()> {
    exercise_drafts(&std::env::var("UNUM_TEST_POSTGRES_URL")?).await
}

#[cfg(test)]
async fn exercise_drafts(url: &str) -> Result<()> {
    let store = Store::connect(url, Sealer::new([1; 32])).await?;
    let (tx, mut events) = tokio::sync::mpsc::unbounded_channel();
    assert!(store.on_change.set(Box::new(move |owner| tx.send(owner).unwrap())).is_ok());
    let member = store.scoped(Uuid::new_v4());
    let fields = BTreeMap::from([("token".to_owned(), "fixture".to_owned())]);
    let origin = "https://example.org";
    let saved = store.create(SecretKind::ApiToken, "saved", origin, &fields).await?.id;
    assert_eq!(events.try_recv()?, PRIMARY);
    let draft = store.create_draft(SecretKind::ApiToken, "draft", origin, &fields).await?;
    let other = member.create_draft(SecretKind::ApiToken, "draft", origin, &fields).await?;
    assert!(events.is_empty());
    assert_eq!(store.list().await?.iter().map(|s| s.id).collect::<Vec<_>>(), [saved]);
    assert_eq!(store.open(draft).await?.unwrap().fields, fields);
    let mut all = store.drafts().await?;
    all.sort();
    let mut expected = vec![(PRIMARY, draft), (member.owner, other)];
    expected.sort();
    assert_eq!(all, expected);
    assert!(!store.discard_draft(saved).await? && !store.discard_draft(other).await?);
    assert!(!store.promote(other, "x").await? && !store.promote(saved, "x").await?);
    assert!(store.promote(draft, "named").await?);
    assert_eq!(events.try_recv()?, PRIMARY);
    assert_eq!(store.info(draft).await?.unwrap().name, "named");
    assert_eq!(store.open(draft).await?.unwrap().fields, fields);
    assert!(!store.discard_draft(draft).await?);
    assert!(member.discard_draft(other).await?);
    assert!(store.drafts().await?.is_empty() && events.is_empty());
    Ok(())
}

#[cfg(test)]
mod accounts {
    use super::*;
    use crate::Vault;
    use unum_proto::browser::{BrowserState, FillRequest, SiteState};

    #[tokio::test]
    async fn scoped_sqlite() -> Result<()> {
        exercise(None).await
    }

    #[tokio::test]
    #[ignore = "requires an empty disposable UNUM_TEST_POSTGRES_URL"]
    async fn scoped_postgres() -> Result<()> {
        exercise(Some(std::env::var("UNUM_TEST_POSTGRES_URL")?)).await
    }

    async fn exercise(postgres: Option<String>) -> Result<()> {
        let dir = std::env::temp_dir().join(Uuid::new_v4().to_string());
        let key = dir.join("master.key");
        let sealer = Sealer::from_key_file(&key, true)?;
        let url =
            postgres.clone().unwrap_or_else(|| unum_proto::sqlite::url(&dir.join("vault.db")) + "?mode=rwc");
        install_default_drivers();
        let pool = AnyPool::connect(&url).await?;
        let migrator = if postgres.is_some() {
            sqlx::migrate!("./migrations/postgres")
        } else {
            sqlx::migrate!("./migrations/sqlite")
        };
        migrator.run_to(1, &pool).await?;
        let id = Uuid::new_v4();
        let origin = "https://example.org";
        let sealed =
            sealer.seal(br#"{"username":"original"}"#, format!("unum-vault/v1/{id}/login").as_bytes())?;
        sqlx::query("INSERT INTO secrets (id, kind, name, origin, fields, sealed, created_at, updated_at) VALUES ($1,'login','old',$2,'[\"username\"]',$3,1,1)")
            .bind(id.to_string()).bind(origin).bind(sealed).execute(&pool).await?;
        sqlx::query("INSERT INTO secret_uses (secret_id,purpose,target,at) VALUES ($1,'test',$2,1)")
            .bind(id.to_string())
            .bind(origin)
            .execute(&pool)
            .await?;
        pool.close().await;

        let (vault, browser) = Vault::open(dir.clone(), postgres, None).await?;
        let owner = Uuid::new_v4();
        let member = vault.scoped(owner);
        let other = browser.scoped(owner);
        let (tx, mut events) = tokio::sync::mpsc::unbounded_channel();
        vault.on_owner_change(move |owner| tx.send(owner).unwrap());
        let db = &member.0.store;
        assert_eq!(vault.list().await?[0].id, id);
        assert!(member.list().await?.is_empty());
        assert!(member.info(id).await.is_err());
        let fill = FillRequest { secret: id, origin: origin.into() };
        assert!(other.fill(fill.clone()).await.is_err());
        assert!(db.record_use(id, "test", origin).await.is_err());
        assert!(db.update_fields(id, SecretKind::Login, &BTreeMap::new()).await.is_err());
        assert!(db.replace(id, SecretKind::OAuth, "x", origin, &BTreeMap::new()).await?.is_none());
        assert!(!db.delete(id).await?);
        assert!(vault.info(id).await?.last_used_at.is_none());
        let owners: Vec<String> = sqlx::query_scalar("SELECT owner_id FROM secret_uses WHERE secret_id = $1")
            .bind(id.to_string())
            .fetch_all(&db.pool)
            .await?;
        assert_eq!(owners, [PRIMARY.to_string()]);
        assert_eq!(browser.fill(fill).await?.username.as_deref(), Some("original"));
        assert!(events.is_empty());
        let info = db.create(SecretKind::OAuth, "member", origin, &BTreeMap::new()).await?;
        assert_eq!(events.try_recv()?, owner);
        assert!(vault.0.store.open(info.id).await?.is_none());
        assert_eq!(vault.scoped(owner).list().await?[0].id, info.id);
        assert_eq!(member.scoped(PRIMARY).list().await?[0].id, id);
        db.record_use(info.id, "oauth", origin).await?;
        assert!(member.info(info.id).await?.last_used_at.is_some());
        let recorded: String = sqlx::query_scalar("SELECT owner_id FROM secret_uses WHERE secret_id = $1")
            .bind(info.id.to_string())
            .fetch_one(&db.pool)
            .await?;
        assert_eq!(recorded, owner.to_string());

        let site = "example.org";
        let state = |n| SiteState {
            site: site.into(),
            state: BrowserState { cookies: vec![serde_json::json!(n)], ..Default::default() },
        };
        browser.put_state(state(1)).await?;
        assert!(other.get_state(site).await?.cookies.is_empty());
        other.put_state(state(2)).await?;
        other.put_state(state(3)).await?;
        assert_eq!(other.get_state(site).await?.cookies, state(3).state.cookies);
        assert_eq!(browser.get_state(site).await?.cookies, state(1).state.cookies);
        // No index exists yet: default must clear only this owner's legacy site data.
        other.reset_profile("default", true).await?;
        assert!(other.get_state(site).await?.cookies.is_empty());
        assert_eq!(browser.get_state(site).await?.cookies, state(1).state.cookies);
        other.put_state(state(3)).await?;
        let mut map = browser.profiles().await?;
        for name in ["default", "a_b", "aXb", "a_b2"] {
            map.insert(name.into(), vec![id]);
            browser.profile(name).put_state(state(1)).await?;
        }
        browser.save_profiles(&map).await?;
        assert!(browser.reset_profile("missing", true).await.is_err());
        browser.reset_profile("a_b", false).await?;
        assert!(browser.profile("a_b").get_state(site).await?.cookies.is_empty());
        assert_eq!(browser.profiles().await?, map);
        assert_eq!(browser.get_state(site).await?.cookies, state(1).state.cookies);
        browser.profile("a_b").put_state(state(2)).await?;
        browser.reset_profile("default", true).await?;
        assert!(browser.get_state(site).await?.cookies.is_empty());
        assert_eq!(other.get_state(site).await?.cookies, state(3).state.cookies);
        assert_eq!(browser.profile("a_b").get_state(site).await?.cookies, state(2).state.cookies);
        browser.reset_profile("a_b", true).await?;
        assert!(browser.profile("a_b").get_state(site).await?.cookies.is_empty());
        for name in ["aXb", "a_b2"] {
            assert_eq!(browser.profile(name).get_state(site).await?.cookies, state(1).state.cookies);
        }
        map.get_mut("default").unwrap().clear();
        map.get_mut("a_b").unwrap().clear();
        assert_eq!(browser.profiles().await?, map);
        assert_eq!(vault.info(id).await?.id, id);
        browser.put_state(state(1)).await?;
        other.reset().await?;
        assert!(other.get_state(site).await?.cookies.is_empty());
        assert_eq!(browser.get_state(site).await?.cookies, state(1).state.cookies);
        assert!(events.is_empty());
        vault.delete(id).await?;
        assert_eq!(events.try_recv()?, PRIMARY);
        db.pool.close().await;
        std::fs::remove_dir_all(dir)?;
        Ok(())
    }
}
