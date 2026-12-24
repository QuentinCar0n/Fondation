//! NOTICES and NOTIFICATIONS: one model for every surface (history, banners, system
//! notifications, badge), the requests that wait for an answer, and the state of the connection.
//!
//! Times are Unix milliseconds and always come from the caller.

pub mod app_center;
pub mod app_notice;
pub mod center;
pub mod connection;
pub mod daemon_toasts;
pub mod display;
pub mod engine;
pub mod model;
pub mod presence;
pub mod proactive;
pub mod push;
pub mod watch;
pub mod whats_new;
