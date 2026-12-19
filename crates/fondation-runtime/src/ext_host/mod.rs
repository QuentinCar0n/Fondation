//! Extension host: registry, host services and HTTP routes.

mod host_handle;
mod registry;
mod routes;

pub use host_handle::StoreHost;
pub use registry::{Caller, ExtensionEntry, ExtensionRegistry, Policy, RegistryError};

#[cfg(test)]
mod tests;
