//! Secret rows. Values are sealed as one JSON object per secret; the id and
//! kind are the associated data, so a sealed value only opens on its own row.

use std::{
    collections::BTreeMap,
    str::FromStr,
    time::{SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result};
use sqlx::{
    AnyPool, Row,
    any::{AnyConnectOptions, AnyPoolOptions, AnyRow, install_default_drivers},
    migrate::Migrator,
};
use unum_proto::vault::{SecretInfo, SecretKind};
use uuid::Uuid;
use zeroize::Zeroizing;

use crate::seal::Sealer;

static SQLITE: Migrator = sqlx::migrate!("./migrations/sqlite");
static POSTGRES: Migrator = sqlx::migrate!("./migrations/postgres");

pub struct Store {
    pub(super) on_change: std::sync::OnceLock<Box<dyn Fn() + Send + Sync>>,
    pool: AnyPool,
    sealer: Sealer,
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

fn aad(id: Uuid, kind: SecretKind) -> Vec<u8> {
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
            notify();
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
        let pool = AnyPoolOptions::new()
            .max_connections(if sqlite { 1 } else { 5 })
            .connect_with(AnyConnectOptions::from_str(&url)?)
            .await
            .context("connect vault database")?;
        (if sqlite { &SQLITE } else { &POSTGRES }).run(&pool).await?;
        Ok(Self { pool, sealer, on_change: Default::default() })
    }

    pub async fn list(&self) -> Result<Vec<SecretInfo>> {
        let rows = sqlx::query(
            "SELECT id, kind, name, origin, fields, created_at, updated_at, last_used_at FROM secrets WHERE kind <> 'browser_state' ORDER BY name",
        )
            .fetch_all(&self.pool)
            .await?;
        rows.iter().map(info_from).collect()
    }

    /// The newest secret of `kind` bound to `origin`.
    pub async fn find(&self, kind: SecretKind, origin: &str) -> Result<Option<Uuid>> {
        let row =
            sqlx::query("SELECT id FROM secrets WHERE kind = $1 AND origin = $2 ORDER BY updated_at DESC")
                .bind(kind_str(kind))
                .bind(origin)
                .fetch_optional(&self.pool)
                .await?;
        row.map(|r| r.get::<String, _>("id").parse().map_err(Into::into)).transpose()
    }

    pub async fn info(&self, id: Uuid) -> Result<Option<SecretInfo>> {
        let row = sqlx::query(
            "SELECT id, kind, name, origin, fields, created_at, updated_at, last_used_at FROM secrets WHERE id = $1",
        )
            .bind(id.to_string())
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
        Ok((serde_json::to_string(&names)?, self.sealer.seal(&plain, &aad(id, kind))?))
    }

    pub async fn create(
        &self,
        kind: SecretKind,
        name: &str,
        origin: &str,
        fields: &BTreeMap<String, String>,
    ) -> Result<SecretInfo> {
        let id = Uuid::new_v4();
        let (names, sealed) = self.seal_fields(id, kind, fields)?;
        let now = now() as i64;
        sqlx::query(
            "INSERT INTO secrets (id, kind, name, origin, fields, sealed, created_at, updated_at) \
             VALUES ($1, $2, $3, $4, $5, $6, $7, $7)",
        )
        .bind(id.to_string())
        .bind(kind_str(kind))
        .bind(name)
        .bind(origin)
        .bind(names)
        .bind(sealed)
        .bind(now)
        .execute(&self.pool)
        .await?;
        if kind != SecretKind::BrowserState {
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
             WHERE id = $1 AND kind <> 'browser_state'",
        )
        .bind(id.to_string())
        .bind(kind_str(kind))
        .bind(name)
        .bind(origin)
        .bind(names)
        .bind(sealed)
        .bind(now() as i64)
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
        let (names, sealed) = self.seal_fields(id, kind, fields)?;
        sqlx::query("UPDATE secrets SET fields = $2, sealed = $3, updated_at = $4 WHERE id = $1")
            .bind(id.to_string())
            .bind(names)
            .bind(sealed)
            .bind(now() as i64)
            .execute(&self.pool)
            .await?;
        Ok(())
    }

    pub(super) async fn reset_browser(&self) -> Result<()> {
        let mut tx = self.pool.begin().await?;
        sqlx::query("DELETE FROM secret_uses WHERE secret_id IN (SELECT id FROM secrets WHERE kind = 'browser_state')")
            .execute(&mut *tx).await?;
        sqlx::query("DELETE FROM secrets WHERE kind = 'browser_state'").execute(&mut *tx).await?;
        tx.commit().await?;
        Ok(())
    }

    pub async fn delete(&self, id: Uuid) -> Result<bool> {
        let n = sqlx::query("DELETE FROM secrets WHERE id = $1")
            .bind(id.to_string())
            .execute(&self.pool)
            .await?
            .rows_affected();
        if n > 0 {
            self.changed();
        }
        sqlx::query("DELETE FROM secret_uses WHERE secret_id = $1")
            .bind(id.to_string())
            .execute(&self.pool)
            .await?;
        Ok(n > 0)
    }

    /// Opens a secret for use inside the vault. Never returned over the API.
    pub async fn open(&self, id: Uuid) -> Result<Option<Opened>> {
        let Some(row) = sqlx::query("SELECT kind, origin, sealed FROM secrets WHERE id = $1")
            .bind(id.to_string())
            .fetch_optional(&self.pool)
            .await?
        else {
            return Ok(None);
        };
        let kind = kind_from(&row.get::<String, _>("kind"))?;
        let plain = self.sealer.open(&row.get::<Vec<u8>, _>("sealed"), &aad(id, kind))?;
        Ok(Some(Opened { kind, origin: row.get("origin"), fields: serde_json::from_slice(&plain)? }))
    }

    pub async fn record_use(&self, id: Uuid, purpose: &str, target: &str) -> Result<()> {
        let now = now() as i64;
        sqlx::query("UPDATE secrets SET last_used_at = $2 WHERE id = $1")
            .bind(id.to_string())
            .bind(now)
            .execute(&self.pool)
            .await?;
        sqlx::query("INSERT INTO secret_uses (secret_id, purpose, target, at) VALUES ($1, $2, $3, $4)")
            .bind(id.to_string())
            .bind(purpose)
            .bind(target)
            .bind(now)
            .execute(&self.pool)
            .await?;
        Ok(())
    }
}

#[tokio::test]
async fn notify_only_committed_secret_changes() -> Result<()> {
    let store = Store::connect("sqlite::memory:", Sealer::new([1; 32])).await?;
    let (tx, mut events) = tokio::sync::mpsc::unbounded_channel();
    assert!(store.on_change.set(Box::new(move || tx.send(()).unwrap())).is_ok());
    let fields = BTreeMap::new();
    let info = store.create(SecretKind::ApiToken, "test", "https://example.org", &fields).await?;
    events.try_recv()?;
    store.info(info.id).await?;
    store.list().await?;
    store.record_use(info.id, "test", "https://example.org").await?;
    assert!(events.is_empty());
    store.replace(info.id, info.kind, "new", &info.origin, &fields).await?;
    events.try_recv()?;
    assert!(store.delete(info.id).await?);
    events.try_recv()?;
    assert!(!store.delete(info.id).await?);
    assert!(events.is_empty());
    Ok(())
}
