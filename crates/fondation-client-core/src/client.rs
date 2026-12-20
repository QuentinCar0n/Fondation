use std::sync::{Arc, Mutex};

use crate::error::ClientError;
use crate::ffi_types::ShellView;
use crate::transport::{Credential, HttpTransport};
use crate::pairing::{CURRENT_ENDPOINT_KEY, CURRENT_ENV_KEY, token_key};
use crate::observer_queue::ObserverQueue;
use crate::platform::{ClientObserver, Logger, Platform, SecureStore};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ConnectionState {
    Offline,
    Connecting,
    Online,
    Revoked,
    Incompatible,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ClientEvent {
    ConnectionStateChanged { state: ConnectionState },
    ShellChanged,
    TimelineDelta { thread_id: String },
    ApprovalRequested { thread_id: String, request_id: String },
    NoticePosted { message: String },
}

#[derive(uniffi::Object)]
pub struct FondationClient {
    pub(crate) runtime: Option<tokio::runtime::Runtime>,
    #[allow(dead_code)]
    data_dir: String,
    pub(crate) platform: Platform,
    pub(crate) state: Mutex<ConnectionState>,
    pub(crate) me: std::sync::Weak<FondationClient>,
    pub(crate) events: Arc<ObserverQueue>,
    pub(crate) stream_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
    pub(crate) transport: Mutex<Option<Arc<HttpTransport>>>,
    shell: Mutex<Option<ShellView>>,
    pub(crate) pending_pairing: Mutex<Option<crate::pairing::PendingPairing>>,
}

pub(crate) fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|p| p.into_inner())
}

#[uniffi::export]
impl FondationClient {
    #[uniffi::constructor]
    pub fn new(
        data_dir: String,
        secure_store: Arc<dyn SecureStore>,
        observer: Arc<dyn ClientObserver>,
        logger: Arc<dyn Logger>,
    ) -> Result<Arc<Self>, ClientError> {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .thread_name("fondation-client")
            .build()
            .map_err(|e| ClientError::Network {
                detail: format!("runtime: {e}"),
            })?;
        crate::logging::register(&logger);
        tracing::info!("client created");
        Ok(Arc::new_cyclic(|me| Self {
            me: me.clone(),
            runtime: Some(runtime),
            data_dir,
            events: ObserverQueue::spawn(Arc::clone(&observer)),
            stream_task: Mutex::new(None),
            platform: Platform {
                secure_store,
                observer,
                logger,
            },
            state: Mutex::new(ConnectionState::Offline),
            transport: Mutex::new(None),
            shell: Mutex::new(None),
            pending_pairing: Mutex::new(None),
        }))
    }

    pub fn connection_state(&self) -> ConnectionState {
        *lock(&self.state)
    }

    /// Points the client at a daemon, then loads the shell. `api_token` (tests, local Windows
    /// app) wins; otherwise the client token kept in the `SecureStore` is used.
    pub async fn attach(
        &self,
        base_url: String,
        api_token: Option<String>,
    ) -> Result<(), ClientError> {
        let credential = match api_token {
            Some(t) => Some(Credential::ApiToken(t)),
            None => self.stored_credential(&base_url),
        };
        let transport = HttpTransport::new(&base_url, credential)?;
        *lock(&self.transport) = Some(Arc::new(transport));
        // A new attachment starts over: `Revoked` must not stick, or a later revoke goes unannounced.
        *lock(&self.state) = ConnectionState::Connecting;
        tracing::info!("attached to daemon");
        let result = self.refresh_shell().await;
        if let Err(e) = &result {
            // Never stay at `Connecting` without a loop to move on: `start()` takes it from here.
            // A revoked token keeps its `Revoked` state.
            if !matches!(e, ClientError::Revoked) {
                *lock(&self.state) = ConnectionState::Offline;
            }
        }
        result
    }

    /// GET `/api/shell` and keeps the result for `shell()`.
    pub async fn refresh_shell(&self) -> Result<(), ClientError> {
        let transport = lock(&self.transport)
            .clone()
            .ok_or_else(|| ClientError::Network {
                detail: "not attached".into(),
            })?;
        let snapshot: fondation_protocol::ShellSnapshot = self
            .authed(async move { transport.get_json("/api/shell").await })
            .await?;
        *lock(&self.shell) = Some(ShellView::from(&snapshot));
        Ok(())
    }

    pub fn shell(&self) -> Option<ShellView> {
        lock(&self.shell).clone()
    }
}

impl FondationClient {
    /// Runs `fut` on the client's runtime, whatever runtime the caller is on.
    pub(crate) async fn run<T, F>(&self, fut: F) -> Result<T, ClientError>
    where
        T: Send + 'static,
        F: std::future::Future<Output = Result<T, ClientError>> + Send + 'static,
    {
        match self.runtime.as_ref() {
            Some(rt) => rt.handle().spawn(fut).await.map_err(|e| ClientError::Network {
                detail: format!("task: {e}"),
            })?,
            None => fut.await,
        }
    }

    /// Runs an authenticated call (see `run`) and applies the revocation rule to its error.
    /// Every call made with the stored credential must go through here, so a revoked token is
    /// handled in one place.
    pub(crate) async fn authed<T, F>(&self, fut: F) -> Result<T, ClientError>
    where
        T: Send + 'static,
        F: std::future::Future<Output = Result<T, ClientError>> + Send + 'static,
    {
        self.run(fut).await.inspect_err(|e| self.note_error(e))
    }

    /// The client token of the current environment, when `base_url` is the paired endpoint.
    fn stored_credential(&self, base_url: &str) -> Option<Credential> {
        let store = &self.platform.secure_store;
        let endpoint = store.get(CURRENT_ENDPOINT_KEY.into())?;
        if endpoint.trim_end_matches('/') != base_url.trim_end_matches('/') {
            return None;
        }
        let env = store.get(CURRENT_ENV_KEY.into())?;
        store.get(token_key(&env)).map(Credential::ClientToken)
    }

    /// Every error answer goes through here: a revoked token is wiped and announced once.
    pub(crate) fn note_error(&self, err: &ClientError) {
        if !matches!(err, ClientError::Revoked) {
            return;
        }
        {
            let mut state = lock(&self.state);
            if *state == ConnectionState::Revoked {
                return;
            }
            *state = ConnectionState::Revoked;
        }
        let store = &self.platform.secure_store;
        if let Some(env) = store.get(CURRENT_ENV_KEY.into()) {
            store.remove(token_key(&env));
        }
        tracing::warn!("device revoked");
        self.emit(ClientEvent::ConnectionStateChanged {
            state: ConnectionState::Revoked,
        });
    }

    /// Hands an event to the observer queue (delivered on a thread of its own).
    pub(crate) fn emit(&self, event: ClientEvent) {
        self.events.push(event);
    }

    /// Moves to `next` and announces it, unless the state is final (`Revoked`, `Incompatible`)
    /// or already `next`. Returns whether it changed.
    pub(crate) fn set_state_live(&self, next: ConnectionState) -> bool {
        {
            let mut state = lock(&self.state);
            if *state == next
                || matches!(*state, ConnectionState::Revoked | ConnectionState::Incompatible)
            {
                return false;
            }
            *state = next;
        }
        self.emit(ClientEvent::ConnectionStateChanged { state: next });
        true
    }
}

impl Drop for FondationClient {
    fn drop(&mut self) {
        // Dropping a Runtime from inside a runtime worker panics; shut it down without blocking.
        self.events.close();
        if let Some(rt) = self.runtime.take() {
            rt.shutdown_background();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::platform::LogLevel;
    use std::sync::Mutex as M;

    struct Store;
    impl SecureStore for Store {
        fn get(&self, _: String) -> Option<String> {
            None
        }
        fn set(&self, _: String, _: String) {}
        fn remove(&self, _: String) {}
    }
    struct Obs;
    impl ClientObserver for Obs {
        fn on_event(&self, _: ClientEvent) {}
    }
    #[derive(Default)]
    struct Rec(M<Vec<(LogLevel, String)>>);
    impl Logger for Rec {
        fn log(&self, level: LogLevel, message: String) {
            self.0.lock().unwrap().push((level, message));
        }
    }

    fn make(rec: Arc<Rec>) -> Arc<FondationClient> {
        FondationClient::new("/tmp/unused".into(), Arc::new(Store), Arc::new(Obs), rec).unwrap()
    }

    #[test]
    fn warn_from_runtime_task_reaches_logger() {
        let rec = Arc::new(Rec::default());
        let client = make(rec.clone());
        let (tx, rx) = std::sync::mpsc::channel();
        client.runtime.as_ref().unwrap().spawn(async move {
            tracing::warn!(attempt = 3, "marker-warn-7f3a");
            tx.send(()).unwrap();
        });
        rx.recv_timeout(std::time::Duration::from_secs(5)).unwrap();
        let lines = rec.0.lock().unwrap();
        let hit = lines.iter().find(|(_, m)| m.contains("marker-warn-7f3a"));
        let (level, msg) = hit.expect("warn forwarded");
        assert_eq!(*level, LogLevel::Warn);
        assert!(msg.contains("attempt=3"), "{msg}");
    }

    #[test]
    fn dropping_last_arc_inside_runtime_does_not_panic() {
        let rec = Arc::new(Rec::default());
        let client = make(rec);
        let handle = client.runtime.as_ref().unwrap().handle().clone();
        let (tx, rx) = std::sync::mpsc::channel();
        handle.spawn(async move {
            drop(client); // last Arc dropped on a worker of its own runtime
            tx.send(()).unwrap();
        });
        rx.recv_timeout(std::time::Duration::from_secs(5)).unwrap();
    }

    #[test]
    fn dropping_inside_other_runtime_does_not_panic() {
        let rec = Arc::new(Rec::default());
        let client = make(rec);
        let other = tokio::runtime::Builder::new_current_thread().build().unwrap();
        other.block_on(async move { drop(client) });
    }
}
