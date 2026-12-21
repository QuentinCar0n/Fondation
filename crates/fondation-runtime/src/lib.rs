//! The Fondation core runtime.
//!
//! [`CoreRuntime`] holds the state every part of the daemon shares, and [`ext_host`] the
//! extension host (registry, enabled state, routes, `/api/extensions`, tier B processes).
//! The server and the thread lifecycle move here in later steps of the extension plan
//! (tasks 1.7b, 1.7c); until then `fondation-remote` assembles them around `CoreRuntime`.
//! This crate never names an extension (`tests/deps.rs`).

mod command_ring;
pub mod core;
pub mod dispatch;
pub mod ext_host;
pub mod server;
pub mod sys;
pub mod thread;

pub use core::{
    APPLE_MAIL_FEATURE, COMPUTER_USE_FEATURE, CommandOutputHub, CoreRuntime, DAEMON_VERSION,
    HOST_APP_FEATURE, LocationIndex, ONE_TIME_SCHEDULES_CAPABILITY, REMOTE_DESKTOP_FEATURE,
    SIMULATORS_FEATURE, TRIAGE_CAPABILITY, ThreadLocation, UNIX_ONLY_FEATURES,
    environment_capabilities,
};
pub use dispatch::{DispatchExecutor, DispatchNotes};
pub use ext_host::{
    CallError, Caller, ConnectInfo, ExtensionApprovals, ExtensionEntry, ExtensionRegistry,
    HostServicesExt, PendingApproval, Policy, ProcessError, ProcessExtension, RegistryError,
    StoreHost, set_connect_info,
};
pub use sys::{current_rss_kb, detect_tailscale_ip_passive, now_ms};
