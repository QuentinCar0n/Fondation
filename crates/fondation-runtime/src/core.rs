//! [`CoreRuntime`]: the state every part of the daemon shares (store, providers, terminals,
//! event bus, extension host), its descriptor and its pairing payload.
//!
//! Plan task 1.7a. `fondation_remote::FondationRuntime` wraps it (`Deref`) and keeps, until
//! tasks 1.7b and 1.7c, the state of the clusters that still live there (dispatch, restart
//! lifecycle, worktree gates, host control).

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};
use std::time::Instant;

use fondation_auth::{AssetStore, HostIdentity, PairingPayload, TicketStore};
use fondation_ext_api::{Hooks, Slots};
use fondation_git::GitService;
use fondation_orchestrator::OrchestratorState;
use fondation_protocol::{
    AuthScope, DomainEvent, EnvironmentDescriptor, PROTOCOL_VERSION, PreviewTabInfo, ThreadSummary,
};
use fondation_providers::ProviderRegistry;
use fondation_pty::PtyManager;
use fondation_store::FondationStore;
use parking_lot::Mutex;
use tokio::sync::broadcast;

use crate::command_ring;
use crate::dispatch::DispatchExecutor;
use crate::sys::{current_rss_kb, detect_tailscale_ip_passive, now_ms};
use crate::thread::worktree_gates::WorktreeGates;
use crate::{ExtensionApprovals, ExtensionRegistry, StoreHost};

/// Version this daemon reports (descriptor, update checks).
pub const DAEMON_VERSION: &str = match option_env!("FONDATION_BUILD_VERSION") {
    Some(v) => v,
    None => env!("CARGO_PKG_VERSION"),
};

/// Capability announcing thread triage.
pub const TRIAGE_CAPABILITY: &str = "triage";
/// Capability announcing one-time scheduled tasks.
pub const ONE_TIME_SCHEDULES_CAPABILITY: &str = "oneTimeSchedules";

/// Simulators and devices (`/api/devices*`, the agent's device tools, the device stream).
pub const SIMULATORS_FEATURE: &str = "simulators";
/// Remote control of this Mac (Jumpspace, `/api/desktop/*`).
pub const REMOTE_DESKTOP_FEATURE: &str = "remote_desktop";
/// The Apple Mail connector.
pub const APPLE_MAIL_FEATURE: &str = "apple_mail";
/// Control of the Mac app (`/api/host/*`).
pub const HOST_APP_FEATURE: &str = "host_app";
/// Bot computer use (`/mcp/computer/{thread_id}`).
pub const COMPUTER_USE_FEATURE: &str = "computer_use";

/// Mac-only features. Announced as capabilities on macOS only; on Windows their routes
/// answer 501 with the name as `feature` (fondation-remote `unsupported.rs`).
pub const UNIX_ONLY_FEATURES: &[&str] = &[
    SIMULATORS_FEATURE,
    REMOTE_DESKTOP_FEATURE,
    APPLE_MAIL_FEATURE,
    HOST_APP_FEATURE,
    COMPUTER_USE_FEATURE,
];

/// Optional features announced in the environment descriptor.
/// Test configuration only: `FONDATION_TEST_DROP_CAPABILITIES` (comma list) hides some of them, so a
/// client can show the states of an older environment without an old build.
pub fn environment_capabilities() -> Vec<String> {
    #[allow(unused_mut)]
    let mut caps: Vec<String> = vec![
        TRIAGE_CAPABILITY.into(),
        ONE_TIME_SCHEDULES_CAPABILITY.into(),
    ];
    #[cfg(target_os = "macos")]
    caps.extend(UNIX_ONLY_FEATURES.iter().map(|f| f.to_string()));
    #[cfg(any(debug_assertions, feature = "test-faults"))]
    if let Ok(drop) = std::env::var("FONDATION_TEST_DROP_CAPABILITIES") {
        caps.retain(|c| !drop.split(',').any(|d| d.trim() == c));
    }
    caps
}

/// In-memory bounded ring buffer for live command output (NEVER stored in SQLite).
#[derive(Default)]
pub struct CommandOutputHub {
    /// Bounded in commands and in total bytes (see `command_ring`).
    buffers: Mutex<command_ring::CommandRings>,
    tx: Option<broadcast::Sender<(String, u64, Vec<u8>)>>,
    /// Output is kept in memory: commands from before this instant have lost theirs.
    kept_since_ms: i64,
}

impl CommandOutputHub {
    pub fn new() -> Self {
        let (tx, _) = broadcast::channel(512);
        Self {
            buffers: Mutex::new(command_ring::CommandRings::default()),
            tx: Some(tx),
            kept_since_ms: now_ms(),
        }
    }

    /// Whether any output of this command is still held.
    pub fn contains(&self, command_id: &str) -> bool {
        self.buffers.lock().contains(command_id)
    }

    /// The command reported an exit code: its output is evicted before that of running ones.
    pub fn mark_finished(&self, command_id: &str) {
        self.buffers.lock().mark_finished(command_id, now_ms());
    }

    pub fn kept_since_ms(&self) -> i64 {
        self.kept_since_ms
    }

    pub fn push(&self, command_id: &str, chunk: &[u8]) {
        let mut rings = self.buffers.lock();
        let seq = rings.push(command_id, chunk, now_ms()) as u64;
        if let Some(tx) = &self.tx {
            let _ = tx.send((command_id.to_string(), seq, chunk.to_vec()));
        }
    }

    pub fn snapshot(&self, command_id: &str) -> Vec<u8> {
        self.buffers.lock().snapshot(command_id)
    }

    pub fn subscribe(&self) -> broadcast::Receiver<(String, u64, Vec<u8>)> {
        self.tx
            .as_ref()
            .expect("CommandOutputHub initialized")
            .subscribe()
    }
}

/// Where a thread runs and which provider drives it (subset of `ThreadSummary`).
#[derive(Clone)]
pub struct ThreadLocation {
    pub project_id: String,
    pub worktree_path: Option<String>,
    pub provider_instance_id: String,
}

/// In-memory index of project roots and thread locations. Built once from the store, then
/// kept exact by applying the `Project*` / `Thread*` events of every dispatch (all project
/// and thread writes go through `dispatch`). Saves a full `load_orchestrator_state()` scan
/// (every turn item of every thread, deserialized) on each diff / git / file request.
#[derive(Default)]
pub struct LocationIndex {
    pub projects: HashMap<String, String>,
    pub threads: HashMap<String, ThreadLocation>,
}

impl LocationIndex {
    pub fn from_state(st: &OrchestratorState) -> Self {
        let mut idx = Self::default();
        for p in st.projects.values() {
            idx.projects.insert(p.id.clone(), p.root_path.clone());
        }
        for t in st.threads.values() {
            idx.upsert_thread(t);
        }
        idx
    }

    fn upsert_thread(&mut self, t: &ThreadSummary) {
        self.threads.insert(
            t.id.clone(),
            ThreadLocation {
                project_id: t.project_id.clone(),
                worktree_path: t.worktree_path.clone(),
                provider_instance_id: t.provider_instance_id.clone(),
            },
        );
    }

    pub fn apply(&mut self, ev: &DomainEvent) {
        match ev {
            DomainEvent::ProjectUpserted(p) => {
                self.projects.insert(p.id.clone(), p.root_path.clone());
            }
            DomainEvent::ProjectDeleted { project_id } => {
                self.projects.remove(project_id);
            }
            DomainEvent::ThreadUpserted(t) => self.upsert_thread(t),
            DomainEvent::ThreadDeleted { thread_id } => {
                self.threads.remove(thread_id);
            }
            _ => {}
        }
    }
}

/// Core Fondation Ultra runtime shared by HTTP, Binary WS, JSON WS, Scheduler, and MCP.
pub struct CoreRuntime {
    pub identity: HostIdentity,
    pub store: Arc<FondationStore>,
    pub assets: Arc<AssetStore>,
    pub git: Arc<GitService>,
    pub pty: Arc<PtyManager>,
    pub providers: Arc<ProviderRegistry>,
    pub tickets: Arc<TicketStore>,
    pub output_hub: Arc<CommandOutputHub>,
    pub events_tx: broadcast::Sender<(u64, DomainEvent)>,
    pub preview_tabs: Mutex<Vec<PreviewTabInfo>>,
    pub http_port: u16,
    pub started_at: Instant,
    /// Extension hook points, registered before the server starts (`fondation-ext-api`).
    pub hooks: Hooks,
    /// Shared services extensions publish and find by type (`BotsRuntime`...).
    pub slots: Slots,
    /// Lazily built; `None` until the first lookup. Dispatch applies its events to it.
    pub locations: Mutex<Option<LocationIndex>>,
    /// Cancelled at shutdown: the background loops (schedulers, tickers, pruners) end then
    /// instead of running, and holding the runtime, forever.
    pub shutdown: tokio_util::sync::CancellationToken,
    /// Hosted extensions: enabled state, routes, `/api/extensions`.
    pub extensions: Arc<ExtensionRegistry>,
    /// Serializes decision and commit of every command (dispatch.rs).
    pub dispatch_lock: Mutex<()>,
    /// The assembly's part of a dispatch: effects, titles, settle (dispatch.rs).
    pub(crate) dispatch_executor: OnceLock<Arc<dyn DispatchExecutor>>,
    /// Worktree creations a thread's first turn waits for (B6, thread/worktree_gates.rs).
    pub worktree_gates: WorktreeGates,
}

impl CoreRuntime {
    pub fn new(
        identity: HostIdentity,
        store: Arc<FondationStore>,
        assets: Arc<AssetStore>,
        providers: Arc<ProviderRegistry>,
        http_port: u16,
    ) -> Self {
        let _ = store.retire_pending_outbox_on_startup();
        // Load persisted custom providers into registry on startup
        if let Ok(cfgs) = store.list_provider_configs() {
            for c in cfgs {
                if c.enabled {
                    providers.register_from_config(&c);
                } else {
                    // A persisted disabled config wins over built-in defaults.
                    providers.remove(&c.instance_id);
                }
            }
        }
        let (events_tx, _) = broadcast::channel(1024);
        // Extension approvals and notices go out live on the event bus.
        let approvals = Arc::new(ExtensionApprovals::new(Some(events_tx.clone())));
        let extensions = Arc::new(ExtensionRegistry::new(
            Arc::clone(&store),
            Arc::new(StoreHost::with_approvals(
                Arc::clone(&store),
                Arc::clone(&approvals),
            )),
        ));
        extensions.set_approvals(approvals);
        Self {
            identity,
            store,
            assets,
            git: Arc::new(GitService::default()),
            pty: Arc::new(PtyManager::default()),
            providers,
            tickets: Arc::new(TicketStore::default()),
            output_hub: Arc::new(CommandOutputHub::new()),
            events_tx,
            preview_tabs: Mutex::new(Vec::new()),
            http_port,
            started_at: Instant::now(),
            hooks: Hooks::default(),
            slots: Slots::default(),
            locations: Mutex::new(None),
            shutdown: tokio_util::sync::CancellationToken::new(),
            extensions,
            dispatch_lock: Mutex::new(()),
            dispatch_executor: OnceLock::new(),
            worktree_gates: WorktreeGates::default(),
        }
    }

    /// Waits for `wait`, or returns `None` once the runtime shuts down (`shutdown`).
    pub async fn until_shutdown<F: std::future::Future>(&self, wait: F) -> Option<F::Output> {
        tokio::select! {
            biased;
            _ = self.shutdown.cancelled() => None,
            out = wait => Some(out),
        }
    }

    pub fn descriptor(&self) -> EnvironmentDescriptor {
        let hostname = machine_name(|k| std::env::var(k).ok());
        let ts_ip = detect_tailscale_ip_passive();
        let mut routes = vec![
            format!("ws://127.0.0.1:{}/ws", self.http_port),
            format!("ws://127.0.0.1:{}/ws-json", self.http_port),
        ];
        if let Some(ip) = &ts_ip {
            routes.push(format!("ws://{ip}:{}/ws", self.http_port));
        }
        EnvironmentDescriptor {
            environment_id: self.identity.environment_id.clone(),
            name: hostname.clone(),
            hostname,
            os: std::env::consts::OS.into(),
            arch: std::env::consts::ARCH.into(),
            always_on: false,
            // Test configuration only: FONDATION_TEST_PROTOCOL_VERSION announces another protocol so a
            // client can show "Client not supported" without an old build.
            protocol_version: std::env::var("FONDATION_TEST_PROTOCOL_VERSION")
                .ok()
                .and_then(|v| v.parse().ok())
                .unwrap_or(PROTOCOL_VERSION),
            min_protocol_version: fondation_protocol::MIN_PROTOCOL_VERSION,
            daemon_version: DAEMON_VERSION.into(),
            idle_rss_kb: current_rss_kb(),
            routes,
            tailscale_ip: ts_ip,
            // No QUIC listener: the field stays in the descriptor for older clients.
            quic_port: None,
            capabilities: environment_capabilities(),
            extensions: self.extensions.descriptors(),
        }
    }

    pub fn pairing_payload(&self, host_ip: &str) -> PairingPayload {
        PairingPayload {
            environment_id: self.identity.environment_id.clone(),
            endpoint: format!("http://{}:{}", host_ip, self.http_port),
            host_pubkey_b64: self.identity.public_key_b64(),
            secret: self
                .tickets
                .mint("paired-client".into(), AuthScope::ALL.to_vec(), 3600),
        }
    }

    /// Runs `f` on the location index, building it from the store if needed. On a miss the
    /// index is rebuilt once (covers rows written outside `dispatch`, e.g. in tests).
    pub fn with_locations<T>(&self, f: impl Fn(&LocationIndex) -> Option<T>) -> Option<T> {
        let mut guard = self.locations.lock();
        if let Some(idx) = guard.as_ref()
            && let Some(v) = f(idx)
        {
            return Some(v);
        }
        let st = self.store.load_orchestrator_state().ok()?;
        let idx = guard.insert(LocationIndex::from_state(&st));
        f(idx)
    }

    /// Applies committed events to the location index when it is built.
    pub fn apply_to_locations<'a>(&self, events: impl IntoIterator<Item = &'a DomainEvent>) {
        if let Some(idx) = self.locations.lock().as_mut() {
            for ev in events {
                idx.apply(ev);
            }
        }
    }

    pub fn resolve_thread_cwd(&self, thread_id: &str) -> Option<PathBuf> {
        self.with_locations(|idx| {
            let t = idx.threads.get(thread_id)?;
            if let Some(wt) = &t.worktree_path {
                return Some(PathBuf::from(wt));
            }
            idx.projects.get(&t.project_id).map(PathBuf::from)
        })
    }

    /// Root of the project a thread belongs to (not its worktree).
    pub fn thread_project_root(&self, thread_id: &str) -> Option<PathBuf> {
        self.with_locations(|idx| {
            let t = idx.threads.get(thread_id)?;
            idx.projects.get(&t.project_id).map(PathBuf::from)
        })
    }

    pub fn resolve_project_root(&self, project_id: &str) -> Option<PathBuf> {
        self.with_locations(|idx| idx.projects.get(project_id).map(PathBuf::from))
    }

    /// The folders the user added, as written: every project root and thread worktree. What a
    /// request names is opened on a share only inside one of them
    /// (`fondation_platform::drive_path::check`).
    pub fn known_folders(&self) -> Vec<PathBuf> {
        self.with_locations(|idx| {
            let worktrees = idx
                .threads
                .values()
                .filter_map(|t| t.worktree_path.as_ref());
            Some(
                idx.projects
                    .values()
                    .chain(worktrees)
                    .map(PathBuf::from)
                    .collect(),
            )
        })
        .unwrap_or_default()
    }

    /// Provider instance currently bound to a thread.
    pub fn thread_provider(&self, thread_id: &str) -> Option<String> {
        self.with_locations(|idx| {
            idx.threads
                .get(thread_id)
                .map(|t| t.provider_instance_id.clone())
        })
    }
}

/// Name of this machine for clients: `HOSTNAME`, then `HOST`; on Windows then `COMPUTERNAME`
/// (set for every session) and `Windows`; elsewhere `Mac`.
fn machine_name(var: impl Fn(&str) -> Option<String>) -> String {
    let fallback = if cfg!(windows) {
        var("COMPUTERNAME")
            .filter(|v| !v.is_empty())
            .unwrap_or_else(|| "Windows".into())
    } else {
        "Mac".into()
    };
    var("HOSTNAME").or_else(|| var("HOST")).unwrap_or(fallback)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn machine_name_falls_back_to_the_computer_name_on_windows() {
        let only = |name: &'static str| move |k: &str| (k == name).then(|| "DESK-7".to_string());
        assert_eq!(machine_name(only("HOSTNAME")), "DESK-7");
        assert_eq!(machine_name(only("HOST")), "DESK-7");
        let want = if cfg!(windows) { "DESK-7" } else { "Mac" };
        assert_eq!(machine_name(only("COMPUTERNAME")), want);
        let none = if cfg!(windows) { "Windows" } else { "Mac" };
        assert_eq!(machine_name(|_| None), none);
    }

    #[test]
    fn command_output_hub_tells_lost_output_from_silence() {
        let hub = CommandOutputHub::new();
        assert!(!hub.contains("cmd_1"));
        hub.push("cmd_1", b"hello");
        assert!(hub.contains("cmd_1"));
        assert!(hub.kept_since_ms() > 0 && hub.kept_since_ms() <= now_ms());
    }

    fn core(dir: &std::path::Path) -> CoreRuntime {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        CoreRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
    }

    #[test]
    fn descriptor_os_matches_build() {
        let dir = tempfile::tempdir().unwrap();
        let d = core(dir.path()).descriptor();
        assert_eq!(d.os, std::env::consts::OS);
        for f in UNIX_ONLY_FEATURES {
            assert_eq!(
                d.capabilities.iter().any(|c| c == f),
                cfg!(target_os = "macos"),
                "{f}: {:?}",
                d.capabilities
            );
        }
    }

    #[cfg(windows)]
    #[test]
    fn windows_descriptor_has_no_simulators() {
        let dir = tempfile::tempdir().unwrap();
        let d = core(dir.path()).descriptor();
        assert_eq!(d.os, "windows");
        assert!(
            !d.capabilities.iter().any(|c| c == SIMULATORS_FEATURE),
            "{:?}",
            d.capabilities
        );
        assert!(d.capabilities.iter().any(|c| c == TRIAGE_CAPABILITY));
    }
}
