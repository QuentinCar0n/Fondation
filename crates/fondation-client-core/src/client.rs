use std::sync::{Arc, Mutex};

use crate::cache::Cache;
use crate::error::ClientError;
use crate::ffi_types::ShellView;
use crate::observer_queue::ObserverQueue;
use crate::pairing::{CURRENT_ENDPOINT_KEY, CURRENT_ENV_KEY, token_key};
use crate::platform::{ClientObserver, Logger, Platform, SecureStore};
use crate::transport::{Credential, HttpTransport};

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
    ConnectionStateChanged {
        state: ConnectionState,
    },
    ShellChanged,
    TimelineDelta {
        thread_id: String,
    },
    ApprovalRequested {
        thread_id: String,
        request_id: String,
    },
    NoticePosted {
        message: String,
    },
}

#[derive(uniffi::Object)]
pub struct FondationClient {
    pub(crate) runtime: Option<tokio::runtime::Runtime>,
    #[allow(dead_code)]
    data_dir: String,
    pub(crate) platform: Platform,
    pub(crate) state: Mutex<ConnectionState>,
    pub(crate) me: std::sync::Weak<FondationClient>,
    /// Bumped by every `stop()`: a stream task of an older generation may not touch the state.
    pub(crate) stream_epoch: std::sync::atomic::AtomicU64,
    pub(crate) events: Arc<ObserverQueue>,
    pub(crate) stream_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
    pub(crate) transport: Mutex<Option<Arc<HttpTransport>>>,
    shell: Mutex<Option<ShellView>>,
    pub(crate) cache: Option<Arc<Cache>>,
    /// Cache key of the daemon the client is attached to (or last cached): the paired
    /// environment, else the base URL. Set together with the transport.
    pub(crate) cache_key: Mutex<Option<String>>,
    pub(crate) timelines: Mutex<crate::timeline::Timelines>,
    pub(crate) pending_pairing: Mutex<Option<crate::pairing::PendingPairing>>,
}

/// Awaits a spawned task and aborts it when dropped before completion.
struct AbortOnDrop<T>(tokio::task::JoinHandle<T>);

impl<T> std::future::Future for AbortOnDrop<T> {
    type Output = Result<T, tokio::task::JoinError>;
    fn poll(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        std::pin::Pin::new(&mut self.0).poll(cx)
    }
}

impl<T> Drop for AbortOnDrop<T> {
    fn drop(&mut self) {
        self.0.abort();
    }
}

fn normalize(url: &str) -> String {
    url.trim_end_matches('/').to_string()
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
        let cache = Cache::open(std::path::Path::new(&data_dir)).map(Arc::new);
        // The shell of the paired environment, shown before any connection.
        let wanted = secure_store.get(CURRENT_ENV_KEY.into()).or_else(|| {
            secure_store
                .get(CURRENT_ENDPOINT_KEY.into())
                .map(|e| normalize(&e))
        });
        let (cache_key, shell) = match cache.as_ref().and_then(|c| c.load_shell(wanted.as_deref()))
        {
            Some((key, shell)) => (Some(key), Some(shell)),
            None => (wanted, None),
        };
        Ok(Arc::new_cyclic(|me| Self {
            me: me.clone(),
            runtime: Some(runtime),
            data_dir,
            events: ObserverQueue::spawn(Arc::clone(&observer)),
            stream_task: Mutex::new(None),
            stream_epoch: std::sync::atomic::AtomicU64::new(0),
            platform: Platform {
                secure_store,
                observer,
                logger,
            },
            state: Mutex::new(ConnectionState::Offline),
            transport: Mutex::new(None),
            shell: Mutex::new(shell),
            cache,
            cache_key: Mutex::new(cache_key),
            timelines: Mutex::new(Default::default()),
            pending_pairing: Mutex::new(None),
        }))
    }

    pub fn connection_state(&self) -> ConnectionState {
        *lock(&self.state)
    }

    /// Points the client at a daemon, then loads the shell. `api_token` (tests, local Windows
    /// app) wins; otherwise the client token kept in the `SecureStore` is used.
    ///
    /// Stops a running stream first. A successful attach ends `Offline`: call `start()` for
    /// live updates.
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
        let key = self.cache_key_for(&base_url);
        let cached = self
            .read_cache({
                let key = key.clone();
                move |c| c.load_shell(Some(&key)).map(|(_, s)| s)
            })
            .await
            .flatten();
        // The old stream goes before the transport is swapped, so it cannot run on the new one.
        // `Revoked` must not stick, or a later revoke goes unannounced; `start()` takes the
        // state from here.
        self.halt_stream();
        {
            let mut current = lock(&self.transport);
            let mut slot = lock(&self.cache_key);
            match current.as_ref() {
                Some(t) if t.same_base(&transport) => {}
                Some(_) => {
                    // Another daemon: its shell is not ours to show, its cached one is.
                    *lock(&self.shell) = cached;
                    lock(&self.timelines).clear();
                }
                // First attach: the shell loaded at start belongs to another key.
                None if slot.as_deref() != Some(key.as_str()) => *lock(&self.shell) = cached,
                None => {}
            }
            *slot = Some(key);
            *current = Some(Arc::new(transport));
        }
        self.transition(ConnectionState::Offline, None, true);
        tracing::info!("attached to daemon");
        self.refresh_shell().await
    }

    /// GET `/api/shell` and keeps the result for `shell()`.
    pub async fn refresh_shell(&self) -> Result<(), ClientError> {
        let (transport, key) = {
            let current = lock(&self.transport);
            let transport = current.clone().ok_or_else(|| ClientError::Network {
                detail: "not attached".into(),
            })?;
            (transport, lock(&self.cache_key).clone())
        };
        let snapshot: fondation_protocol::ShellSnapshot = self
            .authed(async move { transport.get_json("/api/shell").await })
            .await?;
        let view = ShellView::from(&snapshot);
        *lock(&self.shell) = Some(view.clone());
        if let (Some(cache), Some(key)) = (&self.cache, key) {
            cache.put_shell(&key, view);
        }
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
            // Aborted with the caller: a cancelled stream task must not leave this call running.
            Some(rt) => {
                AbortOnDrop(rt.handle().spawn(fut))
                    .await
                    .map_err(|e| ClientError::Network {
                        detail: format!("task: {e}"),
                    })?
            }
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

    /// Cache key for a daemon: the paired environment when `base_url` is the paired endpoint,
    /// else the base URL.
    fn cache_key_for(&self, base_url: &str) -> String {
        let store = &self.platform.secure_store;
        let base = normalize(base_url);
        let paired = store
            .get(CURRENT_ENDPOINT_KEY.into())
            .is_some_and(|e| normalize(&e) == base);
        paired
            .then(|| store.get(CURRENT_ENV_KEY.into()))
            .flatten()
            .unwrap_or(base)
    }

    /// Runs a cache read on a blocking thread of the client's runtime. `None` without a cache.
    pub(crate) async fn read_cache<T, F>(&self, f: F) -> Option<T>
    where
        T: Send + 'static,
        F: FnOnce(&Cache) -> T + Send + 'static,
    {
        let cache = Arc::clone(self.cache.as_ref()?);
        let rt = self.runtime.as_ref()?;
        rt.handle().spawn_blocking(move || f(&cache)).await.ok()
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
        // Announced once: the state is checked and the event queued under the same lock.
        if !self.transition(ConnectionState::Revoked, None, true) {
            return;
        }
        let store = &self.platform.secure_store;
        if let Some(env) = store.get(CURRENT_ENV_KEY.into()) {
            store.remove(token_key(&env));
        }
        tracing::warn!("device revoked");
    }

    /// Hands an event to the observer queue (delivered on a thread of its own).
    pub(crate) fn emit(&self, event: ClientEvent) {
        self.events.push(event);
    }

    /// Moves to `next` and queues the event while the state lock is held, so the observer sees
    /// states in the order they were set. `epoch` (stream tasks): ignored once `stop()` or a new
    /// `attach` bumped the generation. `from_final`: may leave `Revoked` / `Incompatible`.
    /// Returns whether the state changed.
    pub(crate) fn transition(
        &self,
        next: ConnectionState,
        epoch: Option<u64>,
        from_final: bool,
    ) -> bool {
        use std::sync::atomic::Ordering::SeqCst;
        let mut state = lock(&self.state);
        if epoch.is_some_and(|g| g != self.stream_epoch.load(SeqCst)) {
            return false;
        }
        let is_final = matches!(
            *state,
            ConnectionState::Revoked | ConnectionState::Incompatible
        );
        if *state == next || (is_final && !from_final) {
            return false;
        }
        *state = next;
        self.emit(ClientEvent::ConnectionStateChanged { state: next });
        true
    }

    /// Cuts the stream task and invalidates its epoch; the state goes `Offline`. The slot lock is
    /// held throughout (order: slot, then state), so a concurrent `start()` sees the new epoch.
    pub(crate) fn halt_stream(&self) {
        use std::sync::atomic::Ordering::SeqCst;
        let mut slot = lock(&self.stream_task);
        if let Some(h) = slot.take() {
            h.abort();
        }
        let mut state = lock(&self.state);
        self.stream_epoch.fetch_add(1, SeqCst);
        if !matches!(
            *state,
            ConnectionState::Offline | ConnectionState::Revoked | ConnectionState::Incompatible
        ) {
            *state = ConnectionState::Offline;
            self.emit(ClientEvent::ConnectionStateChanged {
                state: ConnectionState::Offline,
            });
        }
    }

    /// Queues `event` only if the stream task of `epoch` is still current. Checked under the
    /// state lock, like `transition`, so nothing follows the `Offline` of a `stop()`.
    pub(crate) fn emit_live(&self, event: ClientEvent, epoch: u64) {
        let _state = lock(&self.state);
        if epoch == self.stream_epoch.load(std::sync::atomic::Ordering::SeqCst) {
            self.emit(event);
        }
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
        let other = tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap();
        other.block_on(async move { drop(client) });
    }
}
