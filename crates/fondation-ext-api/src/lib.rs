//! Extension API of the Fondation core.
//!
//! The core (`fondation-runtime`) never names an extension. It calls the hook traits of
//! [`hooks`] through one [`Hooks`] value and finds shared services through [`Slots`].
//! Frontier features and bundled extensions register their hooks at assembly time, in a
//! fixed order that the core keeps.

pub mod breaker;
pub mod extension;
pub mod hooks;
pub mod manifest;
pub mod slots;

pub use breaker::{Breaker, Trip};
pub use extension::{Extension, HostFuture, HostHandle, HostServices};
pub use hooks::{
    CommandGuard, EventListener, GuardDecision, Hooks, Intercept, KvGuard, MessageInterceptor,
    Namespaces, SessionMcpProvider, TurnCtx, TurnDecoration, TurnDecorator,
};
pub use manifest::{
    Contribution, Contributions, DaemonPart, Manifest, ManifestError, Permissions, Resources, Tier,
};
pub use slots::Slots;
