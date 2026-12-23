//! Fondation client core: shared Rust client exposed to Kotlin and C# through uniffi.

mod backoff;
mod cache;
mod client;
mod commands;
mod connect;
mod error;
mod events;
mod ffi_types;
mod local;
mod logging;
mod observer_queue;
mod pairing;
mod platform;
mod request;
mod socket;
mod stream;
mod timeline;
mod transfer;
mod transport;

pub use client::{ClientEvent, ConnectionState, FondationClient};
pub use commands::{CreatedThread, SendOptions, SendReceipt};
pub use connect::account::{MachineView, PushPlatform};
pub use error::ClientError;
pub use ffi_types::{ProjectView, ShellView, ThreadView, TimelineItemView, TimelineKind};
pub use pairing::PairOutcome;
pub use platform::{ClientObserver, LogLevel, Logger, SecureStore};
pub use request::{HttpHeader, HttpMethod, JsonResponse, QueryItem, RequestOptions};
pub use socket::{
    FondationSocket, SlowRule, SocketMessage, SocketObserver, SocketOptions, SocketState,
};
pub use transfer::{
    BytesOptions, BytesResponse, FilePart, RequestBody, Transfer, TransferObserver, TransferPhase,
};

uniffi::setup_scaffolding!();
