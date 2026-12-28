//! Only the server classifies actions. Model descriptions never confer permission.
use serde_json::Value;
use std::collections::BTreeMap;
pub use unum_proto::policy::{Decision, Mode, Policy};

pub(crate) mod catalog;

fn strictest(a: Decision, b: Decision) -> Decision {
    use Decision::*;
    match (a, b) {
        (Deny, _) | (_, Deny) => Deny,
        (Ask, _) | (_, Ask) => Ask,
        _ => Auto,
    }
}

/// Resolve exceptions within ONE profile before intersecting independent limits.
/// Auto means no extra restriction here, never an authorization. Never merge
/// maps: a worker's exact exception cannot relax its parent's wildcard.
pub fn restrict(p: &mut Policy, permissions: &BTreeMap<String, Decision>) {
    if !permissions.is_empty() && !p.ceilings.contains(permissions) {
        p.ceilings.push(permissions.clone());
    }
}

/// The browser tool whose rules apply until this one has its own.
fn extends(name: &str) -> Option<&'static str> {
    match name {
        "browser_select" | "browser_dialog" | "browser_resolve" => Some("browser_click"),
        "browser_wait" | "browser_blockers" => Some("browser_snapshot"),
        _ => None,
    }
}

fn lookup(rules: &BTreeMap<String, Decision>, name: &str) -> Option<Decision> {
    // It replaced instructions_read: saved rules for that tool or its group still hold.
    if name == "agent_read" && !rules.contains_key(name) {
        return lookup(rules, "instructions_read");
    }
    // Rules saved for the tool each one extends still hold: a blocked click
    // must not become possible as a selection.
    if let Some(base) = extends(name)
        && !rules.contains_key(name)
        // A pattern written for this tool alone is more specific.
        && !rules.keys().any(|k| {
            k.strip_suffix('*').is_some_and(|prefix| name.starts_with(prefix) && !base.starts_with(prefix))
        })
    {
        return lookup(rules, base);
    }
    rules.get(name).copied().or_else(|| {
        rules
            .iter()
            .filter(|(k, _)| {
                if k.as_str() == "*" && matches!(name, "tool_search" | "tool_execute") {
                    return false;
                }
                k.strip_suffix('*').is_some_and(|prefix| name.starts_with(prefix))
            })
            .max_by_key(|(k, _)| k.len())
            .map(|(_, d)| *d)
    })
}

pub fn ceiling(p: &Policy, name: &str, service: Option<&str>) -> Decision {
    use Decision::Auto;
    p.ceilings
        .iter()
        .map(|rules| {
            if name.starts_with("skill:") {
                // Skill resource defaults are independent of the tool wildcard.
                return service
                    .and_then(|key| rules.get(key))
                    .or_else(|| rules.get(name))
                    .or_else(|| rules.get("skill:*"))
                    .copied()
                    .unwrap_or(Auto);
            }
            let Some(id) = service else { return lookup(rules, name).unwrap_or(Auto) };
            // Old profiles also used the bare server key, or the model-facing
            // name. These independent limits must still hold after migration.
            let server = id.rsplit_once(':').and_then(|(server, _)| rules.get(server)).copied();
            let alias = rules
                .iter()
                .filter(|(k, _)| {
                    k.as_str() != "*"
                        && (k.as_str() == name
                            || k.strip_suffix('*').is_some_and(|prefix| name.starts_with(prefix)))
                })
                .map(|(_, d)| *d)
                .fold(Auto, strictest);
            strictest(strictest(server.unwrap_or(Auto), alias), lookup(rules, id).unwrap_or(Auto))
        })
        .fold(Auto, strictest)
}

pub fn rule(p: &Policy, name: &str) -> Option<Decision> {
    let base = global_rule(p, name);
    match ceiling(p, name, None) {
        Decision::Auto => base,
        cap => Some(strictest(base.unwrap_or(Decision::Auto), cap)),
    }
}

fn global_rule(p: &Policy, name: &str) -> Option<Decision> {
    lookup(&p.rules, name)
}

/// Service rules are tied to the connection id, not a reusable display name.
pub fn override_for(p: &Policy, name: &str, service: Option<&str>) -> Option<Decision> {
    global_rule(p, service.unwrap_or(name))
}

pub fn decide(p: &Policy, name: &str, service: Option<&str>, read_only: bool, args: &Value) -> Decision {
    let mut cap = ceiling(p, name, service);
    if service.is_none() && (name == "subagent_spawn" || crate::subagents::is_control(name)) {
        cap = strictest(cap, ceiling(p, "subagent_run", None));
        cap = strictest(cap, ceiling(p, "subagent_spawn", None));
    }
    // Deriving a copy or a screenshot must not bypass a Files read restriction.
    if service.is_none() && matches!(name, "file_edit" | "file_preview") {
        cap = strictest(cap, decide(p, "file_read", None, false, args));
    }
    strictest(cap, global_decision(p, name, service, read_only, args))
}

/// Whether running agent-written HTML needs a prompt. Auto requires the owner's
/// own setting: Allow all, or a rule that allows the tool. Modes that merely
/// classify a static preview as harmless do not cover its scripts.
pub(crate) fn script_consent(p: &Policy, args: &Value) -> ScriptConsent {
    match decide(p, "file_preview", None, false, args) {
        Decision::Deny => ScriptConsent::Denied,
        Decision::Ask => ScriptConsent::EachTime,
        Decision::Auto => match override_for(p, "file_preview", None) {
            Some(Decision::Auto) => ScriptConsent::Allowed,
            None if p.mode == Mode::Auto => ScriptConsent::Allowed,
            _ => ScriptConsent::OncePerChat,
        },
    }
}

/// Whether a browser effect needs its own confirmation. Only the owner's Allow
/// all mode or an allowing rule is standing consent; other modes keep asking,
/// even where they let the tool itself start. Agent profiles can only tighten.
pub(crate) fn browser_consent(p: &Policy, key: &str) -> Decision {
    match decide(p, key, None, false, &Value::Null) {
        Decision::Auto if override_for(p, key, None) != Some(Decision::Auto) && p.mode != Mode::Auto => {
            Decision::Ask
        }
        decision => decision,
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ScriptConsent {
    Allowed,
    OncePerChat,
    EachTime,
    Denied,
}

pub(crate) fn global_decision(
    p: &Policy,
    name: &str,
    service: Option<&str>,
    read_only: bool,
    args: &Value,
) -> Decision {
    use Decision::*;
    // Background delegation cannot sidestep existing delegation restrictions.
    if (name == "subagent_spawn" || crate::subagents::is_control(name)) && service.is_none() {
        let parent = if name == "subagent_spawn" { "subagent_run" } else { "subagent_spawn" };
        let inherited = global_decision(p, parent, None, false, args);
        return match (inherited, global_rule(p, name)) {
            (Deny, _) | (_, Some(Deny)) => Deny,
            (Ask, _) | (_, Some(Ask)) => Ask,
            _ => Auto,
        };
    }
    // A remembered read stops applying if the service changes its annotations.
    if read_only
        && let Some(key) = service
        && override_for(p, name, service) != Some(Deny)
        && !p.rules.contains_key(key)
        && p.rules.get(&format!("read:{key}")) == Some(&Decision::Auto)
    {
        return Decision::Auto;
    }
    if let Some(d) = override_for(p, name, service) {
        return d;
    }
    if p.mode == Mode::Auto {
        return Auto;
    }
    let mode = p.mode;
    if read_only
        || matches!(
            name,
            "subagent_notify"
                | "tool_search"
                | "tool_execute"
                | "goal_create"
                | "goal_update"
                | "goal_get"
                | "goal_control"
                | "ask_user"
                | "dry_run"
                | "request_credential"
                | "time_now"
                | "device_list"
                | "env_list"
                | "file_list"
                | "file_search"
                | "file_read"
                | "file_write"
                | "file_edit"
                | "file_preview"
                | "file_send"
                | "notes_search"
                | "notes_read"
                | "agent_read"
                | "capsule_preview"
                | "chats_search"
                | "chats_read"
                | "skill_read"
                | "skill_list"
                | "skill_tree"
                | "browser_request_help"
                | "browser_tabs"
                | "browser_blockers"
                | "browser_snapshot"
                | "browser_wait"
                | "browser_screenshot"
                | "browser_scroll"
                | "browser_back"
                | "browser_close"
                | "browser_open"
        )
    {
        return Auto;
    }
    if mode == Mode::Ask {
        return Ask;
    }
    match name {
        "capsule_list" | "capsule_info" | "capsule_read" | "capsule_validate" | "capsule_create" => Auto,
        "capsule_save" if args["revision"].as_i64() == Some(0) => Auto,
        "browser_click" | "browser_select" | "browser_resolve" | "browser_dialog" | "browser_type"
        | "browser_press" => Auto,
        "notes_write"
        | "skill_write"
        | "mcp_add"
        | "browser_fill_secret"
        | "browser_popup"
        | "browser_upload"
        | "browser_download"
        | "browser_enter_code"
        | "device_location" => Auto,
        _ => Ask,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn ceilings_survive_auto_remembered_reads_and_nested_delegation() {
        use Decision::*;
        let mut p = Policy::default();
        p.rules.insert("read:service:123:buy".into(), Auto);
        p.rules.insert("env_exec".into(), Deny);
        restrict(
            &mut p,
            &BTreeMap::from([
                ("service:123:*".into(), Ask),
                ("env_*".into(), Ask),
                ("subagent_run".into(), Ask),
            ]),
        );
        let check = |p: &Policy, n: &str, k: Option<&str>| decide(p, n, k, true, &Value::Null);
        assert_eq!(check(&p, "mcp__shop__buy", Some("service:123:buy")), Ask);
        p.rules.insert("service:123:*".into(), Deny);
        assert_eq!(check(&p, "mcp__shop__buy", Some("service:123:buy")), Deny);
        p.rules.remove("service:123:*");
        assert_eq!(check(&p, "env_exec", None), Deny);
        assert_eq!(check(&p, "subagent_wait", None), Ask);
        restrict(
            &mut p,
            &BTreeMap::from([
                ("mcp__shop__buy".into(), Deny),
                ("env_list".into(), Auto),
                ("subagent_spawn".into(), Deny),
            ]),
        );
        assert_eq!(check(&p, "mcp__shop__buy", Some("service:123:buy")), Deny);
        assert_eq!(check(&p, "env_list", None), Ask);
        assert_eq!(check(&p, "subagent_wait", None), Deny);
        assert_eq!(check(&p, "subagent_run", None), Ask);
        let saved: Policy = serde_json::from_value(json!(p)).unwrap();
        assert!(saved.ceilings.is_empty());
        assert_eq!(saved.rules, p.rules);
    }
    #[test]
    fn profile_service_and_tool_rules_intersect_without_granting_global_access() {
        use Decision::*;
        for mode in [Mode::Auto, Mode::Smart, Mode::Ask] {
            let mut p = Policy { mode, ..Default::default() };
            let name = "mcp__shop__buy";
            let service = "service:123:627579";
            let decide = |p: &Policy| super::decide(p, name, Some(service), true, &Value::Null);
            restrict(&mut p, &BTreeMap::from([("service:123".into(), Ask)]));
            assert_eq!(decide(&p), Ask);
            p.rules.insert(service.into(), Deny);
            assert_eq!(decide(&p), Deny);
            p.rules.insert(service.into(), Auto);
            restrict(&mut p, &BTreeMap::from([(name.into(), Deny)]));
            restrict(&mut p, &BTreeMap::from([(name.into(), Ask)]));
            assert_eq!(decide(&p), Deny);
        }
    }
    #[test]
    fn running_files_follows_the_owners_permission() {
        use ScriptConsent::*;
        let consent = |mode, rules: &[(&str, Decision)], ceiling: &[(&str, Decision)]| {
            let map = |v: &[(&str, Decision)]| v.iter().map(|(k, d)| (k.to_string(), *d)).collect();
            let mut p = Policy { mode, rules: map(rules), ..Default::default() };
            restrict(&mut p, &map(ceiling));
            script_consent(&p, &Value::Null)
        };
        assert_eq!(consent(Mode::Auto, &[], &[]), Allowed);
        for mode in [Mode::Ask, Mode::Smart] {
            assert_eq!(consent(mode, &[], &[]), OncePerChat);
            for rule in ["*", "file_preview"] {
                assert_eq!(consent(mode, &[(rule, Decision::Auto)], &[]), Allowed);
            }
        }
        for mode in [Mode::Auto, Mode::Ask, Mode::Smart] {
            for tool in ["*", "file_preview", "file_read"] {
                assert_eq!(consent(mode, &[(tool, Decision::Ask)], &[]), EachTime);
                assert_eq!(consent(mode, &[(tool, Decision::Deny)], &[]), Denied);
                // An agent profile can only tighten the owner's setting.
                assert_eq!(consent(mode, &[], &[(tool, Decision::Ask)]), EachTime);
                assert_eq!(consent(mode, &[], &[(tool, Decision::Deny)]), Denied);
            }
        }
        assert_eq!(consent(Mode::Ask, &[], &[("*", Decision::Auto)]), OncePerChat);
    }

    #[test]
    fn browser_exceptions_are_resolved_within_each_layer() {
        use Decision::*;
        for tool in ["browser_dialog", "browser_resolve", "browser_blockers"] {
            let mut p = Policy { mode: Mode::Auto, ..Default::default() };
            assert_eq!(browser_consent(&p, tool), Auto);
            p.rules.insert(tool.into(), Ask);
            restrict(&mut p, &BTreeMap::from([("*".into(), Deny), (tool.into(), Auto)]));
            assert_eq!(browser_consent(&p, tool), Ask);
            p.rules.insert(tool.into(), Deny);
            assert_eq!(browser_consent(&p, tool), Deny);
            p.rules.clear();
            assert_eq!(browser_consent(&p, tool), Auto);
            restrict(&mut p, &BTreeMap::from([("browser_*".into(), Ask)]));
            assert_eq!(browser_consent(&p, tool), Ask);
        }
    }

    #[test]
    fn browser_effects_follow_mode_rules_and_ceilings() {
        use Decision::*;
        for key in [
            "browser_click",
            "browser_select",
            "browser_dialog",
            "browser_resolve",
            "browser_type",
            "browser_press",
            "browser_back",
            "browser_popup",
            "browser_upload",
            "browser_download",
            "browser_site",
            "browser_action_url",
            "browser_share",
            "browser_link",
        ] {
            for (mode, expected) in [(Mode::Auto, Auto), (Mode::Smart, Ask), (Mode::Ask, Ask)] {
                let mut p = Policy { mode, ..Default::default() };
                assert_eq!(browser_consent(&p, key), expected);
                for wildcard in ["*", "browser_*"] {
                    for rule in [Auto, Ask, Deny] {
                        p.rules = BTreeMap::from([(wildcard.into(), rule)]);
                        assert_eq!(browser_consent(&p, key), rule);
                    }
                }
                // An exact choice wins over its group, in both directions.
                for (group, exact) in [(Deny, Auto), (Auto, Ask), (Auto, Deny)] {
                    p.rules = BTreeMap::from([("browser_*".into(), group), (key.into(), exact)]);
                    assert_eq!(browser_consent(&p, key), exact);
                }
                p.rules = BTreeMap::from([(key.into(), Auto)]);
                restrict(&mut p, &BTreeMap::from([(key.into(), Ask)]));
                assert_eq!(browser_consent(&p, key), Ask);
                restrict(&mut p, &BTreeMap::from([("browser_*".into(), Deny)]));
                assert_eq!(browser_consent(&p, key), Deny);
            }
        }
        let mut p = Policy { mode: Mode::Smart, ..Default::default() };
        restrict(&mut p, &BTreeMap::from([("browser_click".into(), Auto)]));
        assert_eq!(browser_consent(&p, "browser_click"), Ask, "a profile never grants");
    }

    #[test]
    fn file_derivatives_respect_read_policy() {
        for tool in ["file_edit", "file_preview"] {
            for rule in [Decision::Ask, Decision::Deny] {
                let mut p = Policy::default();
                p.rules.insert(tool.into(), Decision::Auto);
                p.rules.insert("file_read".into(), rule);
                assert_eq!(decide(&p, tool, None, false, &Value::Null), rule);
            }
        }
    }

    #[test]
    fn controls_cannot_relax_delegation_policy() {
        for tool in crate::subagents::controls() {
            let name = tool.function.name;
            for mode in [Mode::Auto, Mode::Smart, Mode::Ask] {
                for target in ["subagent_run", "subagent_spawn", name.as_str()] {
                    let mut p = Policy { mode, ..Default::default() };
                    for key in ["subagent_run", "subagent_spawn", name.as_str()] {
                        p.rules.insert(key.into(), Decision::Auto);
                    }
                    for rule in [Decision::Ask, Decision::Deny] {
                        p.rules.insert(target.into(), rule);
                        let expected = rule;
                        assert_eq!(decide(&p, &name, None, false, &Value::Null), expected);
                    }
                }
            }
        }
    }
    #[test]
    fn goal_control_is_automatic_like_goal_update_and_respects_explicit_rules() {
        use Decision::*;
        for mode in [Mode::Auto, Mode::Ask, Mode::Smart] {
            let mut p = Policy { mode, ..Default::default() };
            let check = |p: &Policy| decide(p, "goal_control", None, false, &Value::Null);
            assert_eq!(check(&p), Auto);
            for rule in [Auto, Ask, Deny] {
                p.rules.insert("goal_*".into(), rule);
                assert_eq!(check(&p), rule);
            }
            p.rules.insert("goal_control".into(), Auto);
            assert_eq!(check(&p), Auto);
            restrict(&mut p, &BTreeMap::from([("goal_control".into(), Deny)]));
            assert_eq!(check(&p), Deny);
        }
    }

    #[test]
    fn device_list_is_a_read_but_respects_overrides() {
        let mut p = Policy { mode: Mode::Ask, ..Default::default() };
        let decision = |p: &Policy| decide(p, "device_list", None, false, &Value::Null);
        assert_eq!(decision(&p), Decision::Auto);
        p.mode = Mode::Auto;
        p.rules.insert("device_*".into(), Decision::Deny);
        assert_eq!(decision(&p), Decision::Deny);
        p.rules.insert("device_list".into(), Decision::Ask);
        assert_eq!(decision(&p), Decision::Ask);
    }

    #[test]
    fn explicit_asks_and_blocks_override_automatic_approval() {
        let mut p = Policy::default();
        for (name, service) in [
            ("capsule_save", None),
            ("capsule_capture", None),
            ("runtime_run", None),
            ("env_exec", None),
            ("mcp__shop__buy", Some("service:123:buy")),
        ] {
            let key = service.unwrap_or(name);
            for (rule, expected) in [(Decision::Ask, Decision::Ask), (Decision::Deny, Decision::Deny)] {
                p.rules.insert(key.into(), rule);
                assert_eq!(decide(&p, name, service, false, &Value::Null), expected);
            }
        }
    }

    #[test]
    fn smart_capsules_distinguish_creation_from_changes() {
        let mut p = Policy { mode: Mode::Smart, ..Default::default() };
        for name in [
            "capsule_list",
            "capsule_info",
            "capsule_read",
            "capsule_validate",
            "capsule_create",
            "capsule_save",
        ] {
            assert_eq!(decide(&p, name, None, false, &json!({"revision":0})), Decision::Auto);
        }
        for name in
            ["capsule_save", "capsule_edit", "capsule_delete_file", "capsule_write", "capsule_capture"]
        {
            assert_eq!(decide(&p, name, None, false, &json!({"revision":1})), Decision::Ask);
        }
        p.rules.insert("capsule_*".into(), Decision::Deny);
        assert_eq!(decide(&p, "capsule_save", None, false, &json!({"revision":0})), Decision::Deny);
    }
    #[test]
    fn smart_checks_target_and_effect() {
        let mut p = Policy { mode: Mode::Smart, ..Default::default() };
        for (name, cmd, d) in [
            ("env_exec", "pwd", Decision::Ask),
            ("env_exec", "pwd; rm file", Decision::Ask),
            ("file_copy", "", Decision::Ask),
            ("skill_delete", "", Decision::Ask),
            ("skill_write", "", Decision::Auto),
            ("mcp_add", "", Decision::Auto),
            ("browser_click", "", Decision::Auto),
            ("unknown", "", Decision::Ask),
        ] {
            assert_eq!(decide(&p, name, None, false, &json!({"cmd":cmd})), d);
        }
        p.mode = Mode::Ask;
        assert_eq!(decide(&p, "skill_write", None, false, &Value::Null), Decision::Ask);
        assert_eq!(decide(&p, "skill_read", None, false, &Value::Null), Decision::Auto);
        p.mode = Mode::Auto;
        p.rules.insert("env_*".into(), Decision::Deny);
        assert_eq!(decide(&p, "env_exec", None, false, &Value::Null), Decision::Deny);
    }
    #[test]
    fn browser_interactions_respect_mode_and_explicit_rules() {
        for name in ["browser_click", "browser_select", "browser_type", "browser_press"] {
            let mut p = Policy::default();
            let decision = |p: &Policy| decide(p, name, None, false, &Value::Null);
            assert_eq!(decision(&p), Decision::Auto);
            p.mode = Mode::Ask;
            assert_eq!(decision(&p), Decision::Ask);
            p.mode = Mode::Smart;
            p.rules.insert("browser_*".into(), Decision::Deny);
            assert_eq!(decision(&p), Decision::Deny);
            p.rules.insert(name.into(), Decision::Ask);
            assert_eq!(decision(&p), Decision::Ask);
            p.mode = Mode::Auto;
            p.rules.insert(name.into(), Decision::Deny);
            assert_eq!(decision(&p), Decision::Deny);
        }
    }
    #[test]
    fn derived_browser_tools_inherit_until_configured() {
        use Decision::*;
        for (name, base) in [
            ("browser_select", "browser_click"),
            ("browser_dialog", "browser_click"),
            ("browser_resolve", "browser_click"),
            ("browser_blockers", "browser_snapshot"),
            ("browser_wait", "browser_snapshot"),
        ] {
            let other = |d| if d == Auto { Deny } else { Auto };
            for mode in [Mode::Auto, Mode::Smart, Mode::Ask] {
                let mut p = Policy { mode, ..Default::default() };
                let same = |p: &Policy| {
                    let value = |n| decide(p, n, None, false, &Value::Null);
                    assert_eq!(value(name), value(base), "{name} {p:?}");
                    assert_eq!(browser_consent(p, name), browser_consent(p, base), "{name} {p:?}");
                };
                same(&p);
                for rule in [Auto, Ask, Deny] {
                    for key in ["*", "browser_*", base] {
                        p.rules = BTreeMap::from([(key.into(), rule)]);
                        same(&p);
                        p.rules.insert("browser_*".into(), other(rule));
                        same(&p);
                        let mut capped = Policy { mode, ..Default::default() };
                        restrict(&mut capped, &p.rules);
                        same(&capped);
                    }
                    // The owner can still set each on its own.
                    p.rules = BTreeMap::from([(base.into(), other(rule)), (name.into(), rule)]);
                    assert_eq!(decide(&p, name, None, false, &Value::Null), rule);
                    p.rules = BTreeMap::from([(base.into(), other(rule)), (format!("{name}*"), rule)]);
                    assert_eq!(decide(&p, name, None, false, &Value::Null), rule);
                }
            }
        }
    }
    #[test]
    fn profile_allowlist_is_not_a_grant() {
        use Decision::*;
        let mut p = Policy::default();
        let limits = BTreeMap::from([
            ("*".into(), Deny),
            ("env_list".into(), Auto),
            ("service:1:read".into(), Auto),
            ("skill:*".into(), Deny),
            ("skill:1".into(), Auto),
        ]);
        restrict(&mut p, &limits);
        assert_eq!(rule(&p, "env_exec"), Some(Deny));
        assert_eq!(rule(&p, "env_list"), None);
        assert_eq!(ceiling(&p, "mcp__a__read", Some("service:1:read")), Auto);
        assert_eq!(ceiling(&p, "skill:user:*", Some("skill:1")), Auto);
        assert_eq!(ceiling(&p, "skill:user:*", Some("skill:2")), Deny);
        p.rules.insert("env_list".into(), Ask);
        assert_eq!(rule(&p, "env_list"), Some(Ask));
        restrict(&mut p, &BTreeMap::from([("env_*".into(), Deny)]));
        assert_eq!(rule(&p, "env_list"), Some(Deny));
    }
    #[test]
    fn service_exceptions_use_stable_ids() {
        let mut p = Policy::default();
        p.rules.insert("service:123:*".into(), Decision::Deny);
        let name = "mcp__shop__buy";
        let key = "service:123:buy";
        assert_eq!(override_for(&p, name, Some(key)), Some(Decision::Deny));
        p.rules.insert("service:123:*".into(), Decision::Ask);
        p.rules.insert(key.into(), Decision::Auto);
        assert_eq!(override_for(&p, name, Some(key)), Some(Decision::Auto));
        assert_eq!(override_for(&p, name, Some("service:456:buy")), None);
    }
}
