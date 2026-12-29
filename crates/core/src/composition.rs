//! One generation's callable surface. Exact tool IDs are the capability keys:
//! a service-specific rule never enables a sibling, nor does a dependency grant access.
use crate::{catalog::Catalog, llm::ToolSpec, mcp_tools::McpTurn, policy::Policy, skill_tools::SkillCatalog};
use anyhow::{Result, ensure};
use std::collections::BTreeSet;

#[derive(Default, Debug, Clone, PartialEq, Eq)]
pub(crate) struct Capabilities(BTreeSet<String>);
impl<'a> FromIterator<&'a str> for Capabilities {
    fn from_iter<T: IntoIterator<Item = &'a str>>(names: T) -> Self {
        Self(names.into_iter().map(str::to_owned).collect())
    }
}
impl Capabilities {
    pub(crate) fn names(&self) -> impl Iterator<Item = &str> {
        self.0.iter().map(String::as_str)
    }
    pub(crate) fn has(&self, name: &str) -> bool {
        self.0.contains(name)
    }
    pub(crate) fn any(&self, names: &[&str]) -> bool {
        names.iter().any(|name| self.has(name))
    }
    pub(crate) fn prefix(&self, prefix: &str) -> bool {
        self.names().any(|name| name.starts_with(prefix))
    }
}

pub(crate) fn assemble(
    mut specs: Vec<ToolSpec>,
    mcp: &McpTurn,
    policy: &Policy,
    skills: &mut SkillCatalog,
) -> Result<(Catalog, Vec<ToolSpec>, Capabilities)> {
    Catalog::authorize_specs(&mut specs, mcp, policy);
    let available: Capabilities = specs.iter().map(|s| s.function.name.as_str()).collect();
    ensure!(
        available.0.len() == specs.len() && !available.any(&["tool_search", "tool_execute"]),
        "duplicate or reserved tool id"
    );
    skills.compose(&available);
    // Skill metadata depends on executable features, never on the routing wrappers.
    // Losing the last readable skill must also remove its now-empty discovery tools.
    let skill_tools = skills.specs();
    specs.retain(|s| {
        !crate::skill_tools::is_skill_tool(&s.function.name)
            || skill_tools.iter().any(|t| t.function.name == s.function.name)
    });
    skills.add_hints(&mut specs);
    let (mut catalog, direct) = Catalog::route(specs, mcp, policy);
    let caps = direct.iter().map(|s| s.function.name.as_str()).chain(catalog.names()).collect();
    catalog.compose_runtime(&caps);
    Ok((catalog, direct, caps))
}
