//! Trusted consumers of the sealed domain. Implementations are private so opened
//! fields cannot escape to Core, a worker, or browser content.
pub(crate) mod browser;
pub(crate) mod fetch;
pub(crate) mod net;
pub(crate) mod oauth;
pub(crate) mod origin;
mod profile_store;
pub(crate) mod provider;
pub(crate) mod proxy;
