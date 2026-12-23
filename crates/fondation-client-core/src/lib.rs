//! Fondation client core: shared Rust client exposed to Kotlin and C# through uniffi.

mod backoff;
mod cache;
mod client;
mod commands;
mod connect;
mod error;
mod events;
mod feed;
mod ffi_types;
mod item_details;
mod local;
mod logging;
pub mod logic;
mod observer_queue;
mod paging;
mod pairing;
mod platform;
mod request;
mod shell_pages;
mod socket;
mod stream;
mod timeline;
mod transfer;
mod transport;
mod visits;

pub use client::{ClientEvent, ConnectionState, FondationClient};
pub use commands::{CreatedThread, SendOptions, SendReceipt};
pub use connect::account::{MachineView, PushPlatform};
pub use error::ClientError;
pub use feed::TimelineFeed;
pub use ffi_types::{
    EnvironmentView, ExtensionView, ProjectView, ShellView, ThreadView, TimelineItemView,
    TimelineKind,
};
pub use item_details::{
    AnswerView, AssetView, DecisionView, HandoffCandidateView, ItemDetails, ItemQuestion,
    ItemQuestionOption, SecretFieldView, SenderView, TodoView,
};
pub use paging::{ThreadGap, ThreadPageView};
pub use pairing::PairOutcome;
pub use platform::{ClientObserver, LogLevel, Logger, SecureStore};
pub use request::{HttpHeader, JsonResponse, QueryItem, RequestMethod, RequestOptions};
pub use socket::{
    FondationSocket, SlowRule, SocketMessage, SocketObserver, SocketOptions, SocketState,
};
pub use transfer::{
    BytesOptions, BytesResponse, FilePart, RequestBody, Transfer, TransferObserver, TransferPhase,
};

uniffi::setup_scaffolding!();
