//! Links that a message carries for its quotes and context chips. The daemon replaces them by their
//! text for the provider (`screens_extras.rs`).

mod assistant;
mod context;
mod quote;

pub use assistant::*;
pub use context::*;
pub use quote::*;
pub(crate) use quote::{has_loosely, places};
