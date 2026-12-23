//! Logic of the Apple package `FondationKit` that is not UI, ported once for Android and Windows.
//! Pure functions: input records in, output records out. Clock, locale and files are passed in.
//! Text offsets that cross the FFI are UTF-16 units.
//!
//! What keeps something on the device goes through [`state::DeviceState`]; what needs the daemon
//! goes through [`calls::DaemonCalls`].

pub mod account;
pub mod approvals;
pub mod automations;
pub mod bots;
pub mod browser;
pub mod calls;
pub mod charts;
pub mod citations;
#[allow(dead_code)] // The next areas use the rest.
pub mod clock;
pub mod composer;
pub mod connectors;
#[allow(dead_code)] // The next areas use the rest.
pub(crate) mod dates;
pub mod desktop;
pub mod devices;
pub mod diagnostics;
pub mod diff;
pub mod drivers;
pub mod error;
pub mod failures;
pub(crate) mod fields;
pub mod files;
pub mod git;
pub mod health;
pub mod help;
pub mod keybindings;
pub mod markdown;
pub mod memory;
pub mod misc;
pub mod models;
pub mod network;
pub mod notices;
pub mod ordering;
pub mod outbox;
pub mod pairing;
pub(crate) mod percent;
pub mod plan;
pub mod preview;
mod private_file;
pub mod search;
pub mod settings;
pub mod shell;
pub mod state;
pub(crate) mod swift;
pub(crate) mod swift_text;
pub mod terminal;
pub mod text;
pub mod threads;
pub mod timeline;
pub mod usage;
pub mod viewer;
pub mod widgets;
