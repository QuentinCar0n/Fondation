//! WIDGETS: what a home screen widget, a tray or a live notification shows
//! (`FondationWidgetCore`, `CustomWidgetRenderer.swift`, `CustomWidgetTheme.swift`).
//!
//! A widget made by the user is JSON (`crates/fondation-remote/src/widgets/spec.md`): [`tree`]
//! turns it into nodes ready to draw, [`custom`] keeps the list and runs the buttons.

mod bindings;
pub mod custom;
pub mod look;
pub mod model;
pub mod snapshot;
#[cfg(test)]
mod tests;
pub mod tiles;
pub mod tree;
