use super::Store;
use crate::prompts::Config;
use anyhow::{Result, ensure};
use unum_proto::prompts::PutPromptBlocks;

#[derive(Debug)]
pub(crate) struct PromptRevisionConflict;

impl std::fmt::Display for PromptRevisionConflict {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("System prompts changed. Reload and try again.")
    }
}
impl std::error::Error for PromptRevisionConflict {}

impl Store {
    async fn load_prompts(&self) -> Result<(Config, Option<String>)> {
        let raw: Option<String> =
            sqlx::query_scalar("SELECT value FROM settings WHERE owner_id = $1 AND key = 'system_prompts'")
                .bind(self.db.owner.to_string())
                .fetch_optional(&self.db.pool)
                .await?;
        let saved = raw.as_deref().map(serde_json::from_str::<Config>).transpose()?;
        Ok((saved.map(Config::upgraded).unwrap_or_default(), raw))
    }

    pub async fn prompts(&self) -> Result<Config> {
        Ok(self.load_prompts().await?.0)
    }

    pub async fn set_prompts(&self, value: PutPromptBlocks) -> Result<Config> {
        let (current, raw) = self.load_prompts().await?;
        ensure!(value.revision == current.revision, PromptRevisionConflict);
        let next = current.replaced(value)?;
        ensure!(self.swap_prompts(raw, &next).await?, PromptRevisionConflict);
        Ok(next)
    }

    /// Unlike a save, a reset wins over saves it races with: each lost swap
    /// means another write landed, so read that one and reset it instead.
    pub async fn reset_prompts(&self) -> Result<Config> {
        loop {
            let (current, raw) = self.load_prompts().await?;
            let Some(next) = current.reset()? else { return Ok(current) };
            if self.swap_prompts(raw, &next).await? {
                return Ok(next);
            }
        }
    }

    /// Nothing is stored until the first save. Later writes compare the exact
    /// text read: a CAS across independent handles on either database.
    async fn swap_prompts(&self, raw: Option<String>, next: &Config) -> Result<bool> {
        let text = serde_json::to_string(next)?;
        let query = match raw {
            None => sqlx::query(
                "INSERT INTO settings (key, value, owner_id) VALUES ('system_prompts', $1, $2) ON CONFLICT (owner_id, key) DO NOTHING",
            )
            .bind(text)
            .bind(self.db.owner.to_string()),
            Some(raw) => sqlx::query(
                "UPDATE settings SET value = $1 WHERE owner_id = $2 AND key = 'system_prompts' AND value = $3",
            )
            .bind(text)
            .bind(self.db.owner.to_string())
            .bind(raw),
        };
        let written = query.execute(&self.db.pool).await?.rows_affected() == 1;
        if written {
            self.db.changed("prompts");
        }
        Ok(written)
    }
}
