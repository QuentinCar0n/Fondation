//! Extension API of the Fondation core.
//!
//! The core (`fondation-runtime`) never names an extension. It calls the hook traits of
//! [`hooks`] through one [`Hooks`] value and finds shared services through [`Slots`].
//! Frontier features and bundled extensions register their hooks at assembly time, in a
//! fixed order that the core keeps.

pub mod hooks;
pub mod slots;

pub use hooks::{
    CommandGuard, EventListener, GuardDecision, Hooks, Intercept, KvGuard, MessageInterceptor,
    Namespaces, SessionMcpProvider, TurnCtx, TurnDecoration, TurnDecorator,
};
pub use slots::Slots;
