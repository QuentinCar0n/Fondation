//! Fondation client core: shared Rust client exposed to Kotlin and C# through uniffi.

mod client;
mod error;
mod logging;
mod platform;

pub use client::{ClientEvent, ConnectionState, FondationClient};
pub use error::ClientError;
pub use platform::{ClientObserver, LogLevel, Logger, SecureStore};

uniffi::setup_scaffolding!();
