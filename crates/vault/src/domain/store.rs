//! Secret rows. Values are sealed as one JSON object per secret; the id and
//! kind are the associated data, so a sealed value only opens on its own row.

use std::{
    collections::BTreeMap,
    sync::{Arc, OnceLock},
    time::{SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result};
use sqlx::{
    PgPool, Row,
    postgres::{PgConnectOptions, PgPoolOptions, PgRow},
};
use unum_proto::vault::{SecretInfo, SecretKind};
use uuid::Uuid;
use zeroize::Zeroizing;

use super::seal::Sealer;

const PRIMARY: Uuid = uuid::uuid!("00000000-0000-4000-8000-000000000001");
const CONNECT_AAD: &[u8] = b"unum-vault/system/connect/identity-and-delivery/v1";
const KEY_CHECK_AAD: &[u8] = b"unum-vault/system/master-key-check/v1";
type Notify = Box<dyn Fn(Uuid) + Send + Sync>;

#[derive(Clone)]
pub struct Store {
    pub(crate) owner: Uuid,
    pub(crate) on_change: Arc<OnceLock<Notify>>,
    pub(crate) pool: PgPool,
    sealer: Arc<Sealer>,
    system_access: bool,
}

/// An opened secret. Values are wiped from memory on drop.
pub struct Opened {
    pub kind: SecretKind,
    /// Internal protocol registration, never an editable suggestion.
    pub registration: String,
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
    // The primary account uses v1 AAD; all other owners are bound explicitly.
    if owner != PRIMARY {
        return format!("unum-vault/v2/{owner}/{id}/{}", kind_str(kind)).into_bytes();
    }
    format!("unum-vault/v1/{id}/{}", kind_str(kind)).into_bytes()
}

fn info_from(row: &PgRow) -> Result<SecretInfo> {
    Ok(SecretInfo {
        id: row.get::<String, _>("id").parse()?,
        kind: kind_from(&row.get::<String, _>("kind"))?,
        name: row.get("name"),
        origins: Vec::new(),
        fields: serde_json::from_str(&row.get::<String, _>("fields"))?,
        created_at: row.get::<i64, _>("created_at") as u64,
        updated_at: row.get::<i64, _>("updated_at") as u64,
        last_used_at: row.get::<Option<i64>, _>("last_used_at").map(|v| v as u64),
    })
}

// A single statement reads metadata and suggestions from the same snapshot.
const METADATA: &str = "SELECT s.id, s.kind, s.name, s.fields, s.created_at,
    s.updated_at, s.last_used_at, o.origin AS suggestion FROM secrets s
    LEFT JOIN secret_origins o ON o.secret_id = s.id WHERE s.owner_id = $1
    AND (CAST($2 AS TEXT) IS NULL OR s.id = $2)
    AND (CAST($3 AS BIGINT) = 0 OR (s.kind <> 'browser_state' AND s.draft = 0))
    ORDER BY s.name, s.id, o.ordinal";

fn metadata(rows: Vec<PgRow>) -> Result<Vec<SecretInfo>> {
    let mut infos: Vec<SecretInfo> = Vec::new();
    for row in rows {
        let id: Uuid = row.try_get::<String, _>("id")?.parse()?;
        if infos.last().is_none_or(|info| info.id != id) {
            infos.push(info_from(&row)?);
        }
        if let Some(origin) = row.try_get::<Option<String>, _>("suggestion")? {
            infos.last_mut().unwrap().origins.push(origin);
        }
    }
    Ok(infos)
}

async fn register(conn: &mut sqlx::PgConnection, id: Uuid, key: &str) -> Result<()> {
    sqlx::query("INSERT INTO connector_registrations(secret_id,registration) VALUES ($1,$2) ON CONFLICT(secret_id) DO UPDATE SET registration=excluded.registration").bind(id.to_string()).bind(key).execute(conn).await?;
    Ok(())
}

async fn write_origins(conn: &mut sqlx::PgConnection, id: Uuid, origins: &[String]) -> Result<()> {
    sqlx::query("DELETE FROM secret_origins WHERE secret_id = $1")
        .bind(id.to_string())
        .execute(&mut *conn)
        .await?;
    for (ordinal, origin) in origins.iter().enumerate() {
        sqlx::query("INSERT INTO secret_origins (secret_id, ordinal, origin) VALUES ($1, $2, $3)")
            .bind(id.to_string())
            .bind(ordinal as i64)
            .bind(origin)
            .execute(&mut *conn)
            .await?;
    }
    Ok(())
}

async fn migrated_pool(url: &str) -> Result<PgPool> {
    let options: PgConnectOptions = url.parse().context("invalid database URL")?;
    let pool = PgPoolOptions::new()
        .max_connections(5)
        .after_connect(|conn, _| {
            Box::pin(async move {
                sqlx::query("SET search_path TO unum_vault").execute(conn).await?;
                Ok(())
            })
        })
        .connect_with(options.application_name("unum-vault"))
        .await
        .context("connect vault database")?;
    let mut conn = pool.acquire().await?;
    let mut migrator = sqlx::migrate!("./migrations");
    migrator.dangerous_set_table_name("unum_vault._sqlx_migrations");
    // Even IF NOT EXISTS requires database CREATE. Skip DDL for provisioned schemas;
    // otherwise SQLx creates the schema under its database-wide migration lock.
    if !sqlx::query_scalar::<_, bool>("SELECT to_regnamespace('unum_vault') IS NOT NULL")
        .fetch_one(&mut *conn)
        .await?
    {
        migrator.create_schema("unum_vault");
    }
    migrator.run_direct(None, &mut *conn, false).await.context("migrate unum_vault schema")?;
    Ok(pool)
}

async fn bind_master_key(pool: &PgPool, load: impl FnOnce(bool) -> Result<Sealer>) -> Result<Sealer> {
    use futures::TryStreamExt;
    let mut tx = pool.begin().await?;
    // Serialize first opens even before there is a row to lock. A second process
    // must see the first binding before it can decide to create a local file.
    sqlx::query("LOCK TABLE vault_master_key_check IN EXCLUSIVE MODE").execute(&mut *tx).await?;
    let check: Option<Vec<u8>> = sqlx::query_scalar("SELECT sealed FROM vault_master_key_check WHERE slot=1")
        .fetch_optional(&mut *tx)
        .await?;
    let connect: Option<Vec<u8>> = sqlx::query_scalar("SELECT sealed FROM vault_connect_keys WHERE slot=1")
        .fetch_optional(&mut *tx)
        .await?;
    let pristine = check.is_none()
        && connect.is_none()
        && !sqlx::query_scalar::<_, bool>("SELECT EXISTS (SELECT FROM secrets)").fetch_one(&mut *tx).await?;
    let sealer = load(pristine)?;
    if let Some(blob) = connect {
        sealer.open(&blob, CONNECT_AAD)?;
    }
    if let Some(blob) = check {
        sealer.open(&blob, KEY_CHECK_AAD)?;
    } else {
        if !pristine {
            // Verify all owners, hidden browser state and drafts
            // before pinning the key. Never deserialize or retain plaintext here.
            let mut rows = sqlx::query("SELECT owner_id, id, kind, sealed FROM secrets").fetch(&mut *tx);
            while let Some(row) = rows.try_next().await? {
                let owner = row.try_get::<&str, _>("owner_id")?.parse()?;
                let id = row.try_get::<&str, _>("id")?.parse()?;
                let kind = kind_from(row.try_get("kind")?)?;
                sealer.open(row.try_get("sealed")?, &aad(owner, id, kind))?;
            }
        }
        sqlx::query("INSERT INTO vault_master_key_check(slot, sealed) VALUES (1, $1)")
            .bind(sealer.seal(b"", KEY_CHECK_AAD)?)
            .execute(&mut *tx)
            .await?;
    }
    tx.commit().await?;
    Ok(sealer)
}

impl Store {
    pub(crate) fn changed(&self) {
        if let Some(notify) = self.on_change.get() {
            notify(self.owner);
        }
    }

    #[cfg(test)]
    pub async fn connect(url: &str, sealer: Sealer) -> Result<Self> {
        Self::open_with_key(url, |_| Ok(sealer)).await
    }

    pub(crate) async fn open_with_key(url: &str, load: impl FnOnce(bool) -> Result<Sealer>) -> Result<Self> {
        anyhow::ensure!(
            url.starts_with("postgres://") || url.starts_with("postgresql://"),
            "Vault requires PostgreSQL"
        );
        let pool = migrated_pool(url).await?;
        let sealer = bind_master_key(&pool, load)
            .await
            .context("verify Vault master key; restore the original key and matching database")?;
        Ok(Self {
            owner: PRIMARY,
            pool,
            system_access: true,
            sealer: Arc::new(sealer),
            on_change: Default::default(),
        })
    }

    pub(crate) fn scoped(&self, owner: Uuid) -> Self {
        Self { owner, system_access: false, ..self.clone() }
    }

    pub(crate) async fn with_connect_keys<T>(
        &self,
        allow_create: bool,
        initialize: impl FnOnce(&[u8; 32], &[u8; 32]) -> Result<T>,
    ) -> Result<T> {
        use rand::{RngCore, rngs::OsRng};
        anyhow::ensure!(self.system_access, "installation Vault required");
        let load = || sqlx::query_scalar::<_, Vec<u8>>("SELECT sealed FROM vault_connect_keys WHERE slot=1");
        let sealed = match load().fetch_optional(&self.pool).await? {
            Some(sealed) => sealed,
            None if allow_create => {
                let mut pair = Zeroizing::new([0u8; 64]);
                OsRng.try_fill_bytes(&mut pair[..])?;
                let sealed = self.sealer.seal(&pair[..], CONNECT_AAD)?;
                // A concurrent first use may win. Never overwrite or use an uncommitted pair.
                sqlx::query(
                    "INSERT INTO vault_connect_keys(slot,sealed) VALUES (1,$1) ON CONFLICT(slot) DO NOTHING",
                )
                .bind(sealed)
                .execute(&self.pool)
                .await?;
                load().fetch_one(&self.pool).await?
            }
            None => anyhow::bail!("restore original Connect protection keys"),
        };
        let pair = self.sealer.open(&sealed, CONNECT_AAD)?;
        anyhow::ensure!(pair.len() == 64, "invalid Connect protection keys");
        let identity: &[u8; 32] = pair[..32].try_into()?;
        let delivery: &[u8; 32] = pair[32..].try_into()?;
        anyhow::ensure!(
            identity != delivery && *identity != [0; 32] && *delivery != [0; 32],
            "invalid Connect protection keys"
        );
        initialize(identity, delivery)
    }

    pub async fn list(&self) -> Result<Vec<SecretInfo>> {
        metadata(
            sqlx::query(METADATA)
                .bind(self.owner.to_string())
                .bind(None::<String>)
                .bind(1_i64)
                .fetch_all(&self.pool)
                .await?,
        )
    }

    /// Read only the owner's protocol key, without loading sealed values or suggestions.
    pub async fn registration(&self, id: Uuid) -> Result<Option<String>> {
        Ok(sqlx::query_scalar(
            "SELECT registration FROM secrets JOIN connector_registrations ON secret_id=id WHERE id=$1 AND owner_id=$2",
        )
        .bind(id.to_string())
        .bind(self.owner.to_string())
        .fetch_optional(&self.pool)
        .await?)
    }

    /// The newest secret of `kind` bound to `registration`.
    pub async fn find(&self, kind: SecretKind, registration: &str) -> Result<Option<Uuid>> {
        let row =
            sqlx::query("SELECT id FROM secrets JOIN connector_registrations ON secret_id=id WHERE kind = $1 AND registration = $2 AND owner_id = $3 ORDER BY updated_at DESC LIMIT 1")
                .bind(kind_str(kind))
                .bind(registration)
                .bind(self.owner.to_string())
                .fetch_optional(&self.pool)
                .await?;
        row.map(|r| r.get::<String, _>("id").parse().map_err(Into::into)).transpose()
    }

    pub async fn info(&self, id: Uuid) -> Result<Option<SecretInfo>> {
        self.read_info(&mut *self.pool.acquire().await?, id, false).await
    }

    async fn read_info(
        &self,
        conn: &mut sqlx::PgConnection,
        id: Uuid,
        listed: bool,
    ) -> Result<Option<SecretInfo>> {
        let rows = sqlx::query(METADATA)
            .bind(self.owner.to_string())
            .bind(id.to_string())
            .bind(i64::from(listed))
            .fetch_all(conn)
            .await?;
        Ok(metadata(rows)?.pop())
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
        registration: Option<&str>,
        origins: &[String],
        fields: &BTreeMap<String, String>,
    ) -> Result<SecretInfo> {
        self.insert(kind, name, registration, origins, fields, false).await
    }

    /// Stored like any other secret, but unlisted until [`Self::promote`].
    pub async fn create_draft(
        &self,
        kind: SecretKind,
        name: &str,
        registration: Option<&str>,
        origins: &[String],
        fields: &BTreeMap<String, String>,
    ) -> Result<Uuid> {
        Ok(self.insert(kind, name, registration, origins, fields, true).await?.id)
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
        registration: Option<&str>,
        origins: &[String],
        fields: &BTreeMap<String, String>,
        draft: bool,
    ) -> Result<SecretInfo> {
        let id = Uuid::new_v4();
        let mut tx = self.pool.begin().await?;
        let (names, sealed) = self.seal_fields(id, kind, fields)?;
        let now = now() as i64;
        sqlx::query(
            "INSERT INTO secrets (id, kind, name, fields, sealed, created_at, updated_at, owner_id, draft) \
             VALUES ($1, $2, $3, $4, $5, $6, $6, $7, $8)",
        )
        .bind(id.to_string())
        .bind(kind_str(kind))
        .bind(name)
        .bind(names)
        .bind(sealed)
        .bind(now)
        .bind(self.owner.to_string())
        .bind(i64::from(draft))
        .execute(&mut *tx)
        .await?;
        if let Some(key) = registration {
            register(&mut tx, id, key).await?;
        }
        write_origins(&mut tx, id, origins).await?;
        let info = self.read_info(&mut tx, id, false).await?.context("missing inserted secret")?;
        tx.commit().await?;
        if kind != SecretKind::BrowserState && !draft {
            self.changed();
        }
        Ok(info)
    }

    pub async fn listed(&self, id: Uuid) -> Result<Option<SecretInfo>> {
        self.read_info(&mut *self.pool.acquire().await?, id, true).await
    }

    async fn finish_edit(
        &self,
        mut tx: sqlx::Transaction<'_, sqlx::Postgres>,
        id: Uuid,
        changed: u64,
        origins: Option<&[String]>,
    ) -> Result<Option<SecretInfo>> {
        if changed == 0 {
            return Ok(None);
        }
        if let Some(origins) = origins {
            write_origins(&mut tx, id, origins).await?;
        }
        let info = self.read_info(&mut tx, id, false).await?;
        tx.commit().await?;
        self.changed();
        Ok(info)
    }

    #[cfg(test)]
    async fn update_origins(
        &self,
        id: Uuid,
        origins: &[String],
        expected: Option<u64>,
    ) -> Result<Option<SecretInfo>> {
        self.update_metadata(id, origins, expected, None).await
    }

    pub async fn update_metadata(
        &self,
        id: Uuid,
        origins: &[String],
        expected: Option<u64>,
        name: Option<&str>,
    ) -> Result<Option<SecretInfo>> {
        let mut tx = self.pool.begin().await?;
        let n = sqlx::query(
            "UPDATE secrets SET name=COALESCE($5,name), updated_at = CASE WHEN updated_at >= $3 THEN updated_at + 1 ELSE $3 END
            WHERE id = $1 AND owner_id = $2 AND draft = 0 AND kind <> 'browser_state'
            AND updated_at = COALESCE($4, updated_at)",
        )
        .bind(id.to_string())
        .bind(self.owner.to_string())
        .bind(now() as i64)
        .bind(expected.map(|v| v as i64))
        .bind(name)
        .execute(&mut *tx)
        .await?
        .rows_affected();
        self.finish_edit(tx, id, n, Some(origins)).await
    }

    /// Never open or re-seal a credential to change its display name.
    pub async fn rename(&self, id: Uuid, name: &str) -> Result<Option<SecretInfo>> {
        let mut tx = self.pool.begin().await?;
        let n = sqlx::query(
            "UPDATE secrets SET name = $3, updated_at = CASE WHEN updated_at >= $4 THEN updated_at + 1 ELSE $4 END
             WHERE id = $1 AND owner_id = $2 AND draft = 0 AND kind <> 'browser_state'",
        ).bind(id.to_string()).bind(self.owner.to_string()).bind(name).bind(now() as i64).execute(&mut *tx).await?.rows_affected();
        self.finish_edit(tx, id, n, None).await
    }

    /// Without a new registration, only same-kind edits retain the old protocol key.
    pub async fn replace(
        &self,
        id: Uuid,
        kind: SecretKind,
        name: &str,
        registration: Option<&str>,
        origins: &[String],
        fields: &BTreeMap<String, String>,
    ) -> Result<Option<SecretInfo>> {
        let (names, sealed) = self.seal_fields(id, kind, fields)?;
        let mut tx = self.pool.begin().await?;
        // Changing kind invalidates any prior connector registration. Both
        // changes roll back together if the replacement cannot be committed.
        sqlx::query("DELETE FROM connector_registrations WHERE secret_id=$1 AND EXISTS (SELECT 1 FROM secrets WHERE id=$1 AND owner_id=$2 AND kind<>$3 AND kind<>'browser_state')").bind(id.to_string()).bind(self.owner.to_string()).bind(kind_str(kind)).execute(&mut *tx).await?;
        let n=sqlx::query("UPDATE secrets SET kind=$2,name=$3,fields=$4,sealed=$5,updated_at=CASE WHEN updated_at >= $6 THEN updated_at+1 ELSE $6 END WHERE id=$1 AND owner_id=$7 AND kind<>'browser_state'")
        .bind(id.to_string()).bind(kind_str(kind)).bind(name).bind(names).bind(sealed).bind(now() as i64).bind(self.owner.to_string()).execute(&mut *tx).await?.rows_affected();
        if n == 1
            && let Some(key) = registration
        {
            register(&mut tx, id, key).await?;
        }
        self.finish_edit(tx, id, n, Some(origins)).await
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

    pub(crate) async fn write_fields(
        &self,
        conn: &mut sqlx::PgConnection,
        id: Uuid,
        kind: SecretKind,
        fields: &BTreeMap<String, String>,
    ) -> Result<()> {
        let (names, sealed) = self.seal_fields(id, kind, fields)?;
        let result = sqlx::query("UPDATE secrets SET fields = $2, sealed = $3, updated_at = CASE WHEN updated_at >= $4 THEN updated_at + 1 ELSE $4 END WHERE id = $1 AND owner_id = $5 AND kind = $6")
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
            sqlx::query("SELECT kind, COALESCE(registration,'') AS registration, sealed FROM secrets LEFT JOIN connector_registrations ON secret_id=id WHERE id = $1 AND owner_id = $2")
                .bind(id.to_string())
                .bind(self.owner.to_string())
                .fetch_optional(&self.pool)
                .await?
        else {
            return Ok(None);
        };
        let kind = kind_from(&row.get::<String, _>("kind"))?;
        let plain = self.sealer.open(&row.get::<Vec<u8>, _>("sealed"), &aad(self.owner, id, kind))?;
        Ok(Some(Opened {
            kind,
            registration: row.get("registration"),
            fields: serde_json::from_slice(&plain)?,
        }))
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
    let store = Store::connect(&unum_test_db::fresh().await?, Sealer::new([1; 32])).await?;
    let (tx, mut events) = tokio::sync::mpsc::unbounded_channel();
    assert!(store.on_change.set(Box::new(move |owner| tx.send(owner).unwrap())).is_ok());
    let fields = BTreeMap::new();
    let info = store.create(SecretKind::ApiToken, "test", None, &[], &fields).await?;
    assert_eq!(events.try_recv()?, PRIMARY);
    store.info(info.id).await?;
    store.list().await?;
    store.record_use(info.id, "test", "https://example.org").await?;
    assert!(events.is_empty());
    store.replace(info.id, info.kind, "new", None, &info.origins, &fields).await?;
    assert_eq!(events.try_recv()?, PRIMARY);
    assert!(store.delete(info.id).await?);
    assert_eq!(events.try_recv()?, PRIMARY);
    assert!(!store.delete(info.id).await?);
    assert!(events.is_empty());
    Ok(())
}

#[tokio::test]
async fn drafts_are_unlisted_and_only_drafts_can_be_discarded() -> Result<()> {
    exercise_drafts(&unum_test_db::fresh().await?).await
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
    let saved = store.create(SecretKind::ApiToken, "saved", Some(origin), &[], &fields).await?.id;
    assert_eq!(events.try_recv()?, PRIMARY);
    let draft = store.create_draft(SecretKind::ApiToken, "draft", Some(origin), &[], &fields).await?;
    let other = member.create_draft(SecretKind::ApiToken, "draft", Some(origin), &[], &fields).await?;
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
    async fn unbound_ciphertext_requires_original_key_before_binding() -> Result<()> {
        for connect_only in [false, true] {
            let url = unum_test_db::fresh().await?;
            let pool = migrated_pool(&url).await?;
            let dir = std::env::temp_dir().join(Uuid::new_v4().to_string());
            let key = dir.join("master.key");
            let sealer = Sealer::from_key_file(&key, true)?;
            if connect_only {
                let mut pair = Zeroizing::new([1u8; 64]);
                pair[32..].fill(2);
                sqlx::query("INSERT INTO vault_connect_keys(slot, sealed) VALUES (1,$1)")
                    .bind(sealer.seal(&pair[..], CONNECT_AAD)?)
                    .execute(&pool)
                    .await?;
            } else {
                let owner = Uuid::new_v4();
                let id = Uuid::new_v4();
                sqlx::query("INSERT INTO secrets (id, owner_id, kind, name, fields, sealed, created_at, updated_at, draft) VALUES ($1,$2,'login','fixture','[]',$3,1,1,1)")
                    .bind(id.to_string()).bind(owner.to_string())
                    .bind(sealer.seal(b"{}", &aad(owner, id, SecretKind::Login))?)
                    .execute(&pool).await?;
            }
            let missing = dir.join("empty");
            let open = |file| Vault::open(missing.clone(), Some(url.clone()), file);
            assert!(open(None).await.is_err());
            assert!(!missing.exists());
            let wrong = dir.join("wrong");
            Sealer::from_key_file(&wrong, true)?;
            assert!(open(Some(wrong.clone())).await.is_err());
            let bound: bool = sqlx::query_scalar("SELECT EXISTS (SELECT FROM vault_master_key_check)")
                .fetch_one(&pool)
                .await?;
            assert!(!bound);
            let (restored, _) = open(Some(key)).await?;
            if connect_only {
                restored.with_connect_keys(false, |_, _| Ok(())).await?;
            }
            assert!(open(Some(wrong)).await.is_err());
            assert!(open(None).await.is_err());
            assert!(!missing.exists());
            std::fs::remove_dir_all(dir)?;
        }
        Ok(())
    }

    #[tokio::test]
    async fn simultaneous_local_opens_share_one_key_and_reopen() -> Result<()> {
        let dir = std::env::temp_dir().join(Uuid::new_v4().to_string());
        let open = || Vault::open(dir.clone(), None, None);
        let ((a, _), (b, _)) = tokio::try_join!(open(), open())?;
        let id = a.0.store.create(SecretKind::Login, "fixture", None, &[], &BTreeMap::new()).await?.id;
        assert!(b.0.store.open(id).await?.is_some());
        drop((a, b));
        let (reopened, _) = open().await?;
        assert!(reopened.0.store.open(id).await?.is_some());
        std::fs::remove_dir_all(dir)?;
        Ok(())
    }

    #[tokio::test]
    async fn competing_local_key_paths_cannot_split_an_empty_database() -> Result<()> {
        let dir = std::env::temp_dir().join(Uuid::new_v4().to_string());
        let url = unum_test_db::fresh().await?;
        let open = |name| Vault::open(dir.join(name), Some(url.clone()), None);
        let (left, right) = tokio::join!(open("left"), open("right"));
        assert_ne!(left.is_ok(), right.is_ok());
        for (name, result) in [("left", left), ("right", right)] {
            assert_eq!(dir.join(name).join("master.key").exists(), result.is_ok());
            assert_eq!(open(name).await.is_ok(), result.is_ok());
        }
        std::fs::remove_dir_all(dir)?;
        Ok(())
    }

    #[tokio::test]
    async fn connect_protection_is_system_only_and_never_repairs_a_damaged_pair() -> Result<()> {
        let store = Store::connect(&unum_test_db::fresh().await?, Sealer::new([1; 32])).await?;
        assert!(store.scoped(PRIMARY).with_connect_keys(true, |_, _| Ok(())).await.is_err());
        assert!(store.with_connect_keys(false, |_, _| Ok(())).await.is_err());
        let pair = store
            .with_connect_keys(true, |a, b| {
                assert!(a != b && a != &[1; 32] && b != &[1; 32]);
                Ok(Zeroizing::new([*a, *b]))
            })
            .await?;
        assert!(store.list().await?.is_empty());
        assert!(store.scoped(Uuid::new_v4()).with_connect_keys(false, |_, _| Ok(())).await.is_err());
        let mut blob: Vec<u8> =
            sqlx::query_scalar("SELECT sealed FROM vault_connect_keys").fetch_one(&store.pool).await?;
        assert!(!blob.windows(32).any(|w| w == pair[0] || w == pair[1]));
        assert!(store.sealer.open(&blob, &aad(PRIMARY, Uuid::nil(), SecretKind::ApiToken)).is_err());
        let wrong = Store { sealer: Arc::new(Sealer::new([2; 32])), ..store.clone() };
        assert!(wrong.with_connect_keys(true, |_, _| Ok(())).await.is_err());
        store
            .with_connect_keys(false, |a, b| {
                assert!(*a == pair[0] && *b == pair[1]);
                Ok(())
            })
            .await?;
        blob[13] ^= 1;
        sqlx::query("UPDATE vault_connect_keys SET sealed=$1").bind(&blob).execute(&store.pool).await?;
        assert!(store.with_connect_keys(true, |_, _| Ok(())).await.is_err());
        let after: Vec<u8> =
            sqlx::query_scalar("SELECT sealed FROM vault_connect_keys").fetch_one(&store.pool).await?;
        assert!(after == blob);
        Ok(())
    }

    #[tokio::test]
    async fn credential_edits_are_scoped_and_serialized() -> Result<()> {
        use axum::http::StatusCode;
        use unum_proto::vault::PutSecret;
        let dir = std::env::temp_dir().join(Uuid::new_v4().to_string());
        let (vault, _) = Vault::open(dir.clone(), Some(unum_test_db::fresh().await?), None).await?;
        let other = vault.scoped(Uuid::new_v4());
        let req = PutSecret {
            kind: SecretKind::ApiToken,
            name: "Fixture".into(),
            origins: vec!["https://example.test".into()],
            fields: BTreeMap::from([("token".into(), Uuid::new_v4().to_string())]),
        };
        let draft = vault.proxy_client().create_connection_draft(&req, "https://example.test").await?;
        assert_eq!(vault.rename(draft, "hidden", 0).await.unwrap_err().0, StatusCode::NOT_FOUND);
        assert!(vault.delete_checked(draft, None).await.is_err());
        assert!(vault.discard_draft(draft).await?);
        let info = vault.create(&req).await?;
        let (id, at) = (info.id, info.updated_at);
        assert_eq!(other.rename(id, "other", at).await.unwrap_err().0, StatusCode::NOT_FOUND);
        assert!(other.replace_checked(id, &req, Some(at)).await.is_err());
        assert!(other.delete_checked(id, Some(at)).await.is_err());
        assert!(vault.rename(id, "   ", at).await.is_err());
        let sealed = async || {
            sqlx::query_scalar::<_, Vec<u8>>("SELECT sealed FROM secrets WHERE id = $1")
                .bind(id.to_string())
                .fetch_one(&vault.0.store.pool)
                .await
        };
        let before = sealed().await?;
        let (a, b) = tokio::join!(vault.rename(id, " A ", at), vault.rename(id, " B ", at));
        let (Ok(saved), Err(conflict)) = (match (a, b) {
            (a @ Ok(_), b) => (a, b),
            (a, b) => (b, a),
        }) else {
            panic!("exactly one edit must succeed")
        };
        assert_eq!(conflict.0, StatusCode::CONFLICT);
        assert!(matches!(saved.name.as_str(), "A" | "B"));
        assert!(saved.updated_at > at);
        assert_eq!(before, sealed().await?);
        assert_eq!(vault.replace_checked(id, &req, Some(at)).await.unwrap_err().0, StatusCode::CONFLICT);
        let changed = vault.replace_checked(id, &req, Some(saved.updated_at)).await?;
        assert!(changed.updated_at > saved.updated_at);
        assert_eq!(
            vault.delete_checked(id, Some(saved.updated_at)).await.unwrap_err().0,
            StatusCode::CONFLICT
        );
        vault.delete_checked(id, Some(changed.updated_at)).await?;
        assert!(vault.listed(id).await.is_err());
        std::fs::remove_dir_all(dir)?;
        Ok(())
    }

    #[tokio::test]
    async fn concurrent_bootstrap_keeps_public_history_separate() -> Result<()> {
        let url = unum_test_db::fresh().await?;
        let public = PgPool::connect(&url).await?;
        sqlx::query("CREATE TABLE public._sqlx_migrations (marker integer)").execute(&public).await?;
        let (first, second) = tokio::try_join!(migrated_pool(&url), migrated_pool(&url))?;
        for pool in [&first, &second] {
            let mut held = pool.acquire().await?;
            let mut extra = pool.acquire().await?;
            for conn in [&mut *held, &mut *extra] {
                let (path, app): (String, String) = sqlx::query_as(
                    "SELECT current_setting('search_path'), current_setting('application_name')",
                )
                .fetch_one(conn)
                .await?;
                assert_eq!(app, "unum-vault");
                assert_eq!(path, "unum_vault");
            }
        }
        let history: Vec<(i64, String, bool, Vec<u8>)> =
            sqlx::query_as("SELECT version, description, success, checksum FROM unum_vault._sqlx_migrations ORDER BY version")
                .fetch_all(&public)
                .await?;
        let migrations = sqlx::migrate!("./migrations");
        let expected: Vec<_> = migrations
            .iter()
            .filter(|m| !m.migration_type.is_down_migration())
            .map(|m| (m.version, m.description.to_string(), true, m.checksum.to_vec()))
            .collect();
        assert!(!expected.is_empty());
        assert_eq!(history, expected);
        assert!(
            sqlx::query("SELECT marker FROM public._sqlx_migrations").fetch_all(&public).await?.is_empty()
        );
        Ok(())
    }

    #[tokio::test]
    async fn scoped_accounts_preserve_ciphertext_on_reopen() -> Result<()> {
        exercise(None).await
    }

    #[tokio::test]
    #[ignore = "requires an empty disposable UNUM_TEST_POSTGRES_URL"]
    async fn scoped_postgres() -> Result<()> {
        exercise(Some(std::env::var("UNUM_TEST_POSTGRES_URL")?)).await
    }

    async fn exercise_origins(store: &Store) -> Result<()> {
        let fields = BTreeMap::from([("username".into(), "fixture".into())]);
        let kind = SecretKind::Login;
        let mut origins = vec!["https://z.test".to_string(), "https://a.test".to_string()];
        let created = store.create(kind, "generic", None, &origins, &fields).await?;
        let id = created.id;
        assert_eq!(store.registration(id).await?, None);
        assert_eq!(created.origins, origins);
        assert_eq!(store.list().await?[0].origins, origins);
        assert!(store.find(kind, &origins[0]).await?.is_none());
        let sealed = async || {
            sqlx::query_scalar::<_, Vec<u8>>("SELECT sealed FROM secrets WHERE id = $1")
                .bind(id.to_string())
                .fetch_one(&store.pool)
                .await
        };
        let before = sealed().await?;
        let other = store.scoped(Uuid::new_v4());
        assert!(other.update_origins(id, &[], None).await?.is_none());
        origins.reverse();
        let expected = Some(created.updated_at);
        let edited = store.update_origins(id, &origins, expected).await?.unwrap();
        assert!(edited.updated_at > created.updated_at);
        assert!(store.update_origins(id, &[], expected).await?.is_none());
        assert!(store.update_origins(id, &[String::new()], None).await.is_err());
        let listed = store.listed(id).await?.unwrap();
        assert_eq!(listed.updated_at, edited.updated_at);
        assert_eq!(listed.origins, origins);
        assert_eq!(store.rename(id, "changed").await?.unwrap().origins, origins);
        assert_eq!(before, sealed().await?);
        let replaced = store.replace(id, kind, "changed", None, &origins[..1], &fields).await?.unwrap();
        assert_eq!(replaced.origins, origins[..1]);
        assert!(store.open(id).await?.unwrap().registration.is_empty());
        assert!(store.delete(id).await?);
        let count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM secret_origins WHERE secret_id = $1")
            .bind(id.to_string())
            .fetch_one(&store.pool)
            .await?;
        assert_eq!(count, 0);
        let draft = store.create_draft(kind, "draft", None, &origins[..1], &fields).await?;
        assert!(store.update_origins(draft, &[], None).await?.is_none());
        assert!(store.discard_draft(draft).await?);
        let state =
            store.create(SecretKind::BrowserState, "state", Some("browser:profiles"), &[], &fields).await?;
        assert!(state.origins.is_empty());
        assert!(store.update_origins(state.id, &origins, None).await?.is_none());
        let oauth = store.create(SecretKind::OAuth, "oauth", Some(&origins[0]), &[], &fields).await?;
        store.update_origins(oauth.id, &origins[1..], None).await?.unwrap();
        assert_eq!(other.registration(oauth.id).await?, None);
        store.replace(oauth.id, oauth.kind, "edited", None, &[], &fields).await?.unwrap();
        assert_eq!(store.open(oauth.id).await?.unwrap().registration, origins[0]);
        store.replace(oauth.id, kind, "login", None, &origins, &fields).await?.unwrap();
        assert_eq!(store.registration(oauth.id).await?, None);
        Ok(())
    }

    async fn exercise(postgres: Option<String>) -> Result<()> {
        let dir = std::env::temp_dir().join(Uuid::new_v4().to_string());
        let key = dir.join("master.key");
        let sealer = Sealer::from_key_file(&key, true)?;
        let url = match &postgres {
            Some(url) => url.clone(),
            None => unum_test_db::for_path(&dir.join("vault")).await?,
        };
        let store = Store::connect(&url, sealer).await?;
        let origin = "https://example.org";
        let login = store
            .create(
                SecretKind::Login,
                "fixture",
                Some(origin),
                &[origin.to_owned()],
                &BTreeMap::from([("username".into(), "original".into())]),
            )
            .await?;
        let id = login.id;
        let sealed = async |pool: &PgPool| {
            sqlx::query_scalar::<_, Vec<u8>>("SELECT sealed FROM secrets WHERE id = $1 AND owner_id = $2")
                .bind(id.to_string())
                .bind(PRIMARY.to_string())
                .fetch_one(pool)
                .await
        };
        let before = sealed(&store.pool).await?;
        store.sealer.open(&before, format!("unum-vault/v1/{id}/login").as_bytes())?;
        sqlx::query(
            "INSERT INTO secret_uses (secret_id,owner_id,purpose,target,at) VALUES ($1,$2,'test',$3,1)",
        )
        .bind(id.to_string())
        .bind(PRIMARY.to_string())
        .bind(origin)
        .execute(&store.pool)
        .await?;
        let state_id = store
            .create(
                SecretKind::BrowserState,
                "fixture",
                Some("profile:default:https://example.org"),
                &[],
                &BTreeMap::new(),
            )
            .await?
            .id;
        store.pool.close().await;

        let (vault, browser) = Vault::open(dir.clone(), postgres, None).await?;
        let primary = &vault.0.store;
        assert_eq!(sealed(&primary.pool).await?, before);
        assert_eq!(
            primary.registration(state_id).await?.as_deref(),
            Some("profile:default:https://example.org")
        );
        assert!(primary.info(state_id).await?.unwrap().origins.is_empty());
        assert!(primary.delete(state_id).await?);
        assert_eq!(primary.info(id).await?.unwrap().origins, [origin]);
        let edited = primary.update_origins(id, &[], Some(login.updated_at)).await?.unwrap();
        assert!(edited.origins.is_empty());
        assert_eq!(primary.registration(id).await?.as_deref(), Some(origin));
        exercise_origins(&primary.scoped(Uuid::new_v4())).await?;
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
        assert!(db.replace(id, SecretKind::OAuth, "x", Some(origin), &[], &BTreeMap::new()).await?.is_none());
        assert!(!db.delete(id).await?);
        assert!(vault.info(id).await?.last_used_at.is_none());
        let owners: Vec<String> = sqlx::query_scalar("SELECT owner_id FROM secret_uses WHERE secret_id = $1")
            .bind(id.to_string())
            .fetch_all(&db.pool)
            .await?;
        assert_eq!(owners, [PRIMARY.to_string()]);
        assert_eq!(browser.fill(fill).await?.username.as_deref(), Some("original"));
        assert!(events.is_empty());
        let info = db.create(SecretKind::OAuth, "member", Some(origin), &[], &BTreeMap::new()).await?;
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
        // Data written before profiles had IDs, for two owners. One has an index.
        let fields = |key: &str, value: String| BTreeMap::from([(key.to_owned(), value)]);
        for (db, n) in [(&vault.0.store, 1), (db, 3)] {
            let saved = fields("state", serde_json::to_string(&state(n).state)?);
            db.create(
                SecretKind::BrowserState,
                site,
                Some("profile:default:https://example.org"),
                &[],
                &saved,
            )
            .await?;
        }
        let saved = fields("state", serde_json::to_string(&state(2).state)?);
        let old = "profile:업무_1:https://example.org";
        vault.0.store.create(SecretKind::BrowserState, site, Some(old), &[], &saved).await?;
        let named = serde_json::json!({"default": [id], "업무_1": [], "업무A1": [id]}).to_string();
        let index = "browser:profiles";
        vault
            .0
            .store
            .create(SecretKind::BrowserState, "Profiles", Some(index), &[], &fields("profiles", named))
            .await?;
        let mut map = browser.profiles().await?;
        assert_eq!(browser.profiles().await?, map, "IDs are assigned once");
        let named = |name: &str| *map.iter().find(|(_, p)| p.name == name).unwrap().0;
        let (first, work, empty) = (named("default"), named("업무_1"), named("업무A1"));
        assert_eq!((map.len(), &map[&first].logins, &map[&empty].logins), (3, &vec![id], &vec![id]));
        let theirs = other.profiles().await?;
        assert_eq!(theirs.values().map(|p| p.name.as_str()).collect::<Vec<_>>(), ["default"]);
        let theirs = other.profile(*theirs.keys().next().unwrap());
        for (profile, n) in [(browser.profile(first), 1), (browser.profile(work), 2), (theirs.clone(), 3)] {
            assert_eq!(profile.get_state(site).await?.cookies, state(n).state.cookies);
        }
        assert!(browser.profile(empty).get_state(site).await?.cookies.is_empty());
        let leftover: i64 = sqlx::query_scalar(
            "SELECT COUNT(*) FROM connector_registrations WHERE registration LIKE 'profile:default:%' OR registration LIKE 'profile:업무%'",
        )
        .fetch_one(&db.pool)
        .await?;
        assert_eq!(leftover, 0);

        assert!(browser.reset_profile(Uuid::new_v4(), true).await.is_err());
        assert!(other.reset_profile(first, true).await.is_err(), "profiles belong to one owner");
        browser.reset_profile(first, false).await?;
        assert!(browser.profile(first).get_state(site).await?.cookies.is_empty());
        assert_eq!(browser.profiles().await?, map);
        assert_eq!(browser.profile(work).get_state(site).await?.cookies, state(2).state.cookies);
        browser.profile(first).put_state(state(1)).await?;
        browser.reset_profile(first, true).await?;
        assert!(browser.profile(first).get_state(site).await?.cookies.is_empty());
        map.get_mut(&first).unwrap().logins.clear();
        assert_eq!(browser.profiles().await?, map);
        assert_eq!(vault.info(id).await?.id, id);
        other.reset().await?;
        assert!(theirs.get_state(site).await?.cookies.is_empty());
        assert_eq!(browser.profile(work).get_state(site).await?.cookies, state(2).state.cookies);
        assert!(events.is_empty());
        vault.delete(id).await?;
        assert_eq!(events.try_recv()?, PRIMARY);
        db.pool.close().await;
        std::fs::remove_dir_all(dir)?;
        Ok(())
    }
}
