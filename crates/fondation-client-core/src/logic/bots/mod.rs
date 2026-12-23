//! BOTS: the bots of a machine, their day, their settings, their channels, their team, their
//! virtual machines, and the texts around them (`docs/bots/SPEC.md`).
//!
//! The JSON of these routes is in camelCase with enum values in snake_case. It is read leniently:
//! an unknown field is ignored, an unknown enum value keeps its text, so a newer machine never
//! breaks an older app.

mod activity;
mod approval;
mod calls;
mod channels;
mod digest;
mod engine;
mod hotkey;
mod journal;
mod model;
mod overview;
mod settings;
mod store;
mod team;
mod today;
mod vm;
mod wire;
mod words;

pub use activity::*;
pub use approval::*;
pub use calls::*;
pub use channels::*;
pub use digest::*;
pub use engine::*;
pub use hotkey::*;
pub use journal::*;
pub use model::*;
pub use overview::*;
pub use settings::*;
pub use store::*;
pub use team::*;
pub use today::*;
pub use vm::*;
pub use words::*;

#[cfg(test)]
mod tests;
