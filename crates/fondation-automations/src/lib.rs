//! Automations: template-based jobs run by the daemon. First template: the nightly issue fixer
//! (docs/automations/SPEC.md).

pub mod api;
pub mod diagram;
pub mod error;
pub mod extension;
pub mod host;
pub mod model;
mod places;
pub mod prompt;
pub mod report;
pub mod runner;
pub mod store;
pub mod store_tables;
pub mod summary;
pub mod templates;
pub mod window;

#[cfg(test)]
mod tests;

pub use api::{ApiState, automations_router, automations_routes};
pub use error::{AutomationsError, AutomationsResult};
pub use host::*;
pub use model::*;
pub use runner::{AutomationsRuntime, RunOptions, branch_name};
pub use store::{AutomationStore, FoundIssue};
pub use store_tables::AutomationTables;
