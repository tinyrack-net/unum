//! Provider-specific context window, input and output ceilings and thinking levels.
//!
//! A turn's window comes from, in order: the conversation's own override,
//! the provider’s configured override for this exact model ID,
//! the window the provider reported for the model (stored, so it survives a
//! restart), the built-in table of model families, and a conservative
//! fallback. Every caller resolves through [`Catalog::resolve`], so the
//! interactive chat, scheduled tasks and the prompt preview agree.
use crate::db::Db;
use anyhow::Result;
use sqlx::Row;
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};
use unum_proto::client::WindowSource;
use uuid::Uuid;

/// Window used when nothing else is known. Small enough to be safe and to
/// compact early rather than overflow.
pub const FALLBACK_WINDOW: usize = 32_768;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ModelInfo {
    pub window: Option<usize>,
    pub input: Option<usize>,
    pub output: Option<usize>,
    /// Thinking levels the provider reported. Empty means none.
    pub efforts: Option<Vec<String>>,
}

type Cache = HashMap<(Uuid, String), ModelInfo>;

pub struct Catalog {
    db: Db,
    cache: Arc<Mutex<Cache>>,
}

impl Catalog {
    pub fn scoped(&self, owner: Uuid) -> Self {
        Self { db: self.db.scoped(owner), cache: self.cache.clone() }
    }

    /// One startup scan hydrates every account for synchronous lookups.
    /// Entries are partitioned by the persisted owner, not the loading handle.
    pub async fn load(db: Db) -> Result<Self> {
        let rows = sqlx::query(
            "SELECT m.owner_id, m.key, m.window_size, m.input_limit, m.output_limit, m.efforts \
             FROM accounts a JOIN model_catalog m ON m.owner_id = a.id",
        )
        .fetch_all(&db.pool)
        .await?;
        let cache = rows
            .iter()
            .map(|r| {
                let window = r.get::<Option<i64>, _>("window_size").and_then(|n| usize::try_from(n).ok());
                let limit = |column: &str| {
                    r.get::<Option<i64>, _>(column).and_then(|n| usize::try_from(n).ok()).filter(|n| *n > 0)
                };
                let input = limit("input_limit");
                let output = limit("output_limit");
                let efforts = r
                    .get::<Option<String>, _>("efforts")
                    .map(|v| v.split(',').filter(|v| !v.is_empty()).map(str::to_owned).collect());
                Ok((
                    (r.get::<String, _>("owner_id").parse()?, r.get::<String, _>("key")),
                    ModelInfo { window, input, output, efforts },
                ))
            })
            .collect::<Result<Cache>>()?;
        Ok(Self { db, cache: Arc::new(Mutex::new(cache)) })
    }

    pub fn get(&self, key: &str) -> ModelInfo {
        self.cache.lock().unwrap().get(&(self.db.owner, key.to_owned())).cloned().unwrap_or_default()
    }

    async fn write(&self, key: &str, info: ModelInfo) -> Result<()> {
        sqlx::query(
            "INSERT INTO model_catalog (key, window_size, vision, updated_at, input_limit, output_limit, efforts, owner_id) VALUES ($1, $2, NULL, $3, $4, $5, $6, $7) \
             ON CONFLICT (owner_id,key) DO UPDATE SET window_size = excluded.window_size, vision = NULL, \
             updated_at = excluded.updated_at, input_limit = excluded.input_limit, output_limit = excluded.output_limit, efforts = excluded.efforts",
        )
        .bind(key)
        .bind(info.window.map(|n| n as i64))
        .bind(crate::chat::now() as i64)
        .bind(info.input.map(|n| n as i64))
        .bind(info.output.map(|n| n as i64))
        .bind(info.efforts.map(|v| v.join(",")))
        .bind(self.db.owner.to_string())
        .execute(&self.db.pool)
        .await?;
        Ok(())
    }

    /// Record independently reported context windows and input/output ceilings.
    pub async fn record_limits(
        &self,
        entries: impl IntoIterator<Item = (String, Option<usize>, Option<usize>, Option<usize>)>,
    ) -> Result<()> {
        for (key, window, input, output) in entries {
            let changed = {
                let mut cache = self.cache.lock().unwrap();
                let info = cache.entry((self.db.owner, key.clone())).or_default();
                let prior = info.clone();
                info.window = window.or(info.window);
                info.input = input;
                info.output = output;
                let changed = prior != *info;
                changed.then(|| info.clone())
            };
            if let Some(info) = changed {
                self.write(&key, info).await?;
            }
        }
        Ok(())
    }

    /// A list that omits levels says nothing, so it keeps what was learned.
    pub async fn record_efforts(
        &self,
        entries: impl IntoIterator<Item = (String, Option<Vec<String>>)>,
    ) -> Result<()> {
        for (key, efforts) in entries {
            let Some(efforts) = efforts else { continue };
            let info = {
                let mut cache = self.cache.lock().unwrap();
                let info = cache.entry((self.db.owner, key.clone())).or_default();
                if info.efforts.as_ref() == Some(&efforts) {
                    continue;
                }
                info.efforts = Some(efforts);
                info.clone()
            };
            self.write(&key, info).await?;
        }
        Ok(())
    }

    /// Thinking levels of `model`: reported by the provider, else known for its
    /// family. None means unknown, an empty list means it has none.
    pub fn efforts(&self, key: &str, model: &str) -> Option<Vec<String>> {
        self.get(key)
            .efforts
            .or_else(|| super::effort::known(model).map(|v| v.iter().map(|s| (*s).to_owned()).collect()))
    }

    pub fn for_provider(
        &self,
        provider: &crate::store::Provider,
        model: &str,
        conversation_window: Option<usize>,
    ) -> (usize, WindowSource) {
        let configured =
            conversation_window.or_else(|| provider.model_overrides.get(model).map(|m| m.context_window));
        self.resolve(&provider.window_key(model), model, configured)
    }

    /// The window for `model` reached through `key`, and where it came from.
    pub fn resolve(&self, key: &str, model: &str, override_window: Option<usize>) -> (usize, WindowSource) {
        if let Some(n) = override_window {
            return (n, WindowSource::Configured);
        }
        if let Some(n) = self.get(key).window {
            return (n, WindowSource::Provider);
        }
        match known_window(model) {
            Some(n) => (n, WindowSource::Known),
            None => (FALLBACK_WINDOW, WindowSource::Fallback),
        }
    }
}

/// Context windows of model families, matched on the last path segment of
/// the model ID with dates and minor variants ignored. Only families whose
/// published window holds for every member are listed; anything else falls
/// back, so the table never overstates a window.
pub fn known_window(model: &str) -> Option<usize> {
    let id = model.rsplit('/').next().unwrap_or(model).to_ascii_lowercase();
    let id = id.strip_prefix("models/").unwrap_or(&id);
    if let Some(n) = tiktoken_rs::model::get_context_size(id) {
        // tiktoken knows OpenAI models, but answers 4096 for anything that
        // merely starts like an old completion model.
        if n > 8192 {
            return Some(n);
        }
    }
    const FAMILIES: &[(&str, usize)] = &[
        ("claude-", 200_000),
        ("gemini-1.5-pro", 2_097_152),
        ("gemini-", 1_048_576),
        ("deepseek-v4", 1_000_000),
        ("deepseek-", 128_000),
        ("grok-4", 256_000),
        ("grok-3", 131_072),
        ("mistral-large", 128_000),
        ("mistral-medium", 128_000),
        ("codestral", 256_000),
        ("qwen3", 131_072),
        ("kimi-k2", 131_072),
        ("glm-4.5", 131_072),
        ("llama-4", 1_000_000),
        ("llama-3.1", 131_072),
        ("llama-3.3", 131_072),
    ];
    FAMILIES.iter().find(|(prefix, _)| id.starts_with(prefix)).map(|(_, n)| *n)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn families() {
        assert_eq!(known_window("cliproxyapi/claude-opus-5-5"), Some(200_000));
        assert_eq!(known_window("anthropic/claude-sonnet-4-5-20250929"), Some(200_000));
        assert_eq!(known_window("models/gemini-2.5-pro"), Some(1_048_576));
        assert_eq!(known_window("gpt-4.1"), Some(1_047_576));
        assert_eq!(known_window("opencode-go/gpt-6-luna"), Some(1_050_000));
        assert_eq!(known_window("mock-model"), None);
        assert_eq!(known_window("something-new"), None);
    }

    #[tokio::test]
    async fn resolution_order_and_persistence() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("unum-catalog-{}", uuid::Uuid::new_v4()));
        let url = unum_test_db::for_path(&dir.join("core.db")).await?;
        let db = Db::connect(&url).await?;
        let c = Catalog::load(db.clone()).await?;
        assert_eq!(c.resolve("k", "mock-model", None), (FALLBACK_WINDOW, WindowSource::Fallback));
        assert_eq!(c.resolve("k", "claude-x", None), (200_000, WindowSource::Known));
        c.record_limits([
            ("k".to_owned(), Some(500_000), Some(450_000), Some(64_000)),
            ("other".into(), None, None, Some(32000)),
        ])
        .await?;
        assert_eq!(c.resolve("k", "claude-x", None), (500_000, WindowSource::Provider));
        assert_eq!(c.resolve("k", "claude-x", Some(64_000)), (64_000, WindowSource::Configured));
        // Older versions persisted a rejected image as a permanent capability decision.
        sqlx::query("UPDATE model_catalog SET vision = 0 WHERE owner_id = $1 AND key = 'k'")
            .bind(db.owner.to_string())
            .execute(&db.pool)
            .await?;
        let other = Uuid::new_v4();
        sqlx::query("INSERT INTO accounts(id,email,display_name,role,status) VALUES($1,'b@example.org','B','user','active')")
            .bind(other.to_string()).execute(&db.pool).await?;
        assert_eq!(c.scoped(other).get("k"), ModelInfo::default());
        c.scoped(other).record_limits([("k".into(), Some(100_000), None, None)]).await?;
        assert_eq!(c.scoped(other).get("k").window, Some(100_000));
        assert_eq!(c.get("k").window, Some(500_000));
        drop(c);
        // A restart keeps each account's limits but ignores the legacy vision flag.
        let c = Catalog::load(Db::connect(&url).await?).await?;
        assert_eq!(
            c.get("k"),
            ModelInfo { window: Some(500_000), input: Some(450_000), output: Some(64_000), efforts: None }
        );
        assert_eq!(c.scoped(other).get("k").window, Some(100_000));
        assert_eq!(c.get("other").output, Some(32000));
        c.record_limits([("k".into(), None, None, Some(32_000))]).await?;
        assert_eq!(c.get("k").input, None);
        assert_eq!(c.get("k").window, Some(500_000));
        let cleared: i64 = sqlx::query_scalar(
            "SELECT COUNT(*) FROM model_catalog WHERE owner_id = $1 AND key = 'k' AND vision IS NULL",
        )
        .bind(db.owner.to_string())
        .fetch_one(&db.pool)
        .await?;
        assert_eq!(cleared, 1);
        let _ = std::fs::remove_dir_all(dir);
        Ok(())
    }
}
