use super::{Decision, Mode, Policy, Rules, lookup, profiles, strictest};
use serde_json::Value;

fn valid_action(action: &str) -> bool {
    matches!(action, "read" | "create" | "edit" | "delete" | "run" | "personal" | "credential")
}

pub(crate) fn validate_capsule_rules(rules: &Rules) -> anyhow::Result<()> {
    for key in rules.keys().filter_map(|k| k.strip_prefix("capsule:")) {
        let (action, id) = key.split_once(':').map_or((key, None), |(a, id)| (a, Some(id)));
        anyhow::ensure!(valid_action(action), "Invalid capsule action");
        if let Some(id) = id {
            anyhow::ensure!(action != "create", "Creation cannot target an existing capsule");
            crate::runtime::capsules::check_id(id)?;
        }
    }
    Ok(())
}

pub fn capsule_decision(p: &Policy, action: &str, id: Option<&str>, smart: Decision) -> Decision {
    resolve(p, None, action, id, smart)
}

/// The caller supplies the Smart classification, including any argument-dependent checks.
pub fn capsule_tool_decision(
    p: &Policy,
    name: &str,
    _args: &Value,
    action: &str,
    id: Option<&str>,
    smart: Decision,
) -> Decision {
    resolve(p, Some(name), action, id, smart)
}

fn resolve(p: &Policy, tool: Option<&str>, action: &str, id: Option<&str>, smart: Decision) -> Decision {
    if !valid_action(action) {
        return Decision::Deny;
    }
    let common = format!("capsule:{action}");
    let specific = id.filter(|_| action != "create").map(|id| format!("{common}:{id}"));
    // Legacy tool rules refine the layer default until the owner sets an action rule.
    let layer = |rules: &Rules| {
        specific.as_ref().and_then(|key| rules.get(key)).or_else(|| rules.get(&common)).copied().or_else(
            || match tool {
                Some(name) => lookup(rules, name),
                None => rules.get("*").copied(),
            },
        )
    };
    let global = layer(&p.rules).unwrap_or(match p.mode {
        Mode::Auto => Decision::Auto,
        Mode::Smart => smart,
        Mode::Ask => Decision::Ask,
        Mode::Deny => Decision::Deny,
    });
    // Each ancestor inherits the global result independently, even with an empty profile.
    profiles(p)
        .map(|rules| layer(rules).unwrap_or(global))
        .chain(p.ceilings.iter().filter_map(layer))
        .fold(Decision::Auto, strictest)
}

#[cfg(test)]
mod tests {
    use super::{Decision::*, *};
    use crate::policy::{delegate, restrict};

    #[test]
    fn action_defaults_and_layers() {
        let mut p = Policy::default();
        let check = |p: &Policy| capsule_decision(p, "run", Some("demo"), Ask);
        assert_eq!(check(&p), Auto);
        p.mode = Mode::Smart;
        assert_eq!(check(&p), Ask);
        p.mode = Mode::Deny;
        assert_eq!(check(&p), Deny);
        p.rules.insert("capsule:run".into(), Auto);
        assert_eq!(check(&p), Auto);
        p.rules.insert("capsule:run:demo".into(), Deny);
        assert_eq!(check(&p), Deny);
        assert_eq!(capsule_decision(&p, "run", Some("other"), Ask), Auto);
        p.agent_overrides.insert("*".into(), Ask);
        assert_eq!(check(&p), Ask);
        p.agent_overrides.insert("capsule:run".into(), Deny);
        assert_eq!(check(&p), Deny);
        p.agent_overrides.insert("capsule:run:demo".into(), Auto);
        assert_eq!(check(&p), Auto);
        assert_eq!(capsule_decision(&p, "run", None, Ask), Deny);
        assert_eq!(capsule_decision(&p, "credential", Some("demo"), Auto), Ask);
    }

    #[test]
    fn tool_rules_and_delegated_limits() {
        let mut p = Policy::default();
        let check =
            |p: &Policy| capsule_tool_decision(p, "capsule_edit", &Value::Null, "edit", Some("a"), Ask);
        p.rules.insert("capsule_*".into(), Deny);
        assert_eq!(check(&p), Deny);
        p.rules.insert("capsule_edit".into(), Ask);
        assert_eq!(check(&p), Ask);
        p.rules.insert("capsule:edit:a".into(), Auto);
        assert_eq!(check(&p), Auto);
        p.agent_overrides.insert("capsule_edit".into(), Deny);
        delegate(&mut p, &Rules::from([("capsule:edit:a".into(), Auto)]));
        assert_eq!(check(&p), Deny);

        let mut p = Policy::default();
        p.rules.insert("capsule:edit".into(), Ask);
        delegate(&mut p, &Rules::from([("capsule:edit:a".into(), Auto)]));
        assert_eq!(check(&p), Ask);
        restrict(&mut p, &Rules::from([("capsule:edit:a".into(), Deny)]));
        assert_eq!(check(&p), Deny);
        assert_eq!(capsule_decision(&p, "edit", Some("a"), Auto), Deny);
    }

    #[tokio::test]
    async fn both_settings_reject_invalid_capsule_keys_without_advancing_revision() -> anyhow::Result<()> {
        use crate::{db::Db, store::Store};
        let store = Store::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let global = store.policy().await?;
        let profiles = store.agent_profiles().await?;
        for key in [
            "capsule:",
            "capsule:*",
            "capsule:unknown",
            "capsule:internet",
            "capsule:browser:demo",
            "capsule:create:a",
            "capsule:read:",
            "capsule:run:a:b",
            "capsule:delete:*",
            "capsule:edit:-a",
            "capsule:personal:a.b",
        ] {
            let mut next = global.clone();
            next.rules.insert(key.into(), Auto);
            assert!(store.set_policy(next).await.is_err(), "{key}");
            let mut next = profiles.clone();
            next.agents[0].permissions.insert(key.into(), Auto);
            assert!(store.set_agent_profiles(next).await.is_err(), "{key}");
        }
        assert_eq!(store.policy().await?, global);
        assert_eq!(store.agent_profiles().await?, profiles);
        let mut next = global;
        for action in ["read", "create", "edit", "delete", "run", "personal", "credential"] {
            next.rules.insert(format!("capsule:{action}"), Ask);
            if action != "create" {
                next.rules.insert(format!("capsule:{action}:demo-1_a"), Auto);
            }
        }
        let mut agents = profiles;
        agents.agents[0].permissions = next.rules.clone();
        let saved = store.set_policy(next).await?;
        store.set_agent_profiles(agents).await?;
        assert_eq!(store.policy().await?, saved);
        assert_eq!(store.agent_profiles().await?.agents[0].permissions, saved.rules);
        Ok(())
    }
}
