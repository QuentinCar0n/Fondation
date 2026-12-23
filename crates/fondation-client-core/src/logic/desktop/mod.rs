//! DESKTOP: remote desktop (`FondationJumpspace`): the stream of `/api/desktop/stream`, its
//! packets and commands, touch and keyboard rules, the calls of the settings page, and the tabs
//! of the right panel. The app decodes the video, draws, and reads the fingers and keys.

pub mod control;
pub mod host;
pub mod input;
pub mod keys;
pub mod packets;
pub mod session;
pub mod setup;
pub mod tabs;
pub mod touch;
pub mod viewport;
