//! DEVICES, the data of this device an agent may read: calendar, reminders, contacts, location,
//! health, and the secrets of the machine (`DeviceConnectors.swift`,
//! `DeviceConnectorProviders.swift`, `AppleMailConnector.swift`).
//!
//! The device registers what it shares, waits for the machine's requests, asks the user, and
//! answers. The app reads the system's data; what is asked, the limits and the answer are here.

pub mod catalog;
pub mod mail;
pub mod passwords;
pub mod request;
pub mod service;
pub mod settings;
pub mod tools;
