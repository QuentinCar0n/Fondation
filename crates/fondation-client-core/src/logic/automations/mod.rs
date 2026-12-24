//! AUTOMATIONS: the automations of a machine, their queue, their nights and their reports
//! (`docs/automations/SPEC.md`), the scheduled tasks, and the workflows of the Labs.
//!
//! The JSON is in snake_case, except a trigger (camelCase). Statuses stay texts, with typed
//! readings beside them: a newer machine never breaks an older app.

mod book;
mod calls;
mod deliveries;
mod extras;
mod format;
mod model;
mod schedule;
mod tasks;
mod workflow_calls;
mod workflows;

pub use book::*;
pub use calls::*;
pub use deliveries::*;
pub use extras::*;
pub use format::*;
pub use model::*;
pub use schedule::*;
pub use tasks::*;
pub use workflow_calls::*;
pub use workflows::*;

#[cfg(test)]
mod tests;
