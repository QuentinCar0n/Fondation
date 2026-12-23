//! Logic of the Apple package `FondationKit` that is not UI, ported once for Android and Windows.
//! Pure functions: input records in, output records out. Clock, locale and files are passed in.
//! Text offsets that cross the FFI are UTF-16 units.
//!
//! What keeps something on the device goes through [`state::DeviceState`]; what needs the daemon
//! goes through [`calls::DaemonCalls`].

pub mod calls;
pub mod charts;
pub mod citations;
pub mod composer;
pub mod diff;
pub mod error;
pub mod failures;
pub mod models;
pub mod ordering;
pub mod outbox;
pub(crate) mod percent;
pub mod search;
pub mod settings;
pub mod state;
pub(crate) mod swift;
#[allow(dead_code)] // used by the markdown port
pub(crate) mod swift_text;
pub mod text;
pub mod threads;
pub mod usage;
