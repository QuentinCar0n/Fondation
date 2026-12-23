use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Instant;

use clap::{Parser, Subcommand};
use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{CommandEnvelope, OrchestrationCommand};
use fondation_providers::{
    ClaudeCliAdapter, CodexAppServerAdapter, ProviderRegistry, ReplayAdapter, default_acp_registry,
};
use fondation_remote::{FondationRuntime, current_rss_kb, detect_tailscale_ip_passive, serve_http};
use fondation_store::FondationStore;

mod bench;
mod cli_daemon;
mod connect_cmd;
mod data_dir_lock;
mod import_settings;
#[cfg(windows)]
mod leftovers;
mod log_filter;
mod log_rotation;
mod login_path;
mod service_cmd;
mod update_cmd;

/// Resolves on the first SIGTERM or SIGINT, with its name. Windows: Ctrl+C, Ctrl+Break, the
/// console closing, logoff, shutdown, or a restart asked in process (`host_app::stop_requested`).
/// Under the launcher, Ctrl+C and Ctrl+Break are not listened to: the hidden console is shared
/// with agents, and one sent to the whole console must not end the daemon (the handler of
/// `process::accept_ctrl_c` takes them). Close, logoff and shutdown still stop it.
async fn stop_signal() -> &'static str {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        match signal(SignalKind::terminate()) {
            Ok(mut term) => tokio::select! {
                _ = term.recv() => "SIGTERM",
                _ = tokio::signal::ctrl_c() => "SIGINT",
            },
            Err(_) => {
                let _ = tokio::signal::ctrl_c().await;
                "SIGINT"
            }
        }
    }
    #[cfg(windows)]
    {
        use tokio::signal::windows::{ctrl_break, ctrl_close, ctrl_logoff, ctrl_shutdown};
        let supervised = fondation_platform::daemon::supervised();
        let ctrl_c = async {
            if supervised {
                std::future::pending::<()>().await;
            }
            let _ = tokio::signal::ctrl_c().await;
        };
        // A handler that cannot be installed never fires.
        let brk = async {
            if supervised {
                return std::future::pending().await;
            }
            match ctrl_break() {
                Ok(mut s) => s.recv().await,
                Err(_) => std::future::pending().await,
            }
        };
        let close = async {
            match ctrl_close() {
                Ok(mut s) => s.recv().await,
                Err(_) => std::future::pending().await,
            }
        };
        let logoff = async {
            match ctrl_logoff() {
                Ok(mut s) => s.recv().await,
                Err(_) => std::future::pending().await,
            }
        };
        let shutdown = async {
            match ctrl_shutdown() {
                Ok(mut s) => s.recv().await,
                Err(_) => std::future::pending().await,
            }
        };
        tokio::select! {
            _ = ctrl_c => "CTRL_C",
            _ = brk => "CTRL_BREAK",
            _ = close => "CTRL_CLOSE",
            _ = logoff => "CTRL_LOGOFF",
            _ = shutdown => "CTRL_SHUTDOWN",
            _ = fondation_remote::host_app::stop_requested() => "restart",
        }
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = tokio::signal::ctrl_c().await;
        "SIGINT"
    }
}

/// `fondationd --version`: semver and the commit the binary was built from.
const VERSION_LINE: &str = env!("FONDATION_VERSION_LINE");

#[derive(Parser)]
#[command(
    name = "fondationd",
    version = VERSION_LINE,
    about = "Fondation: Rust control plane daemon and CLI (macOS, Linux, iOS clients)"
)]
struct Cli {
    #[arg(long, global = true)]
    data_dir: Option<PathBuf>,
    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// Start the Fondation daemon (HTTP + Binary WS + JSON WS + QUIC + MCP + Scheduler)
    Up {
        #[arg(long, default_value = "127.0.0.1")]
        host: String,
        #[arg(long, default_value_t = 7433)]
        port: u16,
        #[arg(long)]
        share: bool,
    },
    /// Generate a QR pairing URI for iPhone / iPad / Mac
    Pair {
        #[arg(long)]
        host: Option<String>,
        #[arg(long, default_value_t = 7433)]
        port: u16,
    },
    /// Check local environment, providers, Tailscale IP, and daemon health
    Doctor,
    /// Manage the logon background service (macOS launchd `com.ultra.fondationd`, Windows
    /// scheduled task `Fondation\fondationd`)
    Service {
        #[command(subcommand)]
        action: ServiceAction,
    },
    /// Manage threads directly from the CLI
    Thread {
        #[command(subcommand)]
        action: ThreadAction,
    },
    /// Manage registered projects from the CLI
    Project {
        #[command(subcommand)]
        action: ProjectAction,
    },
    /// Print storage, event count, and RSS diagnostics (or compact SQLite with --vacuum)
    Diagnostics {
        #[arg(long)]
        vacuum: bool,
    },
    /// Prepare a triage session and print the prompt to paste in a new thread
    Triage,
    /// Run performance benchmarks (cold start, idle RSS, N-thread scaling, wire budget)
    Bench {
        #[arg(long, default_value_t = 10)]
        threads: usize,
        /// Quiet seconds after the workload, for the idle CPU and memory measures
        #[arg(long, default_value_t = 0)]
        idle_secs: u64,
        /// Budgets file (perf-budgets.toml): exit 1 when a measure is over its budget
        #[arg(long)]
        budgets: Option<PathBuf>,
        /// Long-history scenario: this many more threads with `--history-items` items each
        #[arg(long, default_value_t = 0)]
        history_threads: usize,
        #[arg(long, default_value_t = 5_000)]
        history_items: usize,
    },
    /// Update this fondationd from the signed manifest of the latest GitHub Release
    Update {
        /// Only report whether an update is available
        #[arg(long)]
        check: bool,
        /// Release channel: stable or beta
        #[arg(long, default_value = "stable", env = "FONDATION_UPDATE_CHANNEL")]
        channel: String,
        /// Restore the binary kept by the previous update, and the database copy taken before
        /// the schema migration that binary cannot read (stop the daemon first)
        #[arg(long, conflicts_with = "check")]
        rollback: bool,
        /// Manifest URL overriding GitHub Releases (mirror, local server, file://)
        #[arg(long)]
        manifest_url: Option<String>,
    },
    /// Fondation Connect: link this machine to your account, show its state, or unlink it
    Connect {
        /// Port of the running daemon (default: 7433, then the app's 50338)
        #[arg(long, global = true)]
        port: Option<u16>,
        #[command(subcommand)]
        action: ConnectAction,
    },
    /// Import the settings of another desktop agent app into this data directory, with a backup
    #[command(name = "import-settings")]
    ImportSettings {
        /// Print the plan without writing anything
        #[arg(long)]
        dry_run: bool,
        /// Restore the values kept before the first import
        #[arg(long, conflicts_with = "dry_run")]
        undo: bool,
        /// User data folder of the source app (default: its folder under the home folder)
        #[arg(long)]
        source_dir: Option<PathBuf>,
        /// Also write the Mac app preferences (`defaults`, domain exported first); quit the app before
        #[arg(long)]
        mac_defaults: bool,
        /// Print the plan as JSON
        #[arg(long)]
        json: bool,
    },
}

#[derive(Subcommand)]
enum ConnectAction {
    /// Relay, LAN direct path, devices and last contact with Fondation Connect
    Status {
        /// Print the raw state as JSON
        #[arg(long)]
        json: bool,
    },
    /// Print a code to approve in Fondation on your Mac or iPhone, then wait for it
    Link {
        /// Fondation Connect service address
        #[arg(long, env = "FONDATION_CONNECT_URL", default_value = connect_cmd::DEFAULT_ACCOUNT_URL)]
        account_url: String,
        /// Expected account root fingerprint (Settings > Fondation Connect on your Mac)
        #[arg(long)]
        root: Option<String>,
        /// Print the code and return without waiting
        #[arg(long)]
        no_wait: bool,
    },
    /// Remove this machine from your account (frees its host space) and forget the link
    Unlink {
        /// Forget the link on this machine only, when the service cannot be reached
        #[arg(long)]
        local: bool,
    },
}

#[derive(Subcommand)]
enum ServiceAction {
    #[cfg(not(windows))]
    Install {
        #[arg(long, default_value_t = 7433)]
        port: u16,
        #[arg(long)]
        share: bool,
    },
    /// Install the logon task and start it. An option that is not given (--data-dir included)
    /// keeps what the installed task has
    #[cfg(windows)]
    Install {
        /// Port of the daemon (7433 for a new task)
        #[arg(long)]
        port: Option<u16>,
        /// Listen on every network interface
        #[arg(long, conflicts_with = "no_share")]
        share: bool,
        /// Listen on this PC only
        #[arg(long)]
        no_share: bool,
    },
    Uninstall,
    Status,
}

#[derive(Subcommand)]
enum ThreadAction {
    List,
    Read { thread_id: String },
    Search { query: String },
    Settle { thread_id: String },
}

#[derive(Subcommand)]
enum ProjectAction {
    List,
    Add { name: String, root_path: PathBuf },
}

/// `~/.fondation/userdata` (Unix), `%LOCALAPPDATA%\Fondation\data` (Windows).
fn default_data_dir() -> PathBuf {
    fondation_platform::paths::default_data_dir().unwrap_or_else(|e| {
        eprintln!("fondationd: no default data directory ({e}); pass --data-dir");
        std::process::exit(1);
    })
}

/// Fetches the model manifest once an hour (10 s timeout) and keeps it only when
/// its `updatedAt` is newer. `FONDATION_MODEL_MANIFEST_REFRESH=0` turns it off (offline tests).
async fn refresh_model_manifest() {
    if std::env::var("FONDATION_MODEL_MANIFEST_REFRESH").is_ok_and(|v| v == "0") {
        return;
    }
    let Ok(client) = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(10))
        .user_agent("fondation")
        .build()
    else {
        return;
    };
    loop {
        let fetched = async {
            let resp = client
                .get(fondation_providers::model_catalog::MANIFEST_URL)
                .send()
                .await
                .ok()?;
            resp.error_for_status()
                .ok()?
                .json::<serde_json::Value>()
                .await
                .ok()
        }
        .await;
        match fetched {
            Some(m) if fondation_providers::model_catalog::install(m.clone()) => tracing::info!(
                updated_at = %fondation_providers::model_catalog::current_updated_at(),
                "model_manifest_updated"
            ),
            Some(_) => tracing::debug!("model_manifest_unchanged"),
            None => tracing::debug!("model_manifest_fetch_failed"),
        }
        tokio::time::sleep(std::time::Duration::from_secs(3600)).await;
    }
}

/// Keeps the providers' live model lists fresh without an app open: every 30 minutes a status
/// pass lets each provider read its list again when older than its cache (Claude `initialize`,
/// `codex debug models`). A model the provider adds to the account shows at the next
/// `GET /api/providers` (model picker, Settings > Providers).
async fn refresh_provider_models(providers: Arc<ProviderRegistry>) {
    loop {
        tokio::time::sleep(std::time::Duration::from_secs(30 * 60)).await;
        let _ = providers.list_statuses().await;
    }
}

/// Whether this process registers the scripted `replay` agent, decided once from the data
/// directory (`try_init_runtime`).
static REPLAY_ENABLED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// The scripted `replay` provider is a test and demo tool (see [`replay_policy`]).
fn replay_enabled() -> bool {
    REPLAY_ENABLED.load(std::sync::atomic::Ordering::Relaxed)
}

/// The user's own data directories: the Mac app's (not on Windows) and the CLI default.
fn user_data_dirs() -> Vec<PathBuf> {
    #[cfg_attr(windows, allow(unused_mut))]
    let mut dirs = vec![default_data_dir()];
    #[cfg(not(windows))]
    if let Some(home) = dirs::home_dir() {
        dirs.push(home.join("Library/Application Support/Fondation"));
    }
    dirs
}

/// Whether the scripted `replay` agent runs on `data_dir`. `FONDATION_ENABLE_REPLAY=1` (the E2E
/// bench and the test scripts) always turns it on. Otherwise a debug or standalone daemon gets
/// it on a throwaway directory only: on the user's own data (the Mac app's folder, the CLI
/// default) a dev daemon once created a "replay" thread that the user's app could never run
/// (issue #6). The app's embedded release daemon never gets it.
fn replay_policy(data_dir: &Path, enable_flag: bool, embedded: bool, debug: bool) -> bool {
    if enable_flag {
        return true;
    }
    let same = |a: &Path, b: &Path| {
        a == b || matches!((a.canonicalize(), b.canonicalize()), (Ok(x), Ok(y)) if x == y)
    };
    let user_data = user_data_dirs().iter().any(|d| same(d, data_dir));
    !user_data && (debug || !embedded)
}

/// Test configuration only: scripted agents and nothing else. The E2E user bench sets it so a
/// thread created in the app with its default provider never starts a real, paid agent, and the
/// throwaway daemon does not pick up the user's Claude accounts.
fn replay_only() -> bool {
    replay_enabled() && std::env::var("FONDATION_REPLAY_ONLY").is_ok_and(|v| v == "1")
}

/// Windows: who else can read the data directory of this `up`, to log.
#[cfg(windows)]
static DATA_DIR_WARNING: std::sync::OnceLock<String> = std::sync::OnceLock::new();

/// Server mode only: one daemon per data directory. A second `fondationd up` on the same directory
/// ends here with one line and `EXIT_DATA_DIR_LOCKED`, before it touches the store or the index.
fn lock_data_dir_or_exit(data_dir: &Path) -> Arc<data_dir_lock::DataDirLock> {
    // Windows: a data directory created here is private to the user, and one that others can
    // write to is refused before anything in it is read.
    #[cfg(windows)]
    match data_dir_lock::prepare_data_dir(data_dir) {
        Ok(None) => {}
        // Logged once the log is open (`async_main`).
        Ok(Some(warning)) => {
            let _ = DATA_DIR_WARNING.set(warning);
        }
        Err(why) => {
            eprintln!("fondationd: {why}");
            std::process::exit(why.exit_code());
        }
    }
    match data_dir_lock::DataDirLock::acquire(data_dir) {
        Ok(lock) => Arc::new(lock),
        Err(data_dir_lock::LockError::Held) => {
            eprintln!(
                "fondationd: data directory {} is locked by another fondationd (see {} for its pid and port)",
                data_dir.display(),
                data_dir_lock::SIDECAR_FILE
            );
            std::process::exit(data_dir_lock::EXIT_DATA_DIR_LOCKED);
        }
        Err(e) => {
            eprintln!(
                "fondationd: cannot lock data directory {}: {e}",
                data_dir.display()
            );
            std::process::exit(1);
        }
    }
}

/// Socket address for `--host` and `--port`. `"{host}:{port}"` did not parse for an IPv6
/// address (`::1:3773`) and the daemon panicked; brackets are accepted too.
fn bind_addr(host: &str, port: u16) -> Result<SocketAddr, String> {
    let bare = host.trim_start_matches('[').trim_end_matches(']');
    let ip: std::net::IpAddr = match bare {
        "localhost" => std::net::Ipv4Addr::LOCALHOST.into(),
        h => h.parse().map_err(|_| {
            format!("--host {host:?} is not an IP address (example: 127.0.0.1 or ::1)")
        })?,
    };
    Ok(SocketAddr::new(ip, port))
}

/// Writes `daemon.json` once our own listener answers `/api/health` with this daemon's identity
/// (`serve_http` binds inside, so the bound listener is observed from outside). Checking the
/// identity keeps another process that holds the port from being published as ours.
fn spawn_sidecar_writer(
    lock: Arc<data_dir_lock::DataDirLock>,
    bind_host: &str,
    port: u16,
    environment_id: String,
) {
    if port == 0 {
        tracing::warn!("daemon_sidecar_skipped_ephemeral_port");
        return;
    }
    let host = match bind_host {
        "0.0.0.0" | "::" => "127.0.0.1".to_string(),
        h if h.contains(':') => format!("[{h}]"),
        h => h.to_string(),
    };
    let url = format!("http://{host}:{port}/api/health");
    tokio::spawn(async move {
        let Ok(client) = reqwest::Client::builder()
            .timeout(std::time::Duration::from_secs(2))
            .no_proxy()
            .build()
        else {
            return;
        };
        for _ in 0..600 {
            let ours = async {
                let v = client
                    .get(&url)
                    .send()
                    .await
                    .ok()?
                    .json::<serde_json::Value>()
                    .await
                    .ok()?;
                Some(v.get("environment_id")?.as_str()? == environment_id)
            }
            .await
            .unwrap_or(false);
            if ours {
                match lock.write_sidecar(Some(port)) {
                    Ok(()) => tracing::info!(port, "daemon_sidecar_written"),
                    Err(e) => tracing::warn!(error = %e, "daemon_sidecar_write_failed"),
                }
                return;
            }
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        }
        tracing::warn!(port, "daemon_sidecar_not_written");
    });
}

/// A CLI read that failed: the error on stderr, exit 1 (never a panic).
fn or_exit<T, E: std::fmt::Display>(r: Result<T, E>) -> T {
    r.unwrap_or_else(|e| {
        eprintln!("fondationd: {e}");
        std::process::exit(1);
    })
}

/// Exit code of a CLI command run through the daemon: the refusal on stderr, 1.
fn report_via_daemon(r: Result<(), String>) -> i32 {
    match r {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("{e}");
            1
        }
    }
}

async fn thread_via_daemon(d: &cli_daemon::Daemon, action: ThreadAction) -> i32 {
    report_via_daemon(
        async {
            match action {
                ThreadAction::List => {
                    let shell = d.get("/api/shell").await?;
                    for t in shell["active_threads"].as_array().into_iter().flatten() {
                        println!(
                            "{} | {:14} | +{} -{} | {}",
                            t["id"].as_str().unwrap_or_default(),
                            t["provider_instance_id"].as_str().unwrap_or_default(),
                            t["diff_added"],
                            t["diff_removed"],
                            t["title"].as_str().unwrap_or_default()
                        );
                    }
                }
                ThreadAction::Read { thread_id } => {
                    let page = d.get(&format!("/api/threads/{thread_id}")).await?;
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&page).map_err(|e| e.to_string())?
                    );
                }
                ThreadAction::Search { query } => {
                    let hits = d.get(&cli_daemon::search_path(&query)).await?;
                    for h in hits.as_array().into_iter().flatten() {
                        println!(
                            "{}#{} ({}): {}",
                            h["thread_id"].as_str().unwrap_or_default(),
                            h["ordinal"],
                            h["thread_title"].as_str().unwrap_or_default(),
                            h["snippet"].as_str().unwrap_or_default()
                        );
                    }
                }
                ThreadAction::Settle { thread_id } => {
                    d.dispatch(&CommandEnvelope {
                        idempotency_key: format!("cli_settle_{thread_id}"),
                        command: OrchestrationCommand::SettleThread {
                            thread_id: thread_id.clone(),
                            settled: true,
                        },
                    })
                    .await?;
                    println!("Settled {thread_id}");
                }
            }
            Ok(())
        }
        .await,
    )
}

async fn project_via_daemon(d: &cli_daemon::Daemon, action: ProjectAction) -> i32 {
    report_via_daemon(
        async {
            match action {
                ProjectAction::List => {
                    let shell = d.get("/api/shell").await?;
                    for p in shell["projects"].as_array().into_iter().flatten() {
                        println!(
                            "{} [{}] {} -> {}",
                            p["id"].as_str().unwrap_or_default(),
                            p["monogram"].as_str().unwrap_or_default(),
                            p["name"].as_str().unwrap_or_default(),
                            p["root_path"].as_str().unwrap_or_default()
                        );
                    }
                }
                ProjectAction::Add { name, root_path } => {
                    let pid = format!("prj_{}", uuid::Uuid::now_v7().simple());
                    d.dispatch(&CommandEnvelope {
                        idempotency_key: format!("cli_add_{pid}"),
                        command: OrchestrationCommand::CreateProject {
                            project_id: pid.clone(),
                            name,
                            root_path: root_path.display().to_string(),
                        },
                    })
                    .await?;
                    println!("Added project {pid}");
                }
            }
            Ok(())
        }
        .await,
    )
}

async fn diagnostics_via_daemon(d: &cli_daemon::Daemon, vacuum: bool) -> i32 {
    report_via_daemon(
        async {
            if vacuum {
                d.post("/api/diagnostics/reclaim", &serde_json::json!({}))
                    .await?;
                println!("SQLite space reclaimed by the running daemon.");
            }
            let report = d.get("/api/diagnostics").await?;
            println!(
                "{}",
                serde_json::to_string_pretty(&report).map_err(|e| e.to_string())?
            );
            Ok(())
        }
        .await,
    )
}

/// A CLI command: the daemon's refusal goes to stderr and the process exits 1 (no panic).
fn dispatch_or_exit(
    rt: &Arc<FondationRuntime>,
    envelope: CommandEnvelope,
) -> fondation_protocol::CommandReceipt {
    rt.dispatch(envelope).unwrap_or_else(|e| {
        eprintln!("{e}");
        std::process::exit(1);
    })
}

/// A CLI command: a store that cannot open is reported on stderr and the process exits 1.
/// It fills a missing search index and seeds known accounts before returning, as before.
fn init_runtime(data_dir: &Path, port: u16) -> Arc<FondationRuntime> {
    let rt = try_init_runtime(data_dir, port).unwrap_or_else(|e| {
        eprintln!("fondationd: {e}");
        std::process::exit(1);
    });
    if let Err(e) = rt.store.rebuild_search_if_pending() {
        tracing::warn!(error = %e, "search_index_rebuild_failed");
    }
    seed_known_claude_accounts(&rt.store);
    rt
}

/// Claude accounts another desktop agent app already knows ("Claude", "Claude Work"), created
/// once.
fn seed_known_claude_accounts(store: &FondationStore) {
    let Some(home) = std::env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|_| !replay_only())
    else {
        return;
    };
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    let created = fondation_remote::provider_accounts::seed_claude_accounts(store, &home, now);
    if !created.is_empty() {
        tracing::info!(count = created.len(), "claude_accounts_seeded");
    }
}

/// Boot work that used to run before the listener was bound (plan task 1.9, audit C9). It
/// runs on the blocking pool, so `/api/health` answers while it goes on:
/// - the search index refill from SQLite (`/api/diagnostics` says `search_rebuilding`);
/// - the Claude accounts another desktop agent app already knows, created once;
/// - SEC2: provider variable values an older build kept in clear move to the Keychain.
fn spawn_boot_work(store: Arc<FondationStore>) {
    tokio::task::spawn_blocking(move || {
        // Test hook: holds the refill so a test sees the daemon answer during it.
        if let Some(ms) = std::env::var("FONDATION_TEST_SEARCH_REBUILD_DELAY_MS")
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .filter(|_| store.search_rebuilding())
        {
            std::thread::sleep(std::time::Duration::from_millis(ms));
        }
        let t0 = Instant::now();
        match store.rebuild_search_if_pending() {
            Ok(true) => tracing::info!(
                duration_ms = t0.elapsed().as_millis() as u64,
                "search_index_rebuilt"
            ),
            Ok(false) => {}
            Err(e) => tracing::warn!(error = %e, "search_index_rebuild_failed"),
        }
        seed_known_claude_accounts(&store);
        fondation_remote::secret_providers::env_values::migrate_clear_values(&store);
    });
}

/// Windows: the first command run on a missing data directory (`doctor`, `pair`, `thread`...)
/// makes it private, as `up` does. Elsewhere nothing: the files are at 0600.
fn make_private_data_dir(_dir: &Path) -> Result<(), String> {
    #[cfg(windows)]
    data_dir_lock::create_private_if_missing(_dir)
        .map_err(|e| format!("cannot create data directory {}: {e}", _dir.display()))?;
    Ok(())
}

/// Opens identity, store and assets. Never panics: the daemon reports a store it cannot open
/// instead of crash-looping under launchd `KeepAlive` (audit C1).
fn try_init_runtime(data_dir: &Path, port: u16) -> Result<Arc<FondationRuntime>, String> {
    make_private_data_dir(data_dir)?;
    let identity = HostIdentity::load_or_create(&data_dir.join("identity.json"))
        .map_err(|e| format!("cannot load the host identity: {e}"))?;
    // A missing search index is refilled after the listener is bound (`spawn_boot_work`).
    let store = Arc::new(
        FondationStore::open_deferring_search(data_dir)
            .map_err(|e| format!("cannot open the database: {e}"))?,
    );
    let assets = Arc::new(
        AssetStore::new(data_dir.join("assets"))
            .map_err(|e| format!("cannot open the asset store: {e}"))?,
    );
    // Settings import keys of earlier versions move to their current names.
    fondation_remote::settings_import::migrate_legacy_keys(&store, import_settings::now_ms());
    // Model manifest: our cached copy wins over the bundled one and the legacy copy when newer.
    fondation_providers::model_catalog::set_cache_path(data_dir.join("model-manifest.json"));
    // Claude sessions get deny rules for the daemon's credential files (SEC1).
    fondation_providers::claude_permissions::protect_files(
        fondation_remote::local_guard::credential_files(data_dir),
    );
    let flag = |k: &str| std::env::var(k).is_ok_and(|v| v == "1");
    let replay = replay_policy(
        data_dir,
        flag("FONDATION_ENABLE_REPLAY"),
        flag("FONDATION_EMBEDDED"),
        cfg!(debug_assertions),
    );
    REPLAY_ENABLED.store(replay, std::sync::atomic::Ordering::Relaxed);
    let reg = Arc::new(ProviderRegistry::default());
    if replay_enabled() {
        reg.register(Arc::new(ReplayAdapter::new("replay")));
        // Test configuration only: a second scripted agent with another label and driver, to change
        // a thread's provider for real (Context handoff pending) without a paid agent.
        if std::env::var("FONDATION_TEST_PROVIDER_B").is_ok_and(|v| v == "1") {
            reg.register(Arc::new(ReplayAdapter::new_alt("replay-alt")));
        }
    }
    if !replay_only() {
        reg.register(Arc::new(ClaudeCliAdapter::new("claude-default", None)));
        reg.register(Arc::new(CodexAppServerAdapter::new("codex-default", None)));
        for acp in default_acp_registry() {
            if acp.enabled {
                reg.register_from_config(&acp);
            }
        }
    }
    Ok(FondationRuntime::new(identity, store, assets, reg, port))
}

fn main() {
    // Before any thread exists (parsing starts none): the launcher's flag is read once and kept
    // out of the environment of terminals and agents; on Windows a supervised `up` puts its pid
    // there instead (`FONDATION_DAEMON_PID`, for `service install` and `uninstall`).
    let cli = Cli::parse();
    fondation_platform::daemon::take_supervised_env_for_up(matches!(
        cli.command,
        Commands::Up { .. }
    ));
    #[cfg(all(windows, debug_assertions))]
    take_restart_after_update_hook();
    // Before any thread exists: give a GUI-launched daemon the user's real PATH, and on Windows
    // a HOME (the logon task starts it without one).
    login_path::ensure_home();
    login_path::enrich_process_path();
    #[cfg(windows)]
    if matches!(cli.command, Commands::Up { .. }) {
        leftovers::at_up_start();
        // A `fondationd update` from the command line may replace this program while it runs:
        // its self-update then asks for a restart instead of updating again.
        fondation_remote::self_update::remember_own_binary();
    }
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(worker_threads())
        .enable_all()
        .build()
        .expect("tokio runtime")
        .block_on(async_main(cli));
}

/// Windows debug builds: `FONDATION_TEST_RESTART_AFTER_UPDATE=1` was set at start.
#[cfg(all(windows, debug_assertions))]
static RESTART_AFTER_UPDATE_HOOK: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

/// Windows debug builds: reads the test hook once and removes it from the environment, so the
/// daemon started again after the restart does not restart again. Before any thread exists.
#[cfg(all(windows, debug_assertions))]
fn take_restart_after_update_hook() {
    const VAR: &str = "FONDATION_TEST_RESTART_AFTER_UPDATE";
    let Some(value) = std::env::var_os(VAR) else {
        return;
    };
    RESTART_AFTER_UPDATE_HOOK.store(value == "1", std::sync::atomic::Ordering::SeqCst);
    // SAFETY: called at the start of `main`, before any thread exists.
    unsafe { std::env::remove_var(VAR) };
}

/// What `fondationd up` does once its graceful shutdown is over.
#[derive(Debug, PartialEq, Eq)]
enum AfterStop {
    /// End with this code.
    Exit(i32),
    /// Start the binary again in place (no supervisor to do it).
    ReexecInPlace,
}

/// `reexec`: a restart was asked (a client, or a self-update). `supervised`: the Windows launcher
/// runs this daemon and starts it again when it exits with `EXIT_RESTART_REQUESTED`.
fn after_stop(reexec: bool, supervised: bool) -> AfterStop {
    if !reexec {
        AfterStop::Exit(0)
    } else if cfg!(windows) && supervised {
        AfterStop::Exit(fondation_platform::daemon::EXIT_RESTART_REQUESTED)
    } else {
        AfterStop::ReexecInPlace
    }
}

/// Async worker threads. Tokio starts one per core (18 on an M5 Max), all idle at rest: the
/// daemon mostly waits on sockets, pipes and timers, the store sits behind one SQLite connection
/// lock, and git, search and devices go to the blocking pool. Four keep a stream, a page load and
/// two agents in parallel. `FONDATION_WORKER_THREADS` overrides it.
fn worker_threads() -> usize {
    let cores = std::thread::available_parallelism().map_or(4, |n| n.get());
    std::env::var("FONDATION_WORKER_THREADS")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .filter(|n| *n > 0)
        .unwrap_or_else(|| cores.min(4))
}

async fn async_main(cli: Cli) {
    let t0 = Instant::now();
    // Windows, before any child starts: the launcher starts the daemon in a new process group,
    // which ignores Ctrl+C and passes that on to every terminal and agent. Under the launcher a
    // console-wide Ctrl+C or Ctrl+Break is also taken here (see `stop_signal`).
    if matches!(cli.command, Commands::Up { .. })
        && let Err(e) =
            fondation_platform::process::accept_ctrl_c(fondation_platform::daemon::supervised())
    {
        eprintln!("fondationd: cannot restore Ctrl+C: {e}");
    }
    let explicit_data_dir = cli.data_dir.clone();
    let data_dir = cli.data_dir.unwrap_or_else(default_data_dir);
    // Before anything opens a file of the data directory (traces, store, index). CLI subcommands
    // run next to a live daemon and take no lock.
    let data_dir_lock =
        matches!(cli.command, Commands::Up { .. }).then(|| lock_data_dir_or_exit(&data_dir));
    {
        use tracing_subscriber::layer::SubscriberExt;
        use tracing_subscriber::util::SubscriberInitExt;
        // `axum::rejection` stays off whatever RUST_LOG says (log_filter.rs).
        let filter = log_filter::daemon_filter(std::env::var("RUST_LOG").ok().as_deref());
        // The daemon records its spans (Settings > Diagnostics) and exports them over OTLP when set.
        let traces = matches!(cli.command, Commands::Up { .. })
            .then(|| fondation_remote::observability::install(&data_dir));
        let registry = tracing_subscriber::registry()
            .with(filter)
            .with(tracing_subscriber::fmt::layer())
            .with(traces);
        // Windows: no launchd stdout redirection; `up` writes logs\fondationd.log itself.
        #[cfg(windows)]
        let registry = registry.with(
            matches!(cli.command, Commands::Up { .. })
                .then(|| match log_rotation::daemon_log_file(&data_dir) {
                    Ok(f) => Some(f),
                    Err(e) => {
                        eprintln!("fondationd: no log file: {e}");
                        None
                    }
                })
                .flatten()
                .map(|f| {
                    tracing_subscriber::fmt::layer()
                        .with_ansi(false)
                        .fmt_fields(log_rotation::FileFields::default())
                        .with_writer(f)
                }),
        );
        registry.init();
    }
    #[cfg(windows)]
    if let Some(warning) = DATA_DIR_WARNING.get() {
        tracing::warn!("{warning}");
    }
    // A panicking request or task is logged once and isolated; the daemon keeps running. Each
    // panic is also kept, redacted, under diagnostics/panics (OPS2).
    fondation_remote::panic_guard::store::set_data_dir(&data_dir);
    fondation_remote::panic_guard::install_hook();
    // fondationd.log and fondationd.err.log: rotated at 10 MiB, three generations (OPS4).
    if matches!(cli.command, Commands::Up { .. }) {
        log_rotation::start(&data_dir);
    }

    match cli.command {
        Commands::Connect { port, action } => {
            let action = match action {
                ConnectAction::Status { json } => connect_cmd::Action::Status { json },
                ConnectAction::Link {
                    account_url,
                    root,
                    no_wait,
                } => connect_cmd::Action::Link {
                    account_url,
                    root,
                    no_wait,
                },
                ConnectAction::Unlink { local } => connect_cmd::Action::Unlink { local },
            };
            std::process::exit(
                connect_cmd::run(connect_cmd::Args {
                    port,
                    data_dir: explicit_data_dir,
                    action,
                })
                .await,
            );
        }
        Commands::Update {
            check,
            channel,
            rollback,
            manifest_url,
        } => {
            let code = update_cmd::run(update_cmd::UpdateArgs {
                check,
                channel,
                rollback,
                manifest_url,
                data_dir: data_dir.clone(),
            })
            .await;
            std::process::exit(code);
        }
        Commands::ImportSettings {
            dry_run,
            undo,
            source_dir,
            mac_defaults,
            json,
        } => {
            or_exit(make_private_data_dir(&data_dir));
            let code = import_settings::run(
                &data_dir,
                import_settings::Args {
                    dry_run,
                    undo,
                    source_dir,
                    mac_defaults,
                    json,
                },
            );
            std::process::exit(code);
        }
        Commands::Up { host, port, share } => {
            let bind_host = if share { "0.0.0.0".to_string() } else { host };
            let rt = match try_init_runtime(&data_dir, port) {
                Ok(rt) => rt,
                Err(reason) => {
                    // Stay up and say why on every request: exiting makes launchd restart the
                    // daemon in a loop and the apps only see "cannot connect".
                    tracing::error!(error = %reason, "store_open_failed");
                    eprintln!("fondationd: {reason}");
                    let addr = match bind_addr(&bind_host, port) {
                        Ok(addr) => addr,
                        Err(e) => {
                            eprintln!("fondationd: {e}");
                            std::process::exit(2);
                        }
                    };
                    // Windows: who holds the directory, for `service install` (no port: clients
                    // have no daemon to talk to).
                    #[cfg(windows)]
                    if let Some(lock) = &data_dir_lock
                        && let Err(e) = lock.write_sidecar(None)
                    {
                        tracing::warn!(error = %e, "daemon_sidecar_write_failed");
                    }
                    let remove_sidecar = || {
                        if let Some(lock) = &data_dir_lock {
                            lock.remove_sidecar();
                        }
                    };
                    tokio::select! {
                        served = fondation_remote::store_unavailable::serve(addr, reason) => {
                            if let Err(e) = served {
                                eprintln!("fondationd: cannot serve on {addr}: {e}");
                            }
                            remove_sidecar();
                            std::process::exit(1);
                        }
                        _ = stop_signal() => {
                            remove_sidecar();
                            std::process::exit(0)
                        }
                    }
                }
            };
            #[cfg(windows)]
            if let Err(e) = fondation_providers::use_notes_folder(&data_dir) {
                tracing::warn!(error = %e, "session_notes_folder_failed");
            }
            // Turns a previous daemon left running (crash, update, quit) end before clients
            // connect, so no thread stays "working" forever. Only the daemon does this: CLI
            // subcommands share `init_runtime` with a daemon that may still be running.
            // Thread worktrees of older builds leave the repository (worktree_migration.rs).
            // First: a turn resumed below starts in its thread's worktree, so that worktree
            // must already sit at its final path. Resuming first started the agent in the old,
            // just-moved folder and the turn failed ("Can't access working directory").
            fondation_remote::worktree_migration::migrate_legacy_worktrees(rt.core());
            fondation_remote::boot_recovery::reconcile_interrupted_runs(&rt);
            // Threads a test daemon left on its scripted agent move to a real account (issue #6).
            let moved = fondation_remote::provider_route::migrate_test_instance_threads(rt.core());
            if moved > 0 {
                tracing::info!(count = moved, "test_instance_threads_migrated");
            }
            // SIGTERM and SIGINT run the clean shutdown below, not the browser's exit handler.
            fondation_remote::restart_resume::claim_exit_signals();
            let boot_ms = t0.elapsed().as_secs_f64() * 1000.0;
            println!(
                "Fondation daemon ready in {:.1} ms (RSS: {:.1} MiB, env: {})",
                boot_ms,
                current_rss_kb() as f64 / 1024.0,
                rt.identity.environment_id
            );
            if let Some(ts) = detect_tailscale_ip_passive() {
                println!("Tailscale IP (passive): {ts}");
            }
            // Test hook, Windows debug builds only, never on the user's data folder: the restart
            // a self-update asks once the new binary is installed (`windows_update_e2e`).
            #[cfg(all(windows, debug_assertions))]
            if RESTART_AFTER_UPDATE_HOOK.load(std::sync::atomic::Ordering::SeqCst)
                && replay_policy(&data_dir, false, false, true)
            {
                fondation_remote::self_update::restart_on_new_binary();
            }
            if share {
                // Peers that are not on this machine must send `Authorization: Bearer <token>`.
                // The token is never printed or served over HTTP: read it from the file.
                match fondation_remote::local_guard::ensure_token(&data_dir) {
                    Ok(_) => println!(
                        "Remote clients need the API token in {}",
                        fondation_remote::local_guard::token_path(&data_dir).display()
                    ),
                    Err(e) => eprintln!("API token unavailable ({e}): remote clients are refused"),
                }
                let pair_host = detect_tailscale_ip_passive().unwrap_or_else(|| "127.0.0.1".into());
                let payload = rt.pairing_payload(&pair_host);
                println!("Pairing URI: {}", payload.to_uri());
            }
            tokio::spawn(refresh_model_manifest());
            tokio::spawn(refresh_provider_models(Arc::clone(&rt.providers)));
            // Page Usage : index des journaux d'agents gardé sur disque, préchauffé au démarrage.
            fondation_usage::scan::set_scan_cache_path(
                data_dir.join(fondation_remote::usage_summary::SCAN_FILE),
            );
            if let Some(home) = std::env::var_os("HOME").map(PathBuf::from) {
                fondation_remote::usage_summary::spawn_prewarm(Arc::clone(&rt.store), home);
            }
            let addr = match bind_addr(&bind_host, port) {
                Ok(addr) => addr,
                Err(e) => {
                    eprintln!("fondationd: {e}");
                    std::process::exit(2);
                }
            };
            spawn_boot_work(Arc::clone(&rt.store));
            // Off the boot path: it reads every project folder, and one on the Desktop or in
            // Documents waits on the macOS privacy prompt until the user answers it.
            let core = Arc::clone(rt.core());
            tokio::task::spawn_blocking(move || {
                fondation_remote::worktree_migration::exclude_legacy_folders(&core)
            });
            let lock = data_dir_lock.expect("server mode holds the data directory lock");
            spawn_sidecar_writer(
                Arc::clone(&lock),
                &bind_host,
                port,
                rt.identity.environment_id.clone(),
            );
            // SIGTERM (launchctl kickstart -k, launchd stop, update) or Ctrl-C: the running turns
            // are drained, persisted and stopped so the next boot resumes them
            // (fondation_remote::restart_resume), instead of dying with the process.
            tokio::select! {
                served = serve_http(Arc::clone(&rt), addr) => {
                    if let Err(e) = served {
                        // `exit` skips destructors: take the sidecar away by hand.
                        lock.remove_sidecar();
                        eprintln!("fondationd: cannot serve on {addr}: {e}");
                        std::process::exit(1);
                    }
                }
                signal = stop_signal() => {
                    let drain = fondation_remote::restart_resume::drain_window();
                    let report =
                        fondation_remote::restart_resume::graceful_shutdown(&rt, drain).await;
                    println!(
                        "Fondation daemon stopping ({signal}): {} turn(s) finished, {} interrupted for resume, {} ms",
                        report.drained,
                        report.interrupted.len(),
                        report.elapsed_ms
                    );
                    // Release the simulators this daemon's agent-device drove.
                    fondation_remote::stop_agent_device_daemon(&data_dir);
                    lock.remove_sidecar();
                    // "Restart Fondation service" from a phone, with no launchd job to start
                    // the daemon again (host_app.rs): start afresh in place.
                    match after_stop(
                        fondation_remote::host_app::reexec_requested(),
                        fondation_platform::daemon::supervised(),
                    ) {
                        AfterStop::Exit(code) => {
                            // Windows: the launcher starts the daemon again at once; the lock
                            // goes first.
                            #[cfg(windows)]
                            if code == fondation_platform::daemon::EXIT_RESTART_REQUESTED {
                                lock.release();
                                println!("Fondation daemon restarting through its launcher");
                            }
                            std::process::exit(code);
                        }
                        AfterStop::ReexecInPlace => {
                            // Windows: without a launcher, the lock goes first so the new
                            // process can take it.
                            #[cfg(windows)]
                            lock.release();
                            println!("Fondation daemon restarting in place");

                            let err = fondation_remote::host_app::reexec_self();
                            eprintln!("fondationd: restart in place failed: {err}");
                            std::process::exit(0);
                        }
                    }
                }
            }
        }
        Commands::Pair { host, port } => {
            let h = host.or_else(detect_tailscale_ip_passive).unwrap_or_else(|| {
                eprintln!(
                    "This link is for an app on this computer only (127.0.0.1). For another device, with a daemon that listens on the network (--share): fondationd pair --host <address of this computer>"
                );
                "127.0.0.1".into()
            });
            // A live daemon owns the data directory (and the search index lock): opening the
            // runtime here panicked with `LockBusy`, and a ticket minted in this process would
            // be unknown to that daemon anyway. Ask the daemon for the pairing link instead.
            if let Some(d) = cli_daemon::live_daemon(&data_dir).await {
                let host_q: String = h
                    .bytes()
                    .map(|b| match b {
                        b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'.' | b'-' | b'_' | b':' => {
                            (b as char).to_string()
                        }
                        _ => format!("%{b:02X}"),
                    })
                    .collect();
                match d.get(&format!("/api/pair?host={host_q}")).await {
                    Ok(v) => {
                        let field = |k: &str| v.get(k).and_then(|x| x.as_str()).unwrap_or("");
                        let env_id = v
                            .pointer("/payload/environment_id")
                            .and_then(|x| x.as_str())
                            .unwrap_or("");
                        println!("Environment: {env_id}");
                        println!("Fingerprint: {}", field("fingerprint"));
                        println!("Pairing URI: {}", field("uri"));
                    }
                    Err(e) => {
                        eprintln!("fondationd pair: the running daemon refused: {e}");
                        std::process::exit(1);
                    }
                }
                return;
            }
            let rt = init_runtime(&data_dir, port);
            let payload = rt.pairing_payload(&h);
            println!("Environment: {}", payload.environment_id);
            println!("Fingerprint: {}", rt.identity.fingerprint());
            println!("Pairing URI: {}", payload.to_uri());
        }
        Commands::Doctor => {
            let rt = init_runtime(&data_dir, 7433);
            println!("Fondation Doctor");
            println!("  Environment ID : {}", rt.identity.environment_id);
            println!("  Data directory : {}", data_dir.display());
            println!(
                "  RSS (current)  : {:.2} MiB",
                current_rss_kb() as f64 / 1024.0
            );
            println!(
                "  Tailscale IP   : {}",
                detect_tailscale_ip_passive().unwrap_or_else(|| "none".into())
            );
            for st in rt.providers.list_statuses().await {
                println!(
                    "  Provider {:15} ({:6}) : {} {}",
                    st.instance_id,
                    st.driver_kind,
                    if st.available { "OK" } else { "not found" },
                    st.version.unwrap_or_default()
                );
            }
        }
        // Windows: the scheduled task, with its checks (service_cmd.rs).
        #[cfg(windows)]
        Commands::Service { action } => {
            let action = match action {
                ServiceAction::Install {
                    port,
                    share,
                    no_share,
                } => service_cmd::Action::Install(service_cmd::Options {
                    data_dir: explicit_data_dir.clone(),
                    port,
                    share: (share || no_share).then_some(share),
                }),
                ServiceAction::Uninstall => service_cmd::Action::Uninstall,
                ServiceAction::Status => service_cmd::Action::Status,
            };
            std::process::exit(service_cmd::run(action, explicit_data_dir.as_deref()).await);
        }
        #[cfg(not(windows))]
        Commands::Service { action } => {
            use fondation_platform::service::{self, ServiceSpec, ServiceStatus};

            #[cfg(target_os = "macos")]
            let job = service::launchd_plist_path().display().to_string();
            #[cfg(not(target_os = "macos"))]
            let job = service::TASK_NAME.to_string();
            let fail = |what: &str, e: std::io::Error| -> ! {
                eprintln!("fondationd service {what}: {e}");
                std::process::exit(1);
            };
            match action {
                ServiceAction::Install { port, share } => {
                    let exe = std::env::current_exe().expect("current_exe");
                    // The plist never named the data directory: it keeps its text.
                    let args = service_cmd::service_args(port, share, None);
                    let spec = ServiceSpec {
                        exe,
                        args,
                        data_dir: data_dir.clone(),
                    };
                    if let Err(e) = service::install(&spec) {
                        fail("install", e);
                    }
                    if cfg!(target_os = "macos") {
                        println!("Installed & loaded launchd service at {job}");
                    } else {
                        println!("Installed and started scheduled task {job}");
                    }
                }
                ServiceAction::Uninstall => {
                    if let Err(e) = service::uninstall() {
                        fail("uninstall", e);
                    }
                    if cfg!(target_os = "macos") {
                        println!("Uninstalled launchd service {job}");
                    } else {
                        println!("Uninstalled scheduled task {job}");
                    }
                }
                ServiceAction::Status => {
                    let st = service::status().unwrap_or_else(|e| fail("status", e));
                    let installed = st != ServiceStatus::NotInstalled;
                    if cfg!(target_os = "macos") {
                        println!("Plist installed: {installed} ({job})");
                    } else {
                        let running = matches!(st, ServiceStatus::Installed { running: true });
                        println!(
                            "Scheduled task installed: {installed}, running: {running} ({job})"
                        );
                    }
                }
            }
        }
        Commands::Thread { action } => {
            // C9: a live daemon owns the directory: go through it, never a second store.
            if let Some(d) = cli_daemon::live_daemon(&data_dir).await {
                std::process::exit(thread_via_daemon(&d, action).await);
            }
            let rt = init_runtime(&data_dir, 7433);
            match action {
                ThreadAction::List => {
                    let shell = or_exit(rt.store.get_shell_snapshot(rt.descriptor()));
                    for t in shell.active_threads {
                        println!(
                            "{} | {:14} | +{} -{} | {}",
                            t.id, t.provider_instance_id, t.diff_added, t.diff_removed, t.title
                        );
                    }
                }
                ThreadAction::Read { thread_id } => {
                    let page = or_exit(rt.store.get_thread_page(&thread_id, None, 50));
                    println!("{}", serde_json::to_string_pretty(&page).unwrap());
                }
                ThreadAction::Search { query } => {
                    let hits = or_exit(rt.store.search(&query, 20));
                    for h in hits {
                        println!(
                            "{}#{} ({}): {}",
                            h.thread_id, h.ordinal, h.thread_title, h.snippet
                        );
                    }
                }
                ThreadAction::Settle { thread_id } => {
                    dispatch_or_exit(
                        &rt,
                        CommandEnvelope {
                            idempotency_key: format!("cli_settle_{thread_id}"),
                            command: OrchestrationCommand::SettleThread {
                                thread_id: thread_id.clone(),
                                settled: true,
                            },
                        },
                    );
                    println!("Settled {thread_id}");
                }
            }
        }
        Commands::Project { action } => {
            if let Some(d) = cli_daemon::live_daemon(&data_dir).await {
                std::process::exit(project_via_daemon(&d, action).await);
            }
            let rt = init_runtime(&data_dir, 7433);
            match action {
                ProjectAction::List => {
                    let shell = or_exit(rt.store.get_shell_snapshot(rt.descriptor()));
                    for p in shell.projects {
                        println!("{} [{}] {} -> {}", p.id, p.monogram, p.name, p.root_path);
                    }
                }
                ProjectAction::Add { name, root_path } => {
                    let pid = format!("prj_{}", uuid::Uuid::now_v7().simple());
                    dispatch_or_exit(
                        &rt,
                        CommandEnvelope {
                            idempotency_key: format!("cli_add_{pid}"),
                            command: OrchestrationCommand::CreateProject {
                                project_id: pid.clone(),
                                name,
                                root_path: root_path.display().to_string(),
                            },
                        },
                    );
                    println!("Added project {pid}");
                }
            }
        }
        Commands::Triage => match make_private_data_dir(&data_dir)
            .map_err(std::io::Error::other)
            .and_then(|()| fondation_remote::triage::prepare_for_cli(&data_dir))
        {
            Ok(p) => {
                println!("Triage session: {}", p.session_dir);
                println!("Start a thread without a project and send:\n\n{}", p.prompt);
            }
            Err(e) => {
                eprintln!("Could not write the triage session files: {e}");
                std::process::exit(1);
            }
        },
        Commands::Diagnostics { vacuum } => {
            if let Some(d) = cli_daemon::live_daemon(&data_dir).await {
                std::process::exit(diagnostics_via_daemon(&d, vacuum).await);
            }
            let rt = init_runtime(&data_dir, 7433);
            if vacuum {
                or_exit(rt.store.reclaim_space());
                println!("SQLite WAL truncated and VACUUM completed.");
            }
            println!(
                "{}",
                serde_json::to_string_pretty(&rt.diagnostics()).unwrap()
            );
        }
        Commands::Bench {
            threads,
            idle_secs,
            budgets,
            history_threads,
            history_items,
        } => {
            let history = (history_threads > 0).then_some((history_threads, history_items));
            let code = bench::run(threads, idle_secs, budgets.as_deref(), history).await;
            std::process::exit(code);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{AfterStop, after_stop, bind_addr, default_data_dir, replay_policy};

    /// A restart (from a client or after a self-update) exits with `EXIT_RESTART_REQUESTED` under
    /// the Windows launcher, which starts the new binary at once; elsewhere, or unsupervised, the
    /// daemon starts again in place.
    #[test]
    fn a_restart_under_the_launcher_exits_with_the_restart_code() {
        assert_eq!(after_stop(false, false), AfterStop::Exit(0));
        assert_eq!(after_stop(false, true), AfterStop::Exit(0));
        assert_eq!(after_stop(true, false), AfterStop::ReexecInPlace);
        if cfg!(windows) {
            assert_eq!(after_stop(true, true), AfterStop::Exit(76));
        } else {
            assert_eq!(after_stop(true, true), AfterStop::ReexecInPlace);
        }
    }

    #[test]
    fn replay_never_runs_on_the_users_data_unless_asked() {
        #[cfg_attr(windows, allow(unused_mut))]
        let mut user_dirs = vec![default_data_dir()];
        #[cfg(not(windows))]
        user_dirs.push(
            dirs::home_dir()
                .unwrap()
                .join("Library/Application Support/Fondation"),
        );
        for user_dir in user_dirs {
            for (embedded, debug) in [(false, false), (false, true), (true, false), (true, true)] {
                assert!(
                    !replay_policy(&user_dir, false, embedded, debug),
                    "{user_dir:?} embedded={embedded} debug={debug}"
                );
            }
            assert!(replay_policy(&user_dir, true, true, false), "the flag wins");
        }
        let scratch = tempfile::tempdir().unwrap();
        assert!(
            replay_policy(scratch.path(), false, false, false),
            "standalone test daemon"
        );
        assert!(
            replay_policy(scratch.path(), false, true, true),
            "debug build"
        );
        assert!(
            !replay_policy(scratch.path(), false, true, false),
            "embedded release"
        );
    }

    #[test]
    fn bind_addr_accepts_ipv4_ipv6_and_localhost() {
        assert_eq!(
            bind_addr("127.0.0.1", 3773).unwrap().to_string(),
            "127.0.0.1:3773"
        );
        assert_eq!(bind_addr("0.0.0.0", 1).unwrap().to_string(), "0.0.0.0:1");
        assert_eq!(bind_addr("::1", 3773).unwrap().to_string(), "[::1]:3773");
        assert_eq!(bind_addr("[::]", 3773).unwrap().to_string(), "[::]:3773");
        assert_eq!(
            bind_addr("localhost", 80).unwrap().to_string(),
            "127.0.0.1:80"
        );
        assert!(
            bind_addr("my-mac.local", 80)
                .unwrap_err()
                .contains("not an IP address")
        );
    }
}
