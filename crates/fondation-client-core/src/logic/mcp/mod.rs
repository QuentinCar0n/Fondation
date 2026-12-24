//! MCP: the sign-in to a server, and the apps servers show in a thread.
//!
//! The machine does the whole sign-in and keeps the tokens: the device only sees the address of
//! the page to open, and whether the server is signed in.

mod app;
mod servers;
mod sign_in;

pub use app::*;
pub use servers::*;
pub use sign_in::*;

#[cfg(test)]
mod tests;
