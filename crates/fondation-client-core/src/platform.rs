use std::sync::Arc;

use crate::client::ClientEvent;

/// Platform key/value store for secrets (Android Keystore, Windows DPAPI).
#[uniffi::export(with_foreign)]
pub trait SecureStore: Send + Sync {
    fn get(&self, key: String) -> Option<String>;
    fn set(&self, key: String, value: String);
    fn remove(&self, key: String);
}

/// Receives client events on a core-owned thread.
///
/// The delivery thread holds the observer strongly. An observer that keeps the
/// `FondationClient` must therefore hold it weakly (or clear it on shutdown), or the client and
/// its thread are never freed. Calls are serialized; a slow call only delays later events.
#[uniffi::export(with_foreign)]
pub trait ClientObserver: Send + Sync {
    fn on_event(&self, event: ClientEvent);
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum LogLevel {
    Debug,
    Info,
    Warn,
    Error,
}

/// Sink for the core's log lines. Never receives tokens or message content.
#[uniffi::export(with_foreign)]
pub trait Logger: Send + Sync {
    fn log(&self, level: LogLevel, message: String);
}

#[allow(dead_code)]
pub(crate) struct Platform {
    pub secure_store: Arc<dyn SecureStore>,
    pub observer: Arc<dyn ClientObserver>,
    pub logger: Arc<dyn Logger>,
}
