//! Tool policy: whether a tool call runs on its own, waits for the user's
//! approval, or is refused.
//!
//! The policy is the user's, stored with the server settings and edited in
//! Settings → Policy. The agent cannot change it: no tool writes settings.
//! A rule matches a tool name exactly or by prefix (`mcp__github__*`); the
//! most specific match wins, then the default.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Decision {
    Auto,
    Ask,
    Deny,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Policy {
    /// Tool name or `prefix*` -> decision.
    #[serde(default)]
    pub rules: BTreeMap<String, Decision>,
    /// For tools no rule matches.
    #[serde(default = "default_decision")]
    pub default: Decision,
}

fn default_decision() -> Decision {
    Decision::Auto
}

impl Default for Policy {
    /// Reads run on their own; anything that changes an environment, deletes
    /// or reaches beyond a sandbox asks first.
    fn default() -> Self {
        let rules = [
            ("dry_run", Decision::Auto),
            ("env_list", Decision::Auto),
            ("env_status", Decision::Auto),
            ("env_read_file", Decision::Auto),
            ("env_list_dir", Decision::Auto),
            ("env_exec", Decision::Auto),
            ("env_write_file", Decision::Auto),
            ("env_snapshot", Decision::Auto),
            ("env_repair", Decision::Ask),
            ("ask_user", Decision::Auto),
            ("request_credential", Decision::Auto),
            ("skill_read", Decision::Auto),
            ("skill_install", Decision::Auto),
            // Off unless Settings → Skills allows writing; then the agent
            // still shows what it saves.
            ("skill_write", Decision::Auto),
            ("skill_delete", Decision::Ask),
            ("mcp_add", Decision::Auto),
            // Browsing and signing in from the vault run on their own; the
            // first sign-in to a site asks for the credential anyway.
            ("browser_*", Decision::Auto),
            // The device itself decides what it offers (Settings → This
            // device); asking again for every call adds nothing.
            ("device_*", Decision::Auto),
        ];
        Self { rules: rules.into_iter().map(|(k, v)| (k.to_string(), v)).collect(), default: Decision::Ask }
    }
}

impl Policy {
    /// Whether a rule (exact or prefix) covers `tool`.
    pub fn has_rule_for(&self, tool: &str) -> bool {
        self.rules.contains_key(tool)
            || self.rules.keys().any(|p| p.strip_suffix('*').is_some_and(|p| tool.starts_with(p)))
    }

    pub fn decide(&self, tool: &str) -> Decision {
        if let Some(d) = self.rules.get(tool) {
            return *d;
        }
        self.rules
            .iter()
            .filter_map(|(pattern, d)| {
                pattern.strip_suffix('*').filter(|p| tool.starts_with(p)).map(|p| (p.len(), *d))
            })
            .max_by_key(|(len, _)| *len)
            .map(|(_, d)| d)
            .unwrap_or(self.default)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_beats_prefix_and_longest_prefix_wins() {
        let p = Policy {
            rules: BTreeMap::from([
                ("mcp__*".into(), Decision::Ask),
                ("mcp__github__*".into(), Decision::Auto),
                ("mcp__github__delete_repo".into(), Decision::Deny),
            ]),
            default: Decision::Ask,
        };
        assert_eq!(p.decide("mcp__github__delete_repo"), Decision::Deny);
        assert_eq!(p.decide("mcp__github__list_issues"), Decision::Auto);
        assert_eq!(p.decide("mcp__linear__create"), Decision::Ask);
        assert_eq!(p.decide("env_exec"), Decision::Ask);
    }

    #[test]
    fn defaults_let_reads_run_and_ask_for_unknown_tools() {
        let p = Policy::default();
        assert_eq!(p.decide("env_read_file"), Decision::Auto);
        assert_eq!(p.decide("env_repair"), Decision::Ask);
        assert_eq!(p.decide("something_new"), Decision::Ask);
    }
}
