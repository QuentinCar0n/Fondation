//! Fondation client core: shared Rust client exposed to Kotlin and C# through uniffi.

mod backoff;
mod cache;
mod client;
mod commands;
mod connect;
mod error;
mod ffi_types;
mod logging;
pub mod logic;
mod observer_queue;
mod pairing;
mod platform;
mod stream;
mod timeline;
mod transport;

pub use client::{ClientEvent, ConnectionState, FondationClient};
pub use commands::{CreatedThread, SendOptions, SendReceipt};
pub use connect::account::{MachineView, PushPlatform};
pub use error::ClientError;
pub use ffi_types::{ProjectView, ShellView, ThreadView, TimelineItemView, TimelineKind};
pub use pairing::PairOutcome;
pub use platform::{ClientObserver, LogLevel, Logger, SecureStore};

uniffi::setup_scaffolding!();
