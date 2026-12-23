//! MEMORY: what the agents remember (`/api/memories`), and the backup of the conversations in a
//! private git repository (`/api/memory`). The machine keeps and writes everything.

mod backup;
mod central;

pub use backup::*;
pub use central::*;

#[cfg(test)]
mod tests;
