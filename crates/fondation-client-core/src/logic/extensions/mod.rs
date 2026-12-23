//! EXTENSIONS: the extensions of the attached machine, the pieces of the apps they bring, their
//! notices, and the interfaces they describe as data (`crates/fondation-protocol/src/ext_ui.rs`).

mod catalog;
mod contributions;
mod events;
mod row;
mod ui_node;

pub use catalog::*;
pub use contributions::*;
pub use events::*;
pub use row::*;
pub use ui_node::*;

pub use super::settings::pages::JUMPSPACE_EXTENSION;
pub const AUTOMATIONS_EXTENSION: &str = "dev.fondation.automations";

#[cfg(test)]
mod tests;
