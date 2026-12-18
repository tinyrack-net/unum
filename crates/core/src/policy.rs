//! Only the server classifies actions. Model descriptions never confer permission.
pub use agent_proto::policy::{Decision, Mode, Policy};
use serde_json::Value;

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
/// Keep matching old exact names and prefix rules, including explicit denies.
pub fn override_for(p: &Policy, name: &str, service: Option<&str>) -> Option<Decision> {
    let Some(key) = service else { return rule(p, name) };
    p.rules.get(key).or_else(|| p.rules.get(name)).copied().or_else(|| rule(p, key)).or_else(|| rule(p, name))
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
    // A remembered read stops applying if the service changes its annotations.
    if read_only
        && let Some(key) = service
        && !p.rules.contains_key(key)
        && p.rules.get(&format!("read:{key}")) == Some(&Decision::Auto)
    {
        return Decision::Auto;
    }
    if let Some(d) = override_for(p, name, service) {
        return d;
    }
    let Some(mode) = p.mode else { return if read_only { Auto } else { p.default } };
    if mode == Mode::Auto
        || read_only
        || matches!(
            name,
            "ask_user"
                | "dry_run"
                | "request_credential"
                | "env_list"
                | "env_status"
                | "env_read_file"
                | "env_list_dir"
                | "notes_search"
                | "notes_read"
                | "skill_read"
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
        "env_write_file" | "skill_install" if sandbox => Auto,
        "notes_write" | "skill_write" | "mcp_add" | "browser_login" | "device_location" => Auto,
        _ => Ask,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn smart_checks_target_and_effect() {
        let mut p = Policy { mode: Some(Mode::Smart), ..Default::default() };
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
        p.mode = Some(Mode::Ask);
        assert_eq!(decide(&p, "skill_write", None, false, true, &Value::Null), Decision::Ask);
        assert_eq!(decide(&p, "skill_read", None, false, true, &Value::Null), Decision::Auto);
        p.mode = Some(Mode::Auto);
        p.rules.insert("env_*".into(), Decision::Deny);
        assert_eq!(decide(&p, "env_exec", None, false, true, &Value::Null), Decision::Deny);
    }
    #[test]
    fn browser_interactions_respect_mode_and_explicit_rules() {
        for name in ["browser_click", "browser_type", "browser_press"] {
            let mut p = Policy::default();
            let decision = |p: &Policy| decide(p, name, None, false, false, &Value::Null);
            assert_eq!(decision(&p), Decision::Auto);
            p.mode = Some(Mode::Ask);
            assert_eq!(decision(&p), Decision::Ask);
            p.mode = Some(Mode::Smart);
            p.rules.insert("browser_*".into(), Decision::Deny);
            assert_eq!(decision(&p), Decision::Deny);
            p.rules.insert(name.into(), Decision::Ask);
            assert_eq!(decision(&p), Decision::Ask);
            p.mode = Some(Mode::Auto);
            p.rules.insert(name.into(), Decision::Deny);
            assert_eq!(decision(&p), Decision::Deny);
        }
    }
    #[test]
    fn old_rules_and_service_exceptions() {
        let mut p: Policy = serde_json::from_value(
            json!({"default":"deny","rules":{"mcp__*":"ask","mcp__shop__*":"deny","mcp__shop__get":"auto"}}),
        )
        .unwrap();
        assert_eq!(decide(&p, "env_list", None, false, false, &Value::Null), Decision::Deny);
        assert_eq!(rule(&p, "mcp__shop__get"), Some(Decision::Auto));
        let name = "mcp__shop__buy";
        let key = "service:123:buy";
        assert_eq!(override_for(&p, name, Some(key)), Some(Decision::Deny));
        p.rules.insert("service:123:*".into(), Decision::Ask);
        p.rules.insert(key.into(), Decision::Auto);
        assert_eq!(override_for(&p, name, Some(key)), Some(Decision::Auto));
        assert_eq!(override_for(&p, name, Some("service:456:buy")), Some(Decision::Deny));
    }
}
