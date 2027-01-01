use super::Store;
use anyhow::{Context, Result, ensure};
use std::collections::HashSet;
use unum_proto::{
    agents::{AgentProfile, AgentProfiles},
    instructions::{Instructions, MAX_CHARS},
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
    if let Some(global) = &value.global_instructions {
        ensure!(global.content.chars().count() <= MAX_CHARS, "Instructions exceed {MAX_CHARS} characters");
    }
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
            ensure!(model.effort.as_deref().is_none_or(crate::llm::effort::valid), "Invalid thinking level");
        }
        for key in agent.permissions.keys() {
            ensure!(
                !key.is_empty()
                    && !key.strip_suffix('*').unwrap_or(key).contains('*')
                    && !key.contains(char::is_control)
                    && !key.contains(char::is_whitespace),
                "Invalid tool or service name"
            );
        }
    }
    ensure!(ids.contains(&value.default_id), "Missing default agent");
    Ok(())
}

fn same_text(a: &Instructions, b: &Instructions) -> bool {
    (a.enabled, &a.content) == (b.enabled, &b.content)
}

/// Collections saved before global instructions existed: the default agent's
/// text becomes the global one, and only agents with the same text and switch inherit
/// it, so no agent's effective instructions change. This is deterministic and
/// becomes durable with the next save.
fn normalize(value: &mut AgentProfiles) {
    let derived = value.global_instructions.is_none();
    if derived {
        let default = value.agents.iter().find(|a| a.id == value.default_id).map(|a| a.own_instructions());
        // Switched-off text stays with its agent; sharing it would switch it on.
        value.global_instructions = default.map(|text| {
            if text.enabled {
                text
            } else {
                Instructions { agent_edit: text.agent_edit, ..Default::default() }
            }
        });
    }
    always_on(value);
    for agent in &mut value.agents {
        let same = derived
            && value.global_instructions.as_ref().is_some_and(|g| same_text(g, &agent.own_instructions()));
        agent.inherit_instructions.get_or_insert(same);
    }
}

/// The global text has no switch: clear it, or let agents use their own.
fn always_on(value: &mut AgentProfiles) {
    if let Some(global) = &mut value.global_instructions {
        global.enabled = true;
    }
}

/// An older client drops the fields it does not know. Keep what is stored,
/// unless it edited the agent's own text, which then has to take effect.
fn keep_omitted(value: &mut AgentProfiles, current: &AgentProfiles) {
    if value.global_instructions.is_none() {
        value.global_instructions.clone_from(&current.global_instructions);
    }
    for agent in &mut value.agents {
        if agent.inherit_instructions.is_none() {
            let stored = current.agents.iter().find(|a| a.id == agent.id);
            agent.inherit_instructions = Some(stored.is_some_and(|a| {
                a.inherits() && same_text(&a.own_instructions(), &agent.own_instructions())
            }));
        }
    }
}

const DEFAULT_DESCRIPTION: &str = "General-purpose agent for everyday tasks.";

fn initial_profiles(instructions: Instructions) -> AgentProfiles {
    let id = Uuid::new_v4();
    AgentProfiles {
        revision: 0,
        default_id: id,
        global_instructions: None,
        agents: vec![AgentProfile {
            id,
            name: "Unum".into(),
            description: DEFAULT_DESCRIPTION.into(),
            instructions: instructions.content,
            inherit_instructions: None,
            enabled: instructions.enabled,
            agent_edit: instructions.agent_edit,
            allow_subagent: true,
            model: None,
            permissions: Default::default(),
        }],
    }
}

/// Agent names are unique regardless of case.
pub(crate) fn named_agent<'a>(profiles: &'a AgentProfiles, name: &str) -> Result<&'a AgentProfile> {
    let name = name.trim().to_lowercase();
    profiles
        .agents
        .iter()
        .find(|a| a.name.trim().to_lowercase() == name)
        .context("Unknown agent; call agent_read for current names")
}

impl Store {
    /// A new storage key distinguishes an upgraded collection with no targets
    /// from an old installation relying on the implicit worker. Consume the old
    /// rows atomically; a competing initializer uses the winner's collection.
    async fn initialize_agents(&self) -> Result<String> {
        let mut tx = self.db.pool.begin().await?;
        let previous: Option<String> =
            sqlx::query_scalar("DELETE FROM settings WHERE owner_id = $1 AND key = 'agents' RETURNING value")
                .bind(self.db.owner.to_string())
                .fetch_optional(&mut *tx)
                .await?;
        let features: Option<String> =
            sqlx::query_scalar("SELECT value FROM settings WHERE owner_id = $1 AND key = 'features'")
                .bind(self.db.owner.to_string())
                .fetch_optional(&mut *tx)
                .await?;
        let mut enabled = true;
        if let Some(raw) = features {
            let mut settings: serde_json::Value = serde_json::from_str(&raw)?;
            if let Some(old) = settings.as_object_mut().and_then(|v| v.remove("subagents")) {
                enabled = old["enabled"].as_bool().context("Invalid delegation setting")?;
                sqlx::query("UPDATE settings SET value = $1 WHERE owner_id = $2 AND key = 'features'")
                    .bind(settings.to_string())
                    .bind(self.db.owner.to_string())
                    .execute(&mut *tx)
                    .await?;
            }
        }
        let mut initial = if let Some(raw) = previous {
            let mut profiles: AgentProfiles = serde_json::from_str(&raw)?;
            if enabled && !profiles.agents.iter().any(|a| a.allow_subagent) {
                let default = profiles
                    .agents
                    .iter_mut()
                    .find(|a| a.id == profiles.default_id)
                    .context("Missing default agent")?;
                default.allow_subagent = true;
                if default.description.trim().is_empty() {
                    default.description = DEFAULT_DESCRIPTION.into();
                }
            }
            profiles.revision = profiles.revision.checked_add(1).context("Agent revision exhausted")?;
            profiles
        } else {
            let old: Option<String> = sqlx::query_scalar(
                "DELETE FROM settings WHERE owner_id = $1 AND key = 'instructions' RETURNING value",
            )
            .bind(self.db.owner.to_string())
            .fetch_optional(&mut *tx)
            .await?;
            initial_profiles(old.as_deref().map(serde_json::from_str).transpose()?.unwrap_or_default())
        };
        if !enabled {
            for agent in &mut initial.agents {
                agent.allow_subagent = false;
            }
        }
        validate(&initial)?;
        let raw = serde_json::to_string(&initial)?;
        let result = sqlx::query(
            "INSERT INTO settings (key, value, owner_id) VALUES ('agent_profiles', $1, $2) ON CONFLICT (owner_id, key) DO NOTHING",
        )
        .bind(&raw)
        .bind(self.db.owner.to_string())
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
        Ok(sqlx::query_scalar("SELECT value FROM settings WHERE owner_id = $1 AND key = 'agent_profiles'")
            .bind(self.db.owner.to_string())
            .fetch_optional(&self.db.pool)
            .await?)
    }

    async fn load_agents(&self) -> Result<(AgentProfiles, String)> {
        let raw = match self.agent_snapshot().await? {
            Some(raw) => raw,
            None => self.initialize_agents().await?,
        };
        Ok((Self::decode_agents(&raw)?, raw))
    }

    // Diagnostics must not initialize or migrate settings on a GET.
    pub(crate) async fn saved_agents(&self) -> Result<Option<AgentProfiles>> {
        self.agent_snapshot().await?.as_deref().map(Self::decode_agents).transpose()
    }

    fn decode_agents(raw: &str) -> Result<AgentProfiles> {
        let mut profiles = serde_json::from_str(raw)?;
        validate(&profiles)?;
        normalize(&mut profiles);
        Ok(profiles)
    }

    pub async fn agent_profiles(&self) -> Result<AgentProfiles> {
        Ok(self.load_agents().await?.0)
    }

    pub async fn set_agent_profiles(&self, mut value: AgentProfiles) -> Result<AgentProfiles> {
        for agent in &value.agents {
            crate::policy::validate_capsule_rules(&agent.permissions)?;
        }
        validate(&value)?;
        let (current, raw) = self.load_agents().await?;
        ensure!(value.revision == current.revision, AgentRevisionConflict);
        keep_omitted(&mut value, &current);
        always_on(&mut value);
        value.revision = current.revision.checked_add(1).context("Agent revision exhausted")?;
        // Compare the exact text read, not a reserialization. This is a CAS
        // even across independent Store handles on either database backend.
        let result = sqlx::query(
            "UPDATE settings SET value = $1 WHERE owner_id = $3 AND key = 'agent_profiles' AND value = $2",
        )
        .bind(serde_json::to_string(&value)?)
        .bind(raw)
        .bind(self.db.owner.to_string())
        .execute(&self.db.pool)
        .await?;
        ensure!(result.rows_affected() == 1, AgentRevisionConflict);
        self.db.changed("instructions");
        Ok(value)
    }

    #[cfg(test)]
    pub async fn instructions(&self) -> Result<Instructions> {
        let profiles = self.agent_profiles().await?;
        Ok(profiles.instructions(profiles.resolve(None)))
    }

    #[cfg(test)]
    pub async fn set_instructions(&self, value: &Instructions) -> Result<()> {
        let mut profiles = self.agent_profiles().await?;
        if profiles.instructions(profiles.resolve(None)) != *value {
            let agent = profiles
                .agents
                .iter_mut()
                .find(|a| a.id == profiles.default_id)
                .context("Missing default agent")?;
            agent.inherit_instructions = Some(false);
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
        let name = self.agent_profiles().await?.resolve(None).name.clone();
        self.edit_agent_instructions(Some(&name), revision, edit).await
    }

    /// Edits the global text, or the own text of a named agent that uses it.
    /// Only the user decides whether an agent inherits.
    pub async fn edit_agent_instructions(
        &self,
        agent: Option<&str>,
        revision: &str,
        edit: impl FnOnce(&mut Instructions) -> Result<()>,
    ) -> Result<Instructions> {
        let mut profiles = self.agent_profiles().await?;
        let target = agent.map(|name| named_agent(&profiles, name).cloned()).transpose()?;
        let mut value = match &target {
            Some(agent) => {
                ensure!(
                    !agent.inherits(),
                    "This agent uses the global instructions; edit scope global. Only the user can give it its own, in Settings"
                );
                agent.own_instructions()
            }
            None => profiles.global_instructions.clone().unwrap_or_default(),
        };
        ensure!(value.agent_edit, "The user has not allowed agents to edit these instructions");
        ensure!(
            super::instructions_revision(&value.content) == revision,
            "Instructions changed since they were read; call agent_read again"
        );
        edit(&mut value)?;
        if let Some(target) = target {
            let agent = profiles.agents.iter_mut().find(|a| a.id == target.id).context("Agent removed")?;
            agent.instructions.clone_from(&value.content);
        } else {
            profiles.global_instructions = Some(value.clone());
        }
        self.set_agent_profiles(profiles).await?;
        Ok(value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::Db;
    use unum_proto::agents::AgentModel;
    use unum_proto::policy::Decision;

    #[tokio::test]
    async fn legacy_instructions_and_profile_revisions_are_owner_local() -> Result<()> {
        let primary = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let other = primary.scoped(Uuid::new_v4());
        sqlx::query("INSERT INTO accounts(id,email,display_name,role,status) VALUES($1,'b@example.org','B','user','active')")
            .bind(other.db.owner.to_string()).execute(&other.db.pool).await?;
        primary
            .put("instructions", &Instructions { content: "private".into(), ..Default::default() })
            .await?;
        let initial = other.agent_profiles().await?;
        assert_ne!(other.instructions().await?.content, "private");
        assert_eq!(primary.instructions().await?.content, "private");
        primary.set_agent_profiles(primary.agent_profiles().await?).await?;
        assert_eq!(other.agent_profiles().await?, initial);
        Ok(())
    }

    #[tokio::test]
    async fn role_migration_is_atomic_and_runs_once() -> Result<()> {
        for (switch, specialist) in [(None, false), (Some(true), true), (Some(false), true)] {
            let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
            let mut old = initial_profiles(Instructions::default());
            old.revision = 7;
            old.agents[0].allow_subagent = false;
            old.agents[0].description.clear();
            old.agents[0].instructions = "keep".into();
            if specialist {
                old.agents.push(AgentProfile {
                    id: Uuid::new_v4(),
                    name: "Reviewer".into(),
                    description: "Reviews".into(),
                    allow_subagent: true,
                    ..old.agents[0].clone()
                });
            }
            store.put("agents", &old).await?;
            if let Some(enabled) = switch {
                store
                    .put("features", &serde_json::json!({"notes":"read", "subagents":{"enabled":enabled}}))
                    .await?;
            }
            let mut saved = store.agent_profiles().await?;
            assert_eq!(saved.revision, 8);
            assert_eq!(saved.default_id, old.default_id);
            assert_eq!(saved.resolve(None).instructions, "keep");
            assert_eq!(saved.resolve(None).allow_subagent, !specialist);
            if specialist {
                assert_eq!(saved.agents[1].allow_subagent, switch.unwrap());
                assert_eq!(saved.agents[1].description, "Reviews");
                assert_eq!(
                    store.get::<serde_json::Value>("features").await?,
                    Some(serde_json::json!({"notes":"read"}))
                );
            }
            assert!(store.get::<AgentProfiles>("agents").await?.is_none());
            for profile in &mut saved.agents {
                profile.allow_subagent = false;
            }
            let saved = store.set_agent_profiles(saved).await?;
            assert_eq!(Store::new(store.db.clone()).agent_profiles().await?, saved);
        }
        Ok(())
    }

    #[tokio::test]
    async fn initial_roles_respect_explicit_opt_out_before_profiles_existed() -> Result<()> {
        for enabled in [true, false] {
            let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
            if !enabled {
                store
                    .put("features", &serde_json::json!({"notes":"off", "subagents":{"enabled":false}}))
                    .await?;
            }
            let profiles = store.agent_profiles().await?;
            assert_eq!(profiles.agents.len(), 1);
            assert_eq!(profiles.resolve(None).name, "Unum");
            assert_eq!(profiles.resolve(None).allow_subagent, enabled);
            assert!(!profiles.resolve(None).description.is_empty());
        }
        Ok(())
    }

    #[tokio::test]
    async fn migration_preserves_disabled_content_and_edit_consent_once() -> Result<()> {
        for (legacy, editable) in [
            (r#"{"enabled":false,"content":"private","agent_edit":true}"#, true),
            (r#"{"enabled":false,"content":"private"}"#, false),
        ] {
            let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
            sqlx::query("INSERT INTO settings (key,value, owner_id) VALUES ('instructions',$1, $2)")
                .bind(legacy)
                .bind(store.db.owner.to_string())
                .execute(&store.db.pool)
                .await?;
            let other = Store::new(store.db.clone());
            let (first, second) = tokio::try_join!(store.agent_profiles(), other.agent_profiles())?;
            assert_eq!(first, second);
            assert_eq!(first.agents.len(), 1);
            let instructions = first.instructions(first.resolve(None));
            assert!(!first.resolve(None).inherits());
            assert_eq!(first.global_instructions.as_ref().unwrap().content, "");
            assert_eq!(instructions.content, "private");
            assert!(!instructions.enabled);
            assert_eq!(instructions.agent_edit, editable);
            assert!(store.get::<Instructions>("instructions").await?.is_none());
            assert_eq!(store.agent_profiles().await?, first);
        }
        Ok(())
    }

    #[tokio::test]
    async fn invalid_legacy_data_rolls_back() -> Result<()> {
        let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let previous = serde_json::json!({"notes":"read", "subagents":{"enabled":false}});
        store.put("features", &previous).await?;
        store.put("instructions", &"not instructions").await?;
        assert!(store.agent_profiles().await.is_err());
        assert!(store.agent_snapshot().await?.is_none());
        assert_eq!(store.get::<serde_json::Value>("features").await?, Some(previous));
        assert_eq!(store.get::<String>("instructions").await?.as_deref(), Some("not instructions"));
        Ok(())
    }

    #[tokio::test]
    async fn saved_overrides_and_inheritance_stay_distinct_across_reopens() -> Result<()> {
        use crate::policy::{apply_agent, decide};
        let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let key = "env_list";
        let mut global = store.policy().await?;
        global.rules.insert(key.into(), Decision::Deny);
        let saved_global = store.set_policy(global).await?;
        for value in [Some(Decision::Auto), Some(Decision::Ask), None] {
            let mut profiles = store.agent_profiles().await?;
            let rules = &mut profiles.agents[0].permissions;
            if let Some(d) = value {
                rules.insert(key.into(), d);
            } else {
                rules.remove(key);
            }
            store.set_agent_profiles(profiles).await?;
            let reopened = Store::new(store.db.clone());
            let mut effective = reopened.policy().await?;
            assert_eq!(effective, saved_global);
            let profiles = reopened.agent_profiles().await?;
            let rules = &profiles.resolve(None).permissions;
            assert_eq!(rules.get(key).copied(), value);
            apply_agent(&mut effective, rules);
            assert_eq!(
                decide(&effective, key, None, false, &serde_json::Value::Null),
                value.unwrap_or(Decision::Deny)
            );
            assert_eq!(serde_json::to_value(&effective)?, serde_json::to_value(&saved_global)?);
        }
        Ok(())
    }

    #[tokio::test]
    async fn profiles_round_trip_switch_default_and_delete() -> Result<()> {
        let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let mut profiles = store.agent_profiles().await?;
        let original = profiles.default_id;
        let mut second = profiles.resolve(None).clone();
        second.id = Uuid::new_v4();
        second.name = "Reviewer".into();
        second.description = "Review patches".into();
        second.instructions = "한국어".into();
        second.model = Some(AgentModel {
            provider: Uuid::new_v4(),
            model: "review".into(),
            effort: Some("high".into()),
        });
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

    /// A collection as written before global instructions existed.
    async fn put_legacy(store: &Store, value: &AgentProfiles) -> Result<()> {
        let mut old = value.clone();
        old.global_instructions = None;
        old.agents.iter_mut().for_each(|a| a.inherit_instructions = None);
        store.put("agent_profiles", &old).await
    }

    fn named(base: &AgentProfile, name: &str, text: &str) -> AgentProfile {
        AgentProfile { id: Uuid::new_v4(), name: name.into(), instructions: text.into(), ..base.clone() }
    }

    #[tokio::test]
    async fn existing_profiles_keep_their_effective_instructions() -> Result<()> {
        let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let mut old = initial_profiles(Instructions { content: "shared".into(), ..Default::default() });
        let base = old.agents[0].clone();
        old.agents.push(named(&base, "Same", "shared"));
        old.agents.push(named(&base, "Other", "different"));
        old.agents.push(named(&base, "Empty", ""));
        old.agents.push(AgentProfile { enabled: false, ..named(&base, "Off", "shared") });
        old.agents.push(AgentProfile { agent_edit: true, ..named(&base, "Editable", "shared") });
        put_legacy(&store, &old).await?;
        let new = store.agent_profiles().await?;
        assert_eq!(new.revision, old.revision);
        assert_eq!(new.global_instructions.as_ref().unwrap().content, "shared");
        let inherits: Vec<_> = new.agents.iter().map(|a| a.inherits()).collect();
        assert_eq!(inherits, [true, true, false, false, false, true]);
        for (a, b) in old.agents.iter().zip(&new.agents) {
            assert!(same_text(&new.instructions(b), &a.own_instructions()), "{}", a.name);
        }
        // Reading is stable, and later default changes do not move the global text.
        let mut saved = store.set_agent_profiles(new).await?;
        saved.default_id = saved.agents[2].id;
        let saved = store.set_agent_profiles(saved).await?;
        assert_eq!(saved.global_instructions.as_ref().unwrap().content, "shared");
        assert_eq!(store.agent_profiles().await?, saved);
        Ok(())
    }

    #[tokio::test]
    async fn older_clients_neither_erase_nor_silently_lose_instructions() -> Result<()> {
        let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let mut value = store.agent_profiles().await?;
        value.global_instructions.as_mut().unwrap().content = "global".into();
        let saved = store.set_agent_profiles(value).await?;
        let strip = |mut v: AgentProfiles| {
            v.global_instructions = None;
            v.agents.iter_mut().for_each(|a| a.inherit_instructions = None);
            v
        };
        let mut old = strip(saved.clone());
        old.agents[0].description = "Renamed role".into();
        let saved = store.set_agent_profiles(old).await?;
        assert_eq!(saved.instructions(saved.resolve(None)).content, "global");
        let mut old = strip(saved);
        old.agents[0].instructions = "typed in an old client".into();
        let saved = store.set_agent_profiles(old).await?;
        assert_eq!(saved.global_instructions.as_ref().unwrap().content, "global");
        assert_eq!(saved.instructions(saved.resolve(None)).content, "typed in an old client");
        Ok(())
    }

    #[tokio::test]
    async fn edits_reach_the_global_text_or_any_named_agent() -> Result<()> {
        use crate::store::instructions_revision as revision;
        let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let mut value = store.agent_profiles().await?;
        value.global_instructions =
            Some(Instructions { content: "global".into(), agent_edit: true, ..Default::default() });
        value.agents[0].instructions = "locked".into();
        let sibling =
            AgentProfile { enabled: false, agent_edit: true, ..named(&value.agents[0], "Reviewer", "kept") };
        value.agents.push(sibling);
        store.set_agent_profiles(value).await?;
        let set = |text: &'static str| {
            move |v: &mut Instructions| {
                v.content = text.into();
                Ok(())
            }
        };
        store.edit_agent_instructions(None, &revision("global"), set("both")).await?;
        let value = store.agent_profiles().await?;
        assert!(value.agents.iter().all(|a| value.instructions(a).content == "both"));
        assert!(store.edit_agent_instructions(Some("missing"), &revision(""), set("x")).await.is_err());
        // An unused text is out of reach, even with its switch on, and inheritance stays.
        assert!(store.edit_agent_instructions(Some("Reviewer"), &revision("kept"), set("x")).await.is_err());
        assert_eq!(store.agent_profiles().await?, value);
        let mut value = value;
        for agent in &mut value.agents {
            agent.inherit_instructions = Some(false);
            agent.enabled = true;
        }
        store.set_agent_profiles(value).await?;
        store.edit_agent_instructions(Some("reviewer "), &revision("kept"), set("own")).await?;
        let value = store.agent_profiles().await?;
        assert_eq!(value.instructions(&value.agents[0]).content, "locked");
        let own = value.instructions(&value.agents[1]);
        assert!(own.enabled && own.content == "own");
        // Each text has its own switch, whichever agent asks.
        assert!(store.edit_agent_instructions(Some("Unum"), &revision("locked"), set("x")).await.is_err());
        let mut value = value;
        value.global_instructions.as_mut().unwrap().agent_edit = false;
        store.set_agent_profiles(value).await?;
        assert!(store.edit_agent_instructions(None, &revision("both"), set("x")).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn concurrent_writers_have_exactly_one_winner() -> Result<()> {
        let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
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
        let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let initial = store.agent_profiles().await?;
        let invalid: &[fn(&mut AgentProfiles)] = &[
            |p| p.agents.clear(),
            |p| p.default_id = Uuid::new_v4(),
            |p| p.agents.push(p.agents[0].clone()),
            |p| p.agents[0].name = "   ".into(),
            |p| p.agents[0].instructions = "가".repeat(MAX_CHARS + 1),
            |p| p.global_instructions.as_mut().unwrap().content = "가".repeat(MAX_CHARS + 1),
            |p| {
                p.agents[0].permissions.insert("env*exec".into(), Decision::Auto);
            },
            |p| {
                p.agents[0].permissions.insert("".into(), Decision::Deny);
            },
            |p| {
                p.agents[0].model =
                    Some(AgentModel { provider: Uuid::new_v4(), model: "".into(), effort: None })
            },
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
