//! Built-ins contribute instructions only for routes advertised this turn.
mod chat_tools;
mod instruction_tools;
mod note_tools;
pub(crate) use note_tools::personal_note;
pub mod notes;
use crate::{agent::Turn, llm::ToolSpec, policy::Policy};
use anyhow::{Result, bail, ensure};
use serde_json::Value;
use unum_proto::{features::FeatureSettings, instructions::Instructions};

/// Everything that decides whether a built-in is offered or may run.
pub struct Access<'a> {
    pub settings: &'a FeatureSettings,
    pub policy: &'a Policy,
    pub instructions: &'a Instructions,
    /// Scheduled runs have nobody to review a change.
    pub unattended: bool,
}

// Each provider owns its tools, access checks, instructions and dispatch.
macro_rules! registry {
    ($($provider:ident),+ $(,)?) => {
        pub struct Prepared {
            $( $provider: Vec<$provider::Tool>, )+
        }

        /// Every feature tool, regardless of settings.
        pub fn specs() -> impl Iterator<Item = ToolSpec> {
            std::iter::empty()
                $( .chain($provider::REGISTRY.into_iter().map($provider::Tool::spec)) )+
        }

        impl Prepared {
            pub fn prepare(access: &Access<'_>) -> Self {
                Self {
                    $( $provider: $provider::REGISTRY.into_iter()
                        .filter(|t| t.allowed(access)).collect(), )+
                }
            }

            pub fn specs(&self) -> impl Iterator<Item = ToolSpec> + '_ {
                std::iter::empty()
                    $( .chain(self.$provider.iter().copied().map($provider::Tool::spec)) )+
            }

            pub fn instructions(&self) -> String {
                [$( $provider::instructions(&self.$provider) ),+].concat()
            }

            pub fn owns(name: &str) -> bool {
                false $( || $provider::REGISTRY.iter().any(|t| t.name() == name) )+
            }

            pub async fn call(&self, turn: &Turn<'_>, name: &str, args: &Value) -> Result<String> {
                $(
                    if let Some(&tool) = self.$provider.iter().find(|t| t.name() == name) {
                        // Access can change while waiting for approval.
                        let access = Access {
                            settings: &turn.store.features().await?,
                            policy: &turn.current_policy().await?,
                            instructions: turn.instructions,
                            unattended: turn.conv.unattended(),
                        };
                        ensure!(tool.allowed(&access), "feature unavailable");
                        return $provider::call(tool, turn, args).await;
                    }
                )+
                bail!("feature unavailable")
            }
        }
    };
}
registry!(note_tools, instruction_tools, chat_tools);

#[cfg(test)]
mod tests;
