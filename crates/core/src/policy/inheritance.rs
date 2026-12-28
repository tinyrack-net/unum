use super::{Decision::*, *};

fn rules(entries: &[(&str, Decision)]) -> Rules {
    entries.iter().map(|(k, d)| (k.to_string(), *d)).collect()
}

#[test]
fn each_profile_resolves_against_global_before_delegation() {
    let choices = [None, Some(Auto), Some(Ask), Some(Deny)];
    let tool = "env_exec";
    let map = |choice: Option<Decision>| choice.map(|d| rules(&[(tool, d)])).unwrap_or_default();
    let check = |p: &Policy| decide(p, tool, None, false, &Value::Null);
    for mode in [Mode::Auto, Mode::Smart, Mode::Ask, Mode::Deny] {
        for global in choices {
            let base = global.unwrap_or(match mode {
                Mode::Auto => Auto,
                Mode::Deny => Deny,
                Mode::Smart | Mode::Ask => Ask,
            });
            for parent in choices {
                let mut p = Policy { mode, rules: map(global), ..Default::default() };
                apply_agent(&mut p, &map(parent));
                assert_eq!(rule(&p, tool), parent.or(global).or((mode == Mode::Deny).then_some(Deny)));
                assert_eq!(check(&p), parent.unwrap_or(base));
                for child in choices {
                    let mut delegated = p.clone();
                    delegate(&mut delegated, &map(child));
                    let expected = strictest(parent.unwrap_or(base), child.unwrap_or(base));
                    assert_eq!(check(&delegated), expected, "{delegated:?}");
                    delegate(&mut delegated, &map(Some(Auto)));
                    assert_eq!(check(&delegated), expected);
                }
            }
        }
    }
}

#[test]
fn specificity_is_local_and_aliases_inherit_in_each_map() {
    let mut p =
        Policy { rules: rules(&[("browser_select", Deny), ("env_exec", Deny)]), ..Default::default() };
    apply_agent(&mut p, &rules(&[("*", Ask), ("browser_click", Auto), ("instructions_*", Deny)]));
    assert_eq!(browser_consent(&p, "browser_select"), Auto);
    assert_eq!(rule(&p, "agent_read"), Some(Deny));
    assert_eq!(rule(&p, "env_exec"), Some(Ask));
    apply_agent(&mut p, &rules(&[("*", Deny), ("env_*", Ask), ("env_ex*", Auto), ("env_exec", Ask)]));
    assert_eq!(rule(&p, "env_exec"), Some(Ask));
    assert_eq!(rule(&p, "env_extra"), Some(Auto));
    assert_eq!(rule(&p, "env_list"), Some(Ask));
    assert_eq!(skill_decision(&p, "skill:user:*", None, Auto), Auto);
    delegate(&mut p, &rules(&[("*", Auto)]));
    assert_eq!(rule(&p, "env_list"), Some(Ask));
    assert_eq!(skill_decision(&p, "skill:user:*", None, Ask), Ask);
}

#[test]
fn standing_consent_and_dependencies_require_both_profiles() {
    let mut p = Policy { mode: Mode::Smart, ..Default::default() };
    delegate(&mut p, &rules(&[("*", Auto)]));
    assert_eq!(browser_consent(&p, "browser_click"), Ask);
    assert_eq!(script_consent(&p, &Value::Null), ScriptConsent::OncePerChat);
    p.rules = rules(&[("file_read", Deny), ("subagent_run", Ask)]);
    assert_eq!(script_consent(&p, &Value::Null), ScriptConsent::Denied);
    assert_eq!(decide(&p, "subagent_wait", None, false, &Value::Null), Ask);
}

#[test]
fn remembered_reads_are_global_and_follow_connection_identity() {
    let key = "service:123:627579";
    let name = "mcp__shop__buy";
    let check = |p: &Policy, read| decide(p, name, Some(key), read, &Value::Null);
    let mut p = Policy {
        rules: rules(&[("service:123:*", Ask), ("read:service:123:627579", Auto)]),
        ..Default::default()
    };
    assert_eq!(check(&p, true), Auto);
    assert_eq!(check(&p, false), Ask);
    p.rules.insert(key.into(), Ask);
    assert_eq!(check(&p, true), Ask);
    p.rules.remove(key);
    p.rules.insert("service:123:*".into(), Deny);
    assert_eq!(check(&p, true), Deny);
    for legacy in ["service:123", name, "mcp__shop__*"] {
        apply_agent(&mut p, &rules(&[(legacy, Ask)]));
        assert!(agent_scoped(&p, name, Some(key)));
        assert_eq!(check(&p, true), Ask);
    }
    // Match the editor: current service rules take priority over legacy aliases.
    apply_agent(&mut p, &rules(&[(name, Auto), ("service:123", Ask), ("service:123:*", Deny)]));
    assert_eq!(check(&p, true), Deny);
    apply_agent(&mut p, &rules(&[(name, Auto), ("service:123", Ask)]));
    assert_eq!(check(&p, true), Ask);
    apply_agent(&mut p, &rules(&[("service:123:*", Deny), (key, Auto)]));
    assert_eq!(check(&p, true), Auto);
    delegate(&mut p, &Rules::new());
    assert_eq!(check(&p, true), Deny);
}

#[test]
fn dynamic_mcp_keys_do_not_survive_reconnect() {
    let name = "envmcp__pc__shop__buy";
    let key = "env_service:first:pc:1:2";
    let mut p = Policy { rules: rules(&[("env_service:*", Deny)]), ..Default::default() };
    apply_agent(&mut p, &rules(&[("env_service:*", Ask), (key, Auto)]));
    let check = |p: &Policy, k| decide(p, name, Some(k), false, &Value::Null);
    assert_eq!(check(&p, key), Auto);
    assert_eq!(check(&p, "env_service:next:pc:1:2"), Ask);
    delegate(&mut p, &rules(&[("envmcp__*", Deny)]));
    assert_eq!(check(&p, key), Deny);
}

#[test]
fn snapshot_rechecks_do_not_accumulate_or_persist_guards() {
    let mut p = Policy { agent_revision: 7, ..Default::default() };
    apply_agent(&mut p, &rules(&[("env_*", Deny), ("env_list", Auto)]));
    delegate(&mut p, &rules(&[("file_*", Ask)]));
    restrict(&mut p, &rules(&[("browser_click", Ask)]));
    let mut same = p.clone();
    retain_snapshot(&mut same, &p);
    assert_eq!(same, p);
    assert_eq!(serde_json::to_value(&p).unwrap(), serde_json::to_value(Policy::default()).unwrap());
    let mut live = Policy::default();
    retain_snapshot(&mut live, &p);
    retain_snapshot(&mut live, &p);
    assert_eq!(live.ceilings.len(), 3);
    assert!(agent_scoped(&live, "env_exec", None));
    assert_eq!(rule(&live, "env_exec"), Some(Deny));
    assert_eq!(rule(&live, "env_list"), None);
    assert_eq!(rule(&live, "file_list"), Some(Ask));
    assert_eq!(browser_consent(&live, "browser_select"), Ask);
}
