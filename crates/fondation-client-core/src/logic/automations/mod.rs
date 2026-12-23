//! AUTOMATIONS: the automations of a machine, their queue, their nights and their reports
//! (`docs/automations/SPEC.md`), and where a scheduled task sends its runs.
//!
//! The JSON is in snake_case, except a trigger (camelCase). Statuses stay texts, with typed
//! readings beside them: a newer machine never breaks an older app.

mod book;
mod calls;
mod format;
mod model;
mod schedule;

pub use book::*;
pub use calls::*;
pub use format::*;
pub use model::*;
pub use schedule::*;

#[cfg(test)]
mod tests;
