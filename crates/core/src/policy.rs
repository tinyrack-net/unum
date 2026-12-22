//! Only the server classifies actions. Model descriptions never confer permission.
use serde_json::Value;
pub use unum_proto::policy::{Decision, Mode, Policy};

pub fn rule(p: &Policy, name: &str) -> Option<Decision> {
    p.rules.get(name).copied().or_else(|| {
        p.rules
            .iter()
            .filter(|(k, _)| k.strip_suffix('*').is_some_and(|prefix| name.starts_with(prefix)))
            .max_by_key(|(k, _)| k.len())
            .map(|(_, d)| *d)
    })
}

/// Service rules are tied to the connection id, not a reusable display name.
pub fn override_for(p: &Policy, name: &str, service: Option<&str>) -> Option<Decision> {
    rule(p, service.unwrap_or(name))
}

// Never infer safety from the first word of arbitrary shell input. Only simple
// inspection commands with no expansions, redirects, scripts or stdin qualify.
pub fn inspection(args: &Value) -> bool {
    if !args["stdin"].is_null() {
        return false;
    }
    matches!(
        args["cmd"].as_str().map(str::trim),
        Some("pwd" | "uname" | "uname -a" | "uname -s" | "ls" | "ls -l" | "ls -la" | "whoami" | "date")
    )
}

pub fn decide(
    p: &Policy,
    name: &str,
    service: Option<&str>,
    read_only: bool,
    sandbox: bool,
    args: &Value,
) -> Decision {
    use Decision::*;
    // Background delegation cannot sidestep existing delegation restrictions.
    if (name == "subagent_spawn" || crate::subagents::is_control(name)) && service.is_none() {
        let parent = if name == "subagent_spawn" { "subagent_run" } else { "subagent_spawn" };
        let inherited = decide(p, parent, None, false, false, args);
        return match (inherited, rule(p, name)) {
            (Deny, _) | (_, Some(Deny)) => Deny,
            (Ask, _) | (_, Some(Ask)) => Ask,
            _ => Auto,
        };
    }
    // A remembered read stops applying if the service changes its annotations.
    if read_only
        && let Some(key) = service
        && !p.rules.contains_key(key)
        && p.rules.get(&format!("read:{key}")) == Some(&Decision::Auto)
    {
        return Decision::Auto;
    }
    // Saving or capturing executable UI always requires fresh consent, even under an Auto rule.
    if matches!(name, "capsule_save" | "capsule_capture") && service.is_none() {
        return if rule(p, name) == Some(Deny) { Deny } else { Ask };
    }
    if let Some(d) = override_for(p, name, service) {
        return d;
    }
    let mode = p.mode;
    if mode == Mode::Auto
        || read_only
        || matches!(
            name,
            "ask_user"
                | "dry_run"
                | "request_credential"
                | "time_now"
                | "device_list"
                | "env_list"
                | "env_status"
                | "file_list"
                | "file_read"
                | "file_send"
                | "env_read_file"
                | "env_list_dir"
                | "notes_search"
                | "notes_read"
                | "instructions_read"
                | "capsule_preview"
                | "chats_search"
                | "chats_read"
                | "skill_read"
                | "skill_list"
                | "skill_tree"
                | "browser_request_help"
                | "browser_snapshot"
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
        "browser_click" | "browser_type" | "browser_press" => Auto,
        "env_exec" if sandbox && inspection(args) => Auto,
        "file_copy" | "env_write_file" if sandbox => Auto,
        "notes_write"
        | "skill_write"
        | "mcp_add"
        | "browser_fill_secret"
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
    fn controls_cannot_relax_delegation_policy() {
        for tool in crate::subagents::controls() {
            let name = tool.function.name;
            for parent in ["subagent_run", "subagent_spawn"] {
                let mut p = Policy::default();
                p.rules.insert(name.clone(), Decision::Auto);
                for rule in [Decision::Ask, Decision::Deny] {
                    p.rules.insert(parent.into(), rule);
                    assert_eq!(decide(&p, &name, None, false, false, &Value::Null), rule);
                }
            }
        }
    }
    #[test]
    fn device_list_is_a_read_but_respects_overrides() {
        let mut p = Policy { mode: Mode::Ask, ..Default::default() };
        let decision = |p: &Policy| decide(p, "device_list", None, false, false, &Value::Null);
        assert_eq!(decision(&p), Decision::Auto);
        p.mode = Mode::Auto;
        p.rules.insert("device_*".into(), Decision::Deny);
        assert_eq!(decision(&p), Decision::Deny);
        p.rules.insert("device_list".into(), Decision::Ask);
        assert_eq!(decision(&p), Decision::Ask);
    }

    #[test]
    fn pod_source_access_respects_denials_and_never_auto_saves_or_captures() {
        let decision = |p: &Policy, name| decide(p, name, None, false, false, &Value::Null);
        for mode in [Mode::Auto, Mode::Smart, Mode::Ask] {
            let mut p = Policy { mode, ..Default::default() };
            let expected = if mode == Mode::Auto { Decision::Auto } else { Decision::Ask };
            assert_eq!(decision(&p, "capsule_list"), expected);
            assert_eq!(decision(&p, "capsule_read"), expected);
            for name in ["capsule_save", "capsule_capture"] {
                assert_eq!(decision(&p, name), Decision::Ask);
                p.rules.insert(name.into(), Decision::Auto);
                assert_eq!(decision(&p, name), Decision::Ask);
                p.rules.insert(name.into(), Decision::Deny);
                assert_eq!(decision(&p, name), Decision::Deny);
            }
            p.rules.clear();
            p.rules.insert("capsule_*".into(), Decision::Deny);
            for name in ["capsule_list", "capsule_read", "capsule_save", "capsule_capture"] {
                assert_eq!(decision(&p, name), Decision::Deny);
            }
        }
    }
    #[test]
    fn smart_checks_target_and_effect() {
        let mut p = Policy { mode: Mode::Smart, ..Default::default() };
        for (name, cmd, sandbox, d) in [
            ("env_exec", "pwd", true, Decision::Auto),
            ("env_exec", "pwd", false, Decision::Ask),
            ("env_exec", "pwd; rm file", true, Decision::Ask),
            ("env_write_file", "", false, Decision::Ask),
            ("env_write_file", "", true, Decision::Auto),
            ("skill_delete", "", true, Decision::Ask),
            ("skill_write", "", false, Decision::Auto),
            ("mcp_add", "", false, Decision::Auto),
            ("browser_click", "", true, Decision::Auto),
            ("unknown", "", true, Decision::Ask),
        ] {
            assert_eq!(decide(&p, name, None, false, sandbox, &json!({"cmd":cmd})), d);
        }
        p.mode = Mode::Ask;
        assert_eq!(decide(&p, "skill_write", None, false, true, &Value::Null), Decision::Ask);
        assert_eq!(decide(&p, "skill_read", None, false, true, &Value::Null), Decision::Auto);
        p.mode = Mode::Auto;
        p.rules.insert("env_*".into(), Decision::Deny);
        assert_eq!(decide(&p, "env_exec", None, false, true, &Value::Null), Decision::Deny);
    }
    #[test]
    fn browser_interactions_respect_mode_and_explicit_rules() {
        for name in ["browser_click", "browser_type", "browser_press"] {
            let mut p = Policy::default();
            let decision = |p: &Policy| decide(p, name, None, false, false, &Value::Null);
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
