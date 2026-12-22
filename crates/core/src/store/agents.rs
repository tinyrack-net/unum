use super::Store;
use anyhow::{Context, Result, ensure};
use std::collections::HashSet;
use unum_proto::{
    agents::{AgentProfile, AgentProfiles},
    instructions::{Instructions, MAX_CHARS},
    policy::Decision,
};
use uuid::Uuid;

#[derive(Debug)]
pub(crate) struct AgentRevisionConflict;

impl std::fmt::Display for AgentRevisionConflict {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Agent profiles changed. Reload and try again.")
    }
}
impl std::error::Error for AgentRevisionConflict {}

fn validate(value: &AgentProfiles) -> Result<()> {
    let mut ids = HashSet::new();
    let mut names = HashSet::new();
    for agent in &value.agents {
        ensure!(names.insert(agent.name.trim().to_lowercase()), "Duplicate agent name");
        ensure!(
            !agent.name.contains(char::is_control) && agent.name.chars().count() <= 128,
            "Invalid agent name"
        );
        ensure!(agent.description.chars().count() <= 1024, "Agent description is too long");
        ensure!(
            !agent.allow_subagent || !agent.description.trim().is_empty(),
            "A delegated agent needs a description"
        );
        ensure!(!agent.id.is_nil() && ids.insert(agent.id), "Invalid or duplicate agent id");
        ensure!(!agent.name.trim().is_empty(), "Agent name is required");
        ensure!(
            agent.instructions.chars().count() <= MAX_CHARS,
            "Instructions exceed {MAX_CHARS} characters"
        );
        if let Some(model) = &agent.model {
            ensure!(
                !model.provider.is_nil()
                    && !model.model.trim().is_empty()
                    && model.model.len() <= 512
                    && !model.model.contains(char::is_control),
                "Invalid agent model"
            );
        }
        for (key, decision) in &agent.permissions {
            ensure!(
                !key.is_empty()
                    && !key.strip_suffix('*').unwrap_or(key).contains('*')
                    && !key.contains(char::is_control)
                    && !key.contains(char::is_whitespace),
                "Invalid tool or service name"
            );
            ensure!(
                matches!(decision, Decision::Ask | Decision::Deny),
                "Agent permissions may only ask or deny"
            );
        }
    }
    ensure!(ids.contains(&value.default_id), "Missing default agent");
    Ok(())
}

impl Store {
    /// Claim the legacy row and create the single authoritative collection in
    /// one transaction. A competing first reader uses the winner's UUID.
    async fn initialize_agents(&self) -> Result<String> {
        let mut tx = self.db.pool.begin().await?;
        let old: Option<String> =
            sqlx::query_scalar("DELETE FROM settings WHERE key = 'instructions' RETURNING value")
                .fetch_optional(&mut *tx)
                .await?;
        let instructions: Instructions =
            old.as_deref().map(serde_json::from_str).transpose()?.unwrap_or_default();
        let id = Uuid::new_v4();
        let initial = AgentProfiles {
            revision: 0,
            default_id: id,
            agents: vec![AgentProfile {
                id,
                name: "Unum".into(),
                description: String::new(),
                instructions: instructions.content,
                enabled: instructions.enabled,
                agent_edit: instructions.agent_edit,
                allow_subagent: false,
                model: None,
                permissions: Default::default(),
            }],
        };
        validate(&initial)?;
        let raw = serde_json::to_string(&initial)?;
        let result = sqlx::query(
            "INSERT INTO settings (key, value) VALUES ('agents', $1) ON CONFLICT (key) DO NOTHING",
        )
        .bind(&raw)
        .execute(&mut *tx)
        .await?;
        tx.commit().await?;
        if result.rows_affected() == 1 {
            // Keep the existing client resource invalidation channel.
            self.db.changed("instructions");
            Ok(raw)
        } else {
            self.agent_snapshot().await?.context("Missing agent profiles")
        }
    }

    async fn agent_snapshot(&self) -> Result<Option<String>> {
        Ok(sqlx::query_scalar("SELECT value FROM settings WHERE key = 'agents'")
            .fetch_optional(&self.db.pool)
            .await?)
    }

    async fn load_agents(&self) -> Result<(AgentProfiles, String)> {
        let raw = match self.agent_snapshot().await? {
            Some(raw) => raw,
            None => self.initialize_agents().await?,
        };
        let profiles = serde_json::from_str(&raw)?;
        validate(&profiles)?;
        Ok((profiles, raw))
    }

    pub async fn agent_profiles(&self) -> Result<AgentProfiles> {
        Ok(self.load_agents().await?.0)
    }

    pub async fn set_agent_profiles(&self, mut value: AgentProfiles) -> Result<AgentProfiles> {
        validate(&value)?;
        let (current, raw) = self.load_agents().await?;
        ensure!(value.revision == current.revision, AgentRevisionConflict);
        value.revision = current.revision.checked_add(1).context("Agent revision exhausted")?;
        // Compare the exact text read, not a reserialization. This is a CAS
        // even across independent Store handles on either database backend.
        let result = sqlx::query("UPDATE settings SET value = $1 WHERE key = 'agents' AND value = $2")
            .bind(serde_json::to_string(&value)?)
            .bind(raw)
            .execute(&self.db.pool)
            .await?;
        ensure!(result.rows_affected() == 1, AgentRevisionConflict);
        self.db.changed("instructions");
        Ok(value)
    }

    #[cfg(test)]
    pub async fn instructions(&self) -> Result<Instructions> {
        Ok(self.agent_profiles().await?.resolve(None).instructions())
    }

    #[cfg(test)]
    pub async fn set_instructions(&self, value: &Instructions) -> Result<()> {
        let mut profiles = self.agent_profiles().await?;
        let agent = profiles
            .agents
            .iter_mut()
            .find(|a| a.id == profiles.default_id)
            .context("Missing default agent")?;
        if agent.instructions != value.content
            || agent.enabled != value.enabled
            || agent.agent_edit != value.agent_edit
        {
            agent.instructions.clone_from(&value.content);
            agent.enabled = value.enabled;
            agent.agent_edit = value.agent_edit;
            self.set_agent_profiles(profiles).await?;
        }
        Ok(())
    }

    #[cfg(test)]
    pub async fn edit_instructions(
        &self,
        revision: &str,
        edit: impl FnOnce(&mut Instructions) -> Result<()>,
    ) -> Result<Instructions> {
        self.edit_agent_instructions(self.agent_profiles().await?.default_id, revision, edit).await
    }
    pub async fn edit_agent_instructions(
        &self,
        agent_id: Uuid,
        revision: &str,
        edit: impl FnOnce(&mut Instructions) -> Result<()>,
    ) -> Result<Instructions> {
        let mut profiles = self.agent_profiles().await?;
        let agent = profiles.agents.iter_mut().find(|a| a.id == agent_id).context("Agent removed")?;
        ensure!(agent.enabled && agent.agent_edit, "Instruction editing disabled");
        ensure!(
            super::instructions_revision(&agent.instructions) == revision,
            "Instructions changed since they were read; call instructions_read again"
        );
        let mut value = agent.instructions();
        edit(&mut value)?;
        agent.instructions.clone_from(&value.content);
        self.set_agent_profiles(profiles).await?;
        Ok(value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::Db;
    use unum_proto::agents::AgentModel;

    #[tokio::test]
    async fn migration_preserves_disabled_content_and_edit_consent_once() -> Result<()> {
        for (legacy, editable) in [
            (r#"{"enabled":false,"content":"private","agent_edit":true}"#, true),
            (r#"{"enabled":false,"content":"private"}"#, false),
        ] {
            let store = Store::new(Db::connect("sqlite::memory:").await?);
            sqlx::query("INSERT INTO settings (key,value) VALUES ('instructions',$1)")
                .bind(legacy)
                .execute(&store.db.pool)
                .await?;
            let other = Store::new(store.db.clone());
            let (first, second) = tokio::try_join!(store.agent_profiles(), other.agent_profiles())?;
            assert_eq!(first, second);
            assert_eq!(first.agents.len(), 1);
            let instructions = first.resolve(None).instructions();
            assert_eq!(instructions.content, "private");
            assert!(!instructions.enabled);
            assert_eq!(instructions.agent_edit, editable);
            assert!(store.get::<Instructions>("instructions").await?.is_none());
            assert!(
                store
                    .edit_instructions(&crate::store::instructions_revision("private"), |_| Ok(()))
                    .await
                    .is_err()
            );
            assert_eq!(store.agent_profiles().await?, first);
        }
        Ok(())
    }

    #[tokio::test]
    async fn invalid_legacy_data_rolls_back() -> Result<()> {
        let store = Store::new(Db::connect("sqlite::memory:").await?);
        store.put("instructions", &"not instructions").await?;
        assert!(store.agent_profiles().await.is_err());
        assert!(store.agent_snapshot().await?.is_none());
        assert_eq!(store.get::<String>("instructions").await?.as_deref(), Some("not instructions"));
        Ok(())
    }

    #[tokio::test]
    async fn profiles_round_trip_switch_default_and_delete() -> Result<()> {
        let store = Store::new(Db::connect("sqlite::memory:").await?);
        let mut profiles = store.agent_profiles().await?;
        let original = profiles.default_id;
        let mut second = profiles.resolve(None).clone();
        second.id = Uuid::new_v4();
        second.name = "Reviewer".into();
        second.description = "Review patches".into();
        second.instructions = "한국어".into();
        second.model = Some(AgentModel { provider: Uuid::new_v4(), model: "review".into() });
        second.allow_subagent = false;
        second.permissions.insert("env_exec".into(), Decision::Deny);
        second.permissions.insert("service:example".into(), Decision::Ask);
        profiles.default_id = second.id;
        profiles.agents.push(second.clone());
        let saved = store.set_agent_profiles(profiles).await?;
        assert_eq!(saved.revision, 1);
        assert_eq!(Store::new(store.db.clone()).agent_profiles().await?, saved);
        assert_eq!(saved.resolve(None), &second);
        assert_eq!(saved.resolve(Some(original)).id, original);
        store.set_instructions(&Instructions { content: "Changed".into(), ..Default::default() }).await?;
        let mut updated = store.agent_profiles().await?;
        assert_eq!(updated.resolve(None).instructions, "Changed");
        assert_eq!(updated.resolve(Some(original)), saved.resolve(Some(original)));
        updated.agents.remove(0);
        let saved = store.set_agent_profiles(updated).await?;
        assert_eq!(saved.resolve(Some(original)).id, second.id);
        assert_eq!(saved.revision, 3);
        Ok(())
    }

    #[tokio::test]
    async fn concurrent_writers_have_exactly_one_winner() -> Result<()> {
        let store = Store::new(Db::connect("sqlite::memory:").await?);
        let other = Store::new(store.db.clone());
        let initial = store.agent_profiles().await?;
        let mut a = initial.clone();
        let mut b = initial.clone();
        a.agents[0].name = "A".into();
        b.agents[0].name = "B".into();
        let (a, b) = tokio::join!(store.set_agent_profiles(a), other.set_agent_profiles(b));
        let (winner, loser) = match (a, b) {
            (Ok(saved), Err(e)) | (Err(e), Ok(saved)) => (saved, e),
            result => panic!("Expected one successful update: {result:?}"),
        };
        assert!(loser.is::<AgentRevisionConflict>());
        assert!(store.set_agent_profiles(initial).await.unwrap_err().is::<AgentRevisionConflict>());
        assert_eq!(store.agent_profiles().await?, winner);
        Ok(())
    }

    #[tokio::test]
    async fn invalid_replacements_do_not_mutate_the_collection() -> Result<()> {
        let store = Store::new(Db::connect("sqlite::memory:").await?);
        let initial = store.agent_profiles().await?;
        let invalid: &[fn(&mut AgentProfiles)] = &[
            |p| p.agents.clear(),
            |p| p.default_id = Uuid::new_v4(),
            |p| p.agents.push(p.agents[0].clone()),
            |p| p.agents[0].name = "   ".into(),
            |p| p.agents[0].instructions = "가".repeat(MAX_CHARS + 1),
            |p| {
                p.agents[0].permissions.insert("env_exec".into(), Decision::Auto);
            },
            |p| {
                p.agents[0].permissions.insert("".into(), Decision::Deny);
            },
            |p| p.agents[0].model = Some(AgentModel { provider: Uuid::new_v4(), model: "".into() }),
        ];
        for mutate in invalid {
            let mut bad = initial.clone();
            mutate(&mut bad);
            assert!(store.set_agent_profiles(bad).await.is_err());
        }
        assert_eq!(store.agent_profiles().await?, initial);
        Ok(())
    }
}
