use std::sync::atomic::Ordering::SeqCst;
use std::sync::{Arc, Mutex};

use crate::cache::Cache;
use crate::connect::relay::CloseReason;
use crate::error::ClientError;
use crate::ffi_types::ShellView;
use crate::observer_queue::ObserverQueue;
use crate::pairing::{CURRENT_ENDPOINT_KEY, CURRENT_ENV_KEY, token_key};
use crate::platform::{ClientObserver, Logger, Platform, SecureStore};
use crate::transport::{Credential, HttpTransport};

/// Where the client stands with its daemon. `Revoked`, `Incompatible`, `SignInRequired` and
/// `AccountRootChanged` are final: the stream does not retry, and only a new `attach` (or
/// `pair`) leaves them.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ConnectionState {
    Offline,
    Connecting,
    Online,
    /// The Mac removed this device (LAN client token revoked). Pair it again.
    Revoked,
    /// The daemon speaks a protocol version this client does not understand.
    Incompatible,
    /// A Connect tunnel ended because the relay refused this device's login repeatedly: the
    /// account session is no longer valid. Sign in again, then attach.
    SignInRequired,
    /// A Connect tunnel ended because the account root changed (`ClientError::RootChanged`).
    /// Nothing is trusted: call `account_sign_out()`, sign in again, then attach.
    AccountRootChanged,
}

impl ConnectionState {
    /// States the stream never leaves on its own.
    pub(crate) fn is_final(self) -> bool {
        matches!(
            self,
            ConnectionState::Revoked
                | ConnectionState::Incompatible
                | ConnectionState::SignInRequired
                | ConnectionState::AccountRootChanged
        )
    }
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
    /// The daemon sent its whole state again: a stream opened, or events were skipped (also when
    /// the app was too slow to take its `StreamEvent`s). What came before may have holes: read
    /// again the lists kept from `StreamEvent`s. The shell and the open threads do it alone.
    StreamResynced,
    /// An event the app asked for with `subscribe_events`.
    StreamEvent {
        name: String,
        thread_id: Option<String>,
        /// The event as the daemon sent it, a JSON object.
        payload_json: String,
    },
}

#[derive(uniffi::Object)]
pub struct FondationClient {
    pub(crate) runtime: Option<tokio::runtime::Runtime>,
    #[allow(dead_code)]
    pub(crate) data_dir: String,
    pub(crate) platform: Platform,
    pub(crate) state: Mutex<ConnectionState>,
    pub(crate) me: std::sync::Weak<FondationClient>,
    /// Bumped by every `stop()`: a stream task of an older generation may not touch the state.
    pub(crate) stream_epoch: std::sync::atomic::AtomicU64,
    pub(crate) events: Arc<ObserverQueue>,
    pub(crate) stream_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
    pub(crate) transport: Mutex<Option<Arc<HttpTransport>>>,
    shell: Mutex<ShellState>,
    pub(crate) cache: Option<Arc<Cache>>,
    /// Cache key of the daemon the client is attached to (or last cached): the paired
    /// environment, else the base URL. Set together with the transport.
    pub(crate) cache_key: Mutex<Option<String>>,
    /// Bumped (under the `cache_key` lock) whenever `attach` moves to another daemon or key:
    /// work started under an older value may not touch the cache or the timelines.
    pub(crate) attach_gen: std::sync::atomic::AtomicU64,
    pub(crate) timelines: Mutex<crate::timeline::Timelines>,
    pub(crate) event_filter: Mutex<crate::events::EventFilter>,
    /// Requests for the shell so far: an older answer never replaces a newer one.
    shell_asked: std::sync::atomic::AtomicU64,
    /// Threads archived, settled or deleted since the last whole list, see `shell_pages`.
    pub(crate) closed: Mutex<std::collections::HashSet<String>>,
    pub(crate) windows: Mutex<crate::paging::Windows>,
    pub(crate) visits: crate::visits::Visits,
    pub(crate) pending_pairing: Mutex<Option<crate::pairing::PendingPairing>>,
    pub(crate) account: Arc<crate::connect::account::AccountAuth>,
    /// Bumped (under the `transport` lock) by `account_sign_out`: a Connect attach that started
    /// under an older value drops its tunnel instead of installing it.
    pub(crate) account_epoch: std::sync::atomic::AtomicU64,
    /// The protocol version of the daemon when the state is `Incompatible`.
    pub(crate) protocol_got: std::sync::atomic::AtomicU32,
}

/// The shell shown, and when it was last confirmed by a daemon (Unix ms).
#[derive(Default)]
struct ShellState {
    view: Option<ShellView>,
    saved_at_ms: Option<i64>,
    /// Number of the request it came with (`shell_asked`).
    asked: u64,
}

/// The cache identity of a call that starts now: see `FondationClient::cache_ctx`.
pub(crate) struct CacheCtx {
    pub generation: u64,
    pub key: Option<String>,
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

pub(crate) fn normalize(url: &str) -> String {
    url.trim_end_matches('/').to_string()
}

pub(crate) fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|p| p.into_inner())
}

#[uniffi::export]
impl FondationClient {
    /// One client per `data_dir`: two live clients on the same folder would share the cache file.
    ///
    /// Does disk I/O (opens the cache database and reads the secure store, which may itself be
    /// slow): construct it off the UI thread.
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
        let secure_store_for_account = Arc::clone(&secure_store);
        tracing::info!("client created");
        if let Err(e) = crate::logic::private_file::folder(std::path::Path::new(&data_dir)) {
            // The cache and the files say it again, each for itself.
            tracing::warn!("data folder: {:?}", e.kind());
        }
        let visits = crate::visits::Visits::open(&data_dir);
        let cache = Cache::open(std::path::Path::new(&data_dir)).map(Arc::new);
        // The shell of the paired environment, shown before any connection.
        // The environment first; before the first successful refresh after pairing only the
        // entry saved under the URL exists.
        let candidates: Vec<String> = [
            secure_store.get(CURRENT_ENV_KEY.into()),
            secure_store
                .get(CURRENT_ENDPOINT_KEY.into())
                .map(|e| normalize(&e)),
        ]
        .into_iter()
        .flatten()
        .collect();
        let loaded = cache.as_ref().and_then(|c| {
            if candidates.is_empty() {
                c.load_shell(None)
            } else {
                candidates.iter().find_map(|k| c.load_shell(Some(k)))
            }
        });
        let (cache_key, shell) = match loaded {
            Some((key, view, at)) => (
                Some(key),
                ShellState {
                    view: Some(view),
                    saved_at_ms: Some(at),
                    asked: 0,
                },
            ),
            None => (candidates.into_iter().next(), ShellState::default()),
        };
        let client = Arc::new_cyclic(|me| Self {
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
            attach_gen: std::sync::atomic::AtomicU64::new(0),
            timelines: Mutex::new(Default::default()),
            event_filter: Mutex::new(Default::default()),
            shell_asked: Default::default(),
            closed: Mutex::default(),
            windows: Mutex::new(Default::default()),
            visits,
            pending_pairing: Mutex::new(None),
            account: crate::connect::account::AccountAuth::new(secure_store_for_account),
            account_epoch: std::sync::atomic::AtomicU64::new(0),
            protocol_got: std::sync::atomic::AtomicU32::new(0),
        });
        client.tell_system();
        Ok(client)
    }

    pub fn connection_state(&self) -> ConnectionState {
        *lock(&self.state)
    }

    /// Points the client at a daemon, then loads the shell. `api_token` (tests, local Windows
    /// app) wins; otherwise the client token kept in the `SecureStore` is used.
    ///
    /// Stops a running stream first. A successful attach ends `Offline`: call `start()` for
    /// live updates.
    ///
    /// When the first shell load fails, the error is returned but the client stays attached to
    /// the daemon (the credential is kept and the cached shell, if any, shows): `start()`
    /// retries the load with backoff, so the app need not attach again.
    pub async fn attach(
        &self,
        base_url: String,
        api_token: Option<String>,
    ) -> Result<(), ClientError> {
        let credential = match api_token {
            Some(t) => Some(Credential::ApiToken(t)),
            None => self.stored_credential(&base_url),
        };
        let transport = Arc::new(HttpTransport::new(&base_url, credential)?);
        let key = self.cache_key_for(&base_url);
        // Before the first refresh after pairing, only the entry under the URL exists.
        let wanted = vec![key.clone(), normalize(&base_url)];
        self.attach_transport(transport, key, wanted, None).await
    }

    /// GET `/api/shell` and keeps the result for `shell()`.
    pub async fn refresh_shell(&self) -> Result<(), ClientError> {
        let (transport, ctx) = {
            let current = lock(&self.transport);
            let transport = current.clone().ok_or_else(|| ClientError::InvalidState {
                detail: "not attached".into(),
            })?;
            (transport, self.cache_ctx())
        };
        let used = Arc::clone(&transport);
        let asked = self.shell_asked.fetch_add(1, SeqCst) + 1;
        let snapshot: fondation_protocol::ShellSnapshot = self
            .authed(async move { transport.get_json("/api/shell").await })
            .await?;
        let mut view = ShellView::from(&snapshot);
        self.load_other_threads(&used, &mut view).await;
        let at = crate::cache::now_ms();
        // Held while the shell is stored: `attach` swaps the transport under the same lock.
        let current = lock(&self.transport);
        if !current.as_ref().is_some_and(|t| Arc::ptr_eq(t, &used)) {
            return Err(ClientError::Network {
                detail: "attached again while the shell loaded".into(),
            });
        }
        // `attach` bumps the generation under the `cache_key` lock, and so does the wipe of a
        // revoked or signed-out identity: a load that started before is not stored.
        let slot = lock(&self.cache_key);
        if self.attach_gen.load(SeqCst) != ctx.generation {
            return Err(ClientError::Network {
                detail: "attached again while the shell loaded".into(),
            });
        }
        {
            let mut shell = lock(&self.shell);
            // Two answers may cross on the way.
            if shell.asked > asked {
                return Ok(());
            }
            *shell = ShellState {
                view: Some(view.clone()),
                saved_at_ms: Some(at),
                asked,
            };
        }
        if let (Some(cache), Some(key)) = (&self.cache, ctx.key) {
            cache.put_shell(&key, view, at);
        }
        drop(slot);
        self.tell_system();
        Ok(())
    }

    pub fn shell(&self) -> Option<ShellView> {
        let mut view = lock(&self.shell).view.clone()?;
        let env = self.visit_env();
        self.visits.apply(&env, view.active_threads.iter_mut());
        Some(view)
    }

    /// When the shown shell was last confirmed by a daemon (Unix ms): the time of the last
    /// `refresh_shell`, or of the cached copy shown before any connection. `None` without a shell.
    pub fn shell_saved_at_ms(&self) -> Option<i64> {
        let state = lock(&self.shell);
        state.view.as_ref().and(state.saved_at_ms)
    }
}

impl FondationClient {
    /// The texts of the core name the machine of the shell shown.
    fn tell_system(&self) {
        let shell = lock(&self.shell);
        let environment = shell.view.as_ref().and_then(|v| v.environment.as_ref());
        crate::logic::machine_words::set_shown(environment.map(|e| e.os.as_str()));
    }

    /// Follows the end of a Connect tunnel: when it dies on its own while its transport is still
    /// the current one, the stream stops and the state says why (`SignInRequired` for a refused
    /// login, `AccountRootChanged` for a changed root, `Offline` plus a notice for a device that
    /// needs approval). A tunnel that was replaced or dropped changes nothing.
    pub(crate) fn watch_tunnel(
        &self,
        mut reason: tokio::sync::watch::Receiver<Option<crate::connect::relay::CloseReason>>,
        transport: std::sync::Weak<HttpTransport>,
    ) {
        let Some(rt) = self.runtime.as_ref() else {
            return;
        };
        let me = self.me.clone();
        rt.spawn(async move {
            let why = loop {
                if let Some(r) = *reason.borrow_and_update() {
                    break r;
                }
                if reason.changed().await.is_err() {
                    return;
                }
            };
            if let Some(client) = me.upgrade() {
                client.tunnel_ended(why, &transport);
            }
        });
    }

    fn tunnel_ended(&self, why: CloseReason, transport: &std::sync::Weak<HttpTransport>) {
        let ours = {
            let current = lock(&self.transport);
            match (current.as_ref(), transport.upgrade()) {
                (Some(a), Some(b)) => Arc::ptr_eq(a, &b),
                _ => false,
            }
        };
        if !ours {
            return;
        }
        self.halt_stream();
        tracing::warn!(?why, "connect tunnel ended");
        // Nothing to retry: the user must sign in again, sign out (root changed), or approve
        // this device on the machine. Each is surfaced once, for this tunnel.
        match why {
            CloseReason::AuthRefused => {
                self.transition(ConnectionState::SignInRequired, None, true);
            }
            CloseReason::RootChanged => {
                self.transition(ConnectionState::AccountRootChanged, None, true);
            }
            CloseReason::ApprovalRequired => {
                // The tunnel is gone: later calls say "not attached" instead of dialing its
                // dead loopback port.
                {
                    let mut current = lock(&self.transport);
                    if current
                        .as_ref()
                        .zip(transport.upgrade())
                        .is_some_and(|(a, b)| Arc::ptr_eq(a, &b))
                        && let Some(old) = current.take()
                    {
                        old.leave();
                    }
                }
                self.emit(ClientEvent::NoticePosted {
                    message: "This device must be approved on the machine before it can connect."
                        .into(),
                });
            }
        }
    }

    /// Closes the Connect tunnel in use, if any: the stream stops and the transport is dropped
    /// (the tunnel goes with it). The shell stays as it was.
    pub(crate) fn drop_tunnel(&self) {
        let tunneled = lock(&self.transport)
            .as_ref()
            .is_some_and(|t| t.bridge().is_some());
        if tunneled {
            self.halt_stream();
            if let Some(old) = lock(&self.transport).take() {
                old.leave();
            }
        }
    }

    /// Test support: lowers the tunnel's inbound caps (per stream, total) for the whole process.
    /// Never raises them past the production caps. Only built with the `test-hooks` feature.
    #[cfg(feature = "test-hooks")]
    #[doc(hidden)]
    pub fn set_inbound_limits(per_stream: u64, total: u64) {
        crate::connect::relay::set_inbound_limits(per_stream as usize, total as usize);
    }

    /// Port and secret of the Connect tunnel's loopback bridge, if attached through one. Test
    /// support: the bridge is for this client's own transport. Only built with the `test-hooks`
    /// feature.
    #[cfg(feature = "test-hooks")]
    #[doc(hidden)]
    pub fn bridge_endpoint(&self) -> Option<(u16, String)> {
        lock(&self.transport).as_ref().and_then(|t| t.bridge())
    }

    /// The part of an attach that does not depend on how the daemon is reached: `key` is the
    /// cache key of the daemon, `wanted` the cache keys to look the cached shell up under.
    /// Replacing the transport drops the old one, and with it a Connect tunnel it owned.
    /// `account_epoch` (Connect attaches): the value of `account_epoch` when the attach began;
    /// a sign-out since then refuses the install and drops the new transport.
    ///
    /// The transport stays installed when the first shell load fails: the error is returned,
    /// the client remains attached, and `start()` retries the load.
    pub(crate) async fn attach_transport(
        &self,
        transport: Arc<HttpTransport>,
        key: String,
        wanted: Vec<String>,
        account_epoch: Option<u64>,
    ) -> Result<(), ClientError> {
        let wanted = wanted.into_iter().fold(Vec::new(), |mut v, k| {
            if !v.contains(&k) {
                v.push(k);
            }
            v
        });
        let cached = self
            .read_cache(move |c| wanted.iter().find_map(|k| c.load_shell(Some(k))))
            .await
            .flatten()
            .map(|(_, view, at)| ShellState {
                view: Some(view),
                saved_at_ms: Some(at),
                asked: 0,
            })
            .unwrap_or_default();
        // The old stream goes before the transport is swapped, so it cannot run on the new one.
        // `Revoked` must not stick, or a later revoke goes unannounced; `start()` takes the
        // state from here.
        self.halt_stream();
        {
            let mut current = lock(&self.transport);
            if account_epoch.is_some_and(|e| e != self.account_epoch.load(SeqCst)) {
                return Err(ClientError::InvalidState {
                    detail: "signed out while attaching".into(),
                });
            }
            let mut slot = lock(&self.cache_key);
            let key_changed = slot.as_deref() != Some(key.as_str());
            let reset = match current.as_ref() {
                // The same daemon under another key (pairing gave it an environment id): what
                // is shown and saved belongs to the old key.
                Some(t) if t.same_base(&transport) => key_changed,
                // Another daemon: its shell is not ours to show, its cached one is.
                Some(_) => true,
                // First attach: the shell loaded at start belongs to another key.
                None => key_changed,
            };
            if reset {
                // The generation moves first, so nothing started before can seed or save.
                self.attach_gen.fetch_add(1, SeqCst);
                *lock(&self.shell) = cached;
                lock(&self.timelines).clear();
            }
            *slot = Some(key);
            if let Some(old) = current.replace(Arc::clone(&transport))
                && (reset || old.bridge().is_some())
            {
                // Transfers and sockets of the daemon left, or of the tunnel that goes now.
                old.leave();
            }
        }
        self.tell_system();
        self.transition(ConnectionState::Offline, None, true);
        tracing::info!("attached to daemon");
        self.refresh_shell().await
    }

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
        if *lock(&self.state) == ConnectionState::Incompatible {
            return Err(ClientError::ProtocolMismatch {
                got: self.protocol_got.load(SeqCst),
            });
        }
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

    /// The cache identity as of now: generation and key are read under the lock `attach` changes
    /// them under, so they always belong together. Work that started under a context checks it
    /// again (`cache_put_page`, the seeding) before it uses the cache.
    pub(crate) fn cache_ctx(&self) -> CacheCtx {
        let slot = lock(&self.cache_key);
        CacheCtx {
            generation: self.attach_gen.load(SeqCst),
            key: slot.clone(),
        }
    }

    /// Queues a page for the cache unless `attach` moved on since `ctx`.
    pub(crate) fn cache_put_page(
        &self,
        ctx: &CacheCtx,
        thread_id: &str,
        items: Vec<crate::ffi_types::TimelineItemView>,
    ) {
        let (Some(cache), Some(key)) = (&self.cache, &ctx.key) else {
            return;
        };
        let _slot = lock(&self.cache_key); // `attach` bumps the generation under this lock
        if self.attach_gen.load(SeqCst) == ctx.generation {
            cache.put_page(key, thread_id, items);
        }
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
        // The paired environment is gone: everything cached from it (the shell, the thread
        // pages), its token and the pointer to it. The next `new()` shows nothing of it. The
        // secure store comes last: one that throws must not keep the conversations.
        let store = &self.platform.secure_store;
        let env = store.get(CURRENT_ENV_KEY.into());
        let endpoint = store.get(CURRENT_ENDPOINT_KEY.into());
        if let Some(env) = &env {
            self.forget_cached(env, false);
            self.visits.forget(env);
        }
        if let Some(endpoint) = &endpoint {
            // Before the first refresh after pairing, the shell sits under the URL.
            self.forget_cached(&normalize(endpoint), false);
        }
        if let Some(env) = &env {
            crate::machines::forget(&**store, env);
        }
        store.remove(CURRENT_ENV_KEY.into());
        store.remove(CURRENT_ENDPOINT_KEY.into());
        tracing::warn!("device revoked");
    }

    /// Under which name the read state of the threads is kept: the environment of the shell shown,
    /// the same whatever way leads to it.
    pub(crate) fn visit_env(&self) -> String {
        let env = lock(&self.shell)
            .view
            .as_ref()
            .and_then(|v| Some(v.environment.as_ref()?.environment_id.clone()));
        env.or_else(|| lock(&self.cache_key).clone())
            .unwrap_or_default()
    }

    /// The last known activity of a thread, from the shell or from the thread when it is open.
    pub(crate) fn known_seq(&self, thread_id: &str) -> Option<u64> {
        let listed = lock(&self.shell).view.as_ref().and_then(|v| {
            let t = v.active_threads.iter().find(|t| t.id == thread_id)?;
            Some(t.last_seq)
        });
        let open = lock(&self.timelines)
            .threads
            .get(thread_id)
            .and_then(|t| Some(t.summary.as_ref()?.last_seq));
        listed.max(open)
    }

    /// Forgets what is cached under `key` (or every key starting with it, when `prefix`): the
    /// cache rows go, and when the client shows that key, so do its shell and timelines. The
    /// generation moves under the `cache_key` lock, so work that started before saves nothing.
    pub(crate) fn forget_cached(&self, key: &str, prefix: bool) {
        let slot = lock(&self.cache_key);
        let shown = slot
            .as_deref()
            .is_some_and(|k| if prefix { k.starts_with(key) } else { k == key });
        if shown {
            self.attach_gen.fetch_add(1, SeqCst);
            *lock(&self.shell) = ShellState::default();
            lock(&self.timelines).clear();
            self.tell_system();
        }
        // Queued under the lock: a page save checked against the new generation comes after.
        if let Some(cache) = &self.cache {
            if prefix {
                cache.delete_env_prefix(key);
            } else {
                cache.delete_env(key);
            }
        }
    }

    /// Hands an event to the observer queue (delivered on a thread of its own).
    pub(crate) fn emit(&self, event: ClientEvent) {
        self.events.push(event);
    }

    /// Moves to `next` and queues the event while the state lock is held, so the observer sees
    /// states in the order they were set. `epoch` (stream tasks): ignored once `stop()` or a new
    /// `attach` bumped the generation. `from_final`: may leave a final state (see `ConnectionState`).
    /// Returns whether the state changed.
    pub(crate) fn transition(
        &self,
        next: ConnectionState,
        epoch: Option<u64>,
        from_final: bool,
    ) -> bool {
        let mut state = lock(&self.state);
        if epoch.is_some_and(|g| g != self.stream_epoch.load(SeqCst)) {
            return false;
        }
        if *state == next || (state.is_final() && !from_final) {
            return false;
        }
        *state = next;
        self.emit(ClientEvent::ConnectionStateChanged { state: next });
        true
    }

    /// Cuts the stream task and invalidates its epoch; the state goes `Offline`. The slot lock is
    /// held throughout (order: slot, then state), so a concurrent `start()` sees the new epoch.
    pub(crate) fn halt_stream(&self) {
        let mut slot = lock(&self.stream_task);
        if let Some(h) = slot.take() {
            h.abort();
        }
        let mut state = lock(&self.state);
        self.stream_epoch.fetch_add(1, SeqCst);
        if !matches!(*state, ConnectionState::Offline) && !state.is_final() {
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
    fn a_tunnel_that_ends_late_only_touches_the_transport_it_belongs_to() {
        use crate::connect::relay::CloseReason;
        let client = make(Arc::new(Rec::default()));
        let old = Arc::new(HttpTransport::new("http://127.0.0.1:1", None).unwrap());
        let current = Arc::new(HttpTransport::new("http://127.0.0.1:2", None).unwrap());
        *lock(&client.transport) = Some(Arc::clone(&current));
        // The old tunnel died with a refused login after another attach replaced it: nothing.
        client.tunnel_ended(CloseReason::AuthRefused, &Arc::downgrade(&old));
        assert_eq!(client.connection_state(), ConnectionState::Offline);
        // A transport that is already gone changes nothing either.
        let gone = Arc::downgrade(&Arc::new(
            HttpTransport::new("http://127.0.0.1:3", None).unwrap(),
        ));
        client.tunnel_ended(CloseReason::RootChanged, &gone);
        assert_eq!(client.connection_state(), ConnectionState::Offline);
        // The current one's tunnel ending is reported.
        client.tunnel_ended(CloseReason::AuthRefused, &Arc::downgrade(&current));
        assert_eq!(client.connection_state(), ConnectionState::SignInRequired);
    }

    #[test]
    fn an_attach_that_began_before_a_sign_out_is_refused() {
        let client = make(Arc::new(Rec::default()));
        let t = Arc::new(HttpTransport::new("http://127.0.0.1:1", None).unwrap());
        // The epoch the attach read when it began is 1; a sign-out since made it 2.
        client.account_epoch.store(2, SeqCst);
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let err = rt
            .block_on(client.attach_transport(
                Arc::clone(&t),
                "k".into(),
                vec!["k".into()],
                Some(1),
            ))
            .unwrap_err();
        assert!(matches!(err, ClientError::InvalidState { .. }), "{err:?}");
        assert!(lock(&client.transport).is_none(), "nothing installed");
        assert_eq!(lock(&client.cache_key).as_deref(), None);
    }

    #[test]
    fn each_close_reason_maps_to_its_own_state() {
        let ended = |why| {
            let client = make(Arc::new(Rec::default()));
            let t = Arc::new(HttpTransport::new("http://127.0.0.1:1", None).unwrap());
            *lock(&client.transport) = Some(Arc::clone(&t));
            client.tunnel_ended(why, &Arc::downgrade(&t));
            client.connection_state()
        };
        // After a device approval end, the transport is gone: calls say "not attached".
        let client = make(Arc::new(Rec::default()));
        let t = Arc::new(HttpTransport::new("http://127.0.0.1:1", None).unwrap());
        *lock(&client.transport) = Some(Arc::clone(&t));
        client.tunnel_ended(CloseReason::ApprovalRequired, &Arc::downgrade(&t));
        assert!(lock(&client.transport).is_none());
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let err = rt.block_on(client.refresh_shell()).unwrap_err();
        assert!(
            matches!(err, ClientError::InvalidState { ref detail } if detail == "not attached"),
            "{err:?}"
        );
        assert_eq!(
            ended(CloseReason::AuthRefused),
            ConnectionState::SignInRequired
        );
        assert_eq!(
            ended(CloseReason::RootChanged),
            ConnectionState::AccountRootChanged
        );
        // A device waiting for approval is a notice, not a final state.
        assert_eq!(
            ended(CloseReason::ApprovalRequired),
            ConnectionState::Offline
        );
    }

    #[test]
    fn final_states_are_left_only_on_request() {
        let client = make(Arc::new(Rec::default()));
        for fin in [
            ConnectionState::Revoked,
            ConnectionState::Incompatible,
            ConnectionState::SignInRequired,
            ConnectionState::AccountRootChanged,
        ] {
            assert!(client.transition(fin, None, true));
            assert!(!client.transition(ConnectionState::Connecting, None, false));
            assert_eq!(client.connection_state(), fin);
            client.halt_stream();
            assert_eq!(client.connection_state(), fin, "stop() keeps {fin:?}");
            assert!(client.transition(ConnectionState::Offline, None, true));
        }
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
