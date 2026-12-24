//! DEVICES: the simulators and emulators of a machine: their screens (`DeviceVideoStream.swift`,
//! `DeviceLive.swift`), the panel and the wall, the tools, and starting Fondation on a machine from
//! another one. What a device shares with the agents is in [`super::connectors`].

pub mod actions;
pub mod calls;
pub mod launch;
pub mod panel;
pub mod scope;
pub mod screen;
pub mod setup;
pub mod touch;
pub mod video;
pub mod wall;
pub mod windows_words;
