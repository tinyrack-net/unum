//! Only the server classifies actions. Model descriptions never confer permission.
use serde_json::Value;
use std::collections::BTreeMap;
pub use unum_proto::policy::{Decision, Mode, Policy};

mod capsule;
pub(crate) use capsule::validate_capsule_rules;
pub use capsule::{capsule_decision, capsule_tool_decision};
pub(crate) mod catalog;
#[cfg(test)]
mod inheritance;

fn strictest(a: Decision, b: Decision) -> Decision {
    use Decision::*;
    match (a, b) {
        (Deny, _) | (_, Deny) => Deny,
        (Ask, _) | (_, Ask) => Ask,
        _ => Auto,
    }
}

type Rules = BTreeMap<String, Decision>;

pub fn apply_agent(p: &mut Policy, permissions: &Rules) {
    p.agent_overrides.clone_from(permissions);
}

pub fn delegate(p: &mut Policy, permissions: &Rules) {
    // An empty parent still guards the whole global baseline.
    p.parent_guards.push(std::mem::replace(&mut p.agent_overrides, permissions.clone()));
}

fn profiles(p: &Policy) -> impl Iterator<Item = &Rules> {
    std::iter::once(&p.agent_overrides).chain(&p.parent_guards)
}

/// A revocation takes effect immediately, but a running turn must not gain
/// access by losing an explicit restriction. Keep each exception map intact.
pub fn retain_snapshot(live: &mut Policy, original: &Policy) {
    for rules in profiles(original) {
        if rules.values().any(|d| *d != Decision::Auto) && !profiles(live).any(|r| r == rules) {
            restrict(live, rules);
        }
    }
    for rules in &original.ceilings {
        restrict(live, rules);
    }
}

/// Independent restrictive boundary, not a profile or a grant.
pub fn restrict(p: &mut Policy, permissions: &BTreeMap<String, Decision>) {
    if !permissions.is_empty() && !p.ceilings.contains(permissions) {
        p.ceilings.push(permissions.clone());
    }
}

/// The predecessor tool whose rules apply until this one has its own.
fn extends(name: &str) -> Option<&'static str> {
    match name {
        "agent_read" => Some("instructions_read"),
        "browser_select" | "browser_dialog" | "browser_resolve" => Some("browser_click"),
        "browser_wait" | "browser_blockers" => Some("browser_snapshot"),
        _ => None,
    }
}

fn lookup(rules: &BTreeMap<String, Decision>, name: &str) -> Option<Decision> {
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
    rules.get(name).copied().or_else(|| longest_pattern(rules, &[name])).or_else(|| {
        // Discovery wrappers must remain usable for exact allowlist entries.
        if matches!(name, "tool_search" | "tool_execute") { None } else { rules.get("*").copied() }
    })
}

fn longest_pattern(rules: &Rules, names: &[&str]) -> Option<Decision> {
    rules
        .iter()
        .filter(|(k, _)| {
            k.as_str() != "*"
                && k.strip_suffix('*').is_some_and(|prefix| names.iter().any(|name| name.starts_with(prefix)))
        })
        .max_by_key(|(k, _)| k.len())
        .map(|(_, d)| *d)
}

fn skill_rule(rules: &Rules, group: &str, key: Option<&str>) -> Option<Decision> {
    key.and_then(|k| rules.get(k)).or_else(|| rules.get(group)).or_else(|| rules.get("skill:*")).copied()
}

/// Resource levels are independent of tool wildcards and approval modes.
pub fn skill_decision(p: &Policy, group: &str, key: Option<&str>, fallback: Decision) -> Decision {
    let global = skill_rule(&p.rules, group, key).unwrap_or(fallback);
    profiles(p).map(|r| skill_rule(r, group, key).unwrap_or(global)).fold(ceiling(p, group, key), strictest)
}

fn profile_rule(rules: &Rules, name: &str, service: Option<&str>) -> Option<Decision> {
    let Some(id) = service else { return lookup(rules, name) };
    // Prefer connection rules. Older profiles used a bare server key or
    // the advertised name. Neither changes the saved global service lookup.
    rules
        .get(id)
        .copied()
        .or_else(|| longest_pattern(rules, &[id]))
        .or_else(|| id.rsplit_once(':').and_then(|(server, _)| rules.get(server)).copied())
        .or_else(|| rules.get(name).copied())
        .or_else(|| longest_pattern(rules, &[name]))
        .or_else(|| rules.get("*").copied())
}

/// An explicit profile rule or mandatory ceiling cannot be remembered away.
pub fn agent_scoped(p: &Policy, name: &str, service: Option<&str>) -> bool {
    profiles(p).chain(&p.ceilings).any(|r| profile_rule(r, name, service).is_some())
        || (service.is_none()
            && matches!(name, "file_edit" | "file_preview")
            && agent_scoped(p, "file_read", None))
}

fn ceiling(p: &Policy, name: &str, service: Option<&str>) -> Decision {
    p.ceilings
        .iter()
        .filter_map(|r| {
            if name.starts_with("skill:") {
                skill_rule(r, name, service)
            } else {
                profile_rule(r, name, service)
            }
        })
        .fold(Decision::Auto, strictest)
}

pub fn rule(p: &Policy, name: &str) -> Option<Decision> {
    override_for(p, name, None)
}

/// Apply a blocking mode before intersecting independently resolved profiles.
/// A child allow cannot lift a parent that inherited Block. Search/dispatch
/// remain available only as wrappers around tools allowed by the catalog.
fn resolve(p: &Policy, name: &str, service: Option<&str>, global: Option<Decision>) -> Option<Decision> {
    use Decision::*;
    // A parent with no explicit decision can still be followed by a Deny.
    // Do not short-circuit on None: it is a fallback, not a failed lookup.
    let global = global.or_else(|| {
        (p.mode == Mode::Deny && !matches!(name, "tool_search" | "tool_execute")).then_some(Deny)
    });
    let mut resolved = Some(ceiling(p, name, service));
    for rules in profiles(p) {
        resolved = match (resolved, profile_rule(rules, name, service).or(global)) {
            (Some(Deny), _) | (_, Some(Deny)) => return Some(Deny),
            (Some(Ask), _) | (_, Some(Ask)) => Some(Ask),
            (Some(Auto), Some(Auto)) => Some(Auto),
            _ => None,
        };
    }
    resolved
}

pub fn override_for(p: &Policy, name: &str, service: Option<&str>) -> Option<Decision> {
    resolve(p, name, service, lookup(&p.rules, service.unwrap_or(name)))
}

/// Closed list: no effectful, browser, script, or argument-dependent tools.
pub(crate) fn rememberable_builtin(name: &str) -> bool {
    matches!(name, "device_list" | "time_now" | "env_list" | "skill_read" | "skill_list" | "skill_tree")
}

pub fn decide(p: &Policy, name: &str, service: Option<&str>, read_only: bool, args: &Value) -> Decision {
    use Decision::*;
    // A control requires spawn, which itself requires run. Without a rule
    // for the derived action it inherits the prerequisite's classification.
    if service.is_none() && (name == "subagent_spawn" || crate::subagents::is_control(name)) {
        let parent = if name == "subagent_spawn" { "subagent_run" } else { "subagent_spawn" };
        return strictest(decide(p, parent, None, false, args), rule(p, name).unwrap_or(Auto));
    }
    let mut global = lookup(&p.rules, service.unwrap_or(name));
    // Remembered reads are part of the global baseline only. Reclassification,
    // an exact rule, or a group block invalidates the remembered approval.
    if read_only
        && let Some(key) = service
        && global != Some(Deny)
        && !p.rules.contains_key(key)
        && p.rules.get(&format!("read:{key}")) == Some(&Auto)
    {
        global = Some(Auto);
    }
    let result = resolve(p, name, service, global).unwrap_or_else(|| fallback(p.mode, name, read_only, args));
    // Card grants belong to one agent. Never use them for delegated calls,
    // explicit profile decisions, or a service reclassified as a write.
    if result == Ask
        && p.delegated_by.is_none()
        && p.parent_guards.is_empty()
        && service.map_or_else(|| rememberable_builtin(name), |_| read_only)
        && !agent_scoped(p, name, service)
        && p.agent_overrides.get(&format!("read:{}", service.unwrap_or(name))) == Some(&Auto)
    {
        return Auto;
    }
    if service.is_none() && matches!(name, "file_edit" | "file_preview") {
        return strictest(result, decide(p, "file_read", None, false, args));
    }
    result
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
/// even where they let the tool itself start. Every delegating profile must consent.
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

fn fallback(mode: Mode, name: &str, read_only: bool, args: &Value) -> Decision {
    use Decision::*;
    if mode == Mode::Deny && !matches!(name, "tool_search" | "tool_execute") {
        return Deny;
    }
    if mode == Mode::Auto {
        return Auto;
    }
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
    fn independent_service_restrictions_intersect_without_granting_access() {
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
        let consent = |mode, rules: &[(&str, Decision)], profile: &[(&str, Decision)]| {
            let map = |v: &[(&str, Decision)]| v.iter().map(|(k, d)| (k.to_string(), *d)).collect();
            let mut p = Policy { mode, rules: map(rules), ..Default::default() };
            apply_agent(&mut p, &map(profile));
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
                assert_eq!(consent(mode, &[], &[(tool, Decision::Ask)]), EachTime);
                assert_eq!(consent(mode, &[], &[(tool, Decision::Deny)]), Denied);
            }
        }
        assert_eq!(consent(Mode::Ask, &[], &[("*", Decision::Auto)]), Allowed);
    }

    #[test]
    fn browser_exceptions_are_resolved_within_each_layer() {
        use Decision::*;
        for tool in ["browser_dialog", "browser_resolve", "browser_blockers"] {
            let mut p = Policy { mode: Mode::Auto, ..Default::default() };
            assert_eq!(browser_consent(&p, tool), Auto);
            p.rules.insert(tool.into(), Ask);
            apply_agent(&mut p, &BTreeMap::from([("*".into(), Deny), (tool.into(), Auto)]));
            assert_eq!(browser_consent(&p, tool), Auto);
            p.rules.insert(tool.into(), Deny);
            assert_eq!(browser_consent(&p, tool), Auto);
            p.rules.clear();
            assert_eq!(browser_consent(&p, tool), Auto);
            apply_agent(&mut p, &BTreeMap::from([("browser_*".into(), Ask)]));
            assert_eq!(browser_consent(&p, tool), Ask);
        }
    }

    #[test]
    fn browser_effects_follow_mode_rules_and_profiles() {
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
            for (mode, expected) in
                [(Mode::Auto, Auto), (Mode::Smart, Ask), (Mode::Ask, Ask), (Mode::Deny, Deny)]
            {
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
                apply_agent(&mut p, &BTreeMap::from([(key.into(), Ask)]));
                assert_eq!(browser_consent(&p, key), Ask);
                apply_agent(&mut p, &BTreeMap::from([("browser_*".into(), Deny)]));
                assert_eq!(browser_consent(&p, key), Deny);
            }
        }
        let mut p = Policy { mode: Mode::Smart, ..Default::default() };
        apply_agent(&mut p, &BTreeMap::from([("browser_click".into(), Auto)]));
        assert_eq!(browser_consent(&p, "browser_click"), Auto);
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
                        let mut scoped = Policy { mode, ..Default::default() };
                        apply_agent(&mut scoped, &p.rules);
                        same(&scoped);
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
    fn profile_allowlist_replaces_global_rules() {
        use Decision::*;
        let mut p = Policy::default();
        let limits = BTreeMap::from([
            ("*".into(), Deny),
            ("env_list".into(), Auto),
            ("service:1:read".into(), Auto),
            ("skill:*".into(), Deny),
            ("skill:1".into(), Auto),
        ]);
        apply_agent(&mut p, &limits);
        assert_eq!(rule(&p, "env_exec"), Some(Deny));
        assert_eq!(rule(&p, "env_list"), Some(Auto));
        assert_eq!(override_for(&p, "mcp__a__read", Some("service:1:read")), Some(Auto));
        assert_eq!(skill_decision(&p, "skill:user:*", Some("skill:1"), Ask), Auto);
        assert_eq!(skill_decision(&p, "skill:user:*", Some("skill:2"), Auto), Deny);
        p.rules.insert("env_list".into(), Ask);
        assert_eq!(rule(&p, "env_list"), Some(Auto));
        delegate(&mut p, &BTreeMap::from([("env_*".into(), Deny)]));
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
