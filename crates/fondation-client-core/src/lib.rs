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
mod machines;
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
pub use connect::account_calls::AccountError;
pub use connect::overview::{
    AccountDevice, AccountHost, AccountIdentity, AccountMachine, AccountOverview, AccountProfile,
    MachineDate, MachineKind, MachineLink, account_host_spaces_left, account_machine_list,
};
pub use connect::sign_in::{AccountProviders, assumed_account_providers};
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
pub use machines::{MachineHealth, PairedMachine};
pub use paging::{ThreadGap, ThreadPageView};
pub use pairing::{PairOutcome, typed_address};
pub use platform::{ClientObserver, LogLevel, Logger, SecureStore};
pub use request::{HttpHeader, JsonResponse, QueryItem, RequestMethod, RequestOptions};
pub use socket::{
    FondationSocket, SlowRule, SocketMessage, SocketObserver, SocketOptions, SocketState,
};
pub use transfer::{
    BytesOptions, BytesResponse, FilePart, RequestBody, Transfer, TransferObserver, TransferPhase,
};

uniffi::setup_scaffolding!();
