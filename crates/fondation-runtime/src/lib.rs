//! The Fondation core runtime.
//!
//! For now it holds the extension host ([`ext_host`]): the registry of extensions, their
//! enabled state, their routes and `/api/extensions`. `FondationRuntime` and the server move
//! here in later steps of the extension plan; until then `fondation-remote` assembles them.

pub mod ext_host;

pub use ext_host::{
    CallError, Caller, ExtensionEntry, ExtensionRegistry, Policy, ProcessError, ProcessExtension,
    RegistryError, StoreHost,
};
