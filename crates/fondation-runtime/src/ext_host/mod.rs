//! Extension host: registry, host services, HTTP routes and the tier B process adapter.

mod approvals;
mod host_handle;
mod limits;
mod process;
mod registry;
mod routes;
mod rpc;

pub use approvals::{ExtensionApprovals, PendingApproval};
pub use host_handle::StoreHost;
pub use process::{CallError, MEMORY_SAMPLE_EVERY, ProcessError, ProcessExtension};
pub use registry::{Caller, ExtensionEntry, ExtensionRegistry, Policy, RegistryError};

#[cfg(test)]
mod tests;
