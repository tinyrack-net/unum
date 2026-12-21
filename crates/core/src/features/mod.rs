//! Built-ins contribute instructions only for routes advertised this turn.
mod note_tools;
pub(crate) use note_tools::personal_note;
pub mod notes;
use crate::{agent::Turn, llm::ToolSpec, policy::Policy};
use anyhow::{Result, bail, ensure};
use serde_json::Value;
use unum_proto::features::FeatureSettings;

// Each provider owns its tools, access checks, instructions and dispatch.
macro_rules! registry {
    ($($provider:ident),+ $(,)?) => {
        pub struct Prepared {
            $( $provider: Vec<$provider::Tool>, )+
        }

        impl Prepared {
            pub fn prepare(settings: &FeatureSettings, policy: &Policy) -> Self {
                Self {
                    $( $provider: $provider::REGISTRY.into_iter()
                        .filter(|t| t.allowed(settings, policy)).collect(), )+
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
                        let settings = turn.store.features().await?;
                        ensure!(tool.allowed(&settings, &turn.store.policy().await?), "feature unavailable");
                        return $provider::call(tool, turn, args).await;
                    }
                )+
                bail!("feature unavailable")
            }
        }
    };
}
registry!(note_tools);

#[cfg(test)]
mod tests;
