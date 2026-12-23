//! HEALTH: the daily summaries a phone computes from its health store and sends to the user's own
//! machine (`Health/*.swift`). The figures, sentences and texts are here; reading the store, the
//! charts and the cards are native. Values are never logged.
//!
//! Days are the days of the user; weeks start on Monday, as on the machine.

pub mod detail;
pub mod insights;
pub mod maths;
pub mod metrics;
pub mod model;
pub mod phone;
mod sample;
pub mod summary;
#[cfg(test)]
mod tests;
pub mod texts;
pub mod views;
