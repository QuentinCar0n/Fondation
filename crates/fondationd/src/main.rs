use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Instant;

use clap::{Parser, Subcommand};
use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    CommandEnvelope, FramePayload, InteractionMode, OrchestrationCommand, PROTOCOL_VERSION,
    RuntimeMode, WireFrame,
};
use fondation_providers::{
    ClaudeCliAdapter, CodexAppServerAdapter, ProviderRegistry, ReplayAdapter, default_acp_registry,
};
use fondation_remote::{FondationRuntime, current_rss_kb, detect_tailscale_ip_passive, serve_http};
use fondation_store::FondationStore;

mod cli_daemon;
mod connect_cmd;
mod data_dir_lock;
mod import_t3;
mod log_filter;
mod login_path;
mod update_cmd;

/// Resolves on the first SIGTERM or SIGINT, with its name.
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
    #[cfg(not(unix))]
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
    /// Manage macOS launchd background service (`com.ultra.fondationd`)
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
    },
    /// Update this fondationd from the signed manifest of the latest GitHub Release
    Update {
        /// Only report whether an update is available
        #[arg(long)]
        check: bool,
        /// Release channel: stable or beta
        #[arg(long, default_value = "stable", env = "FONDATION_UPDATE_CHANNEL")]
        channel: String,
        /// Restore the binary kept by the previous update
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
    /// Import the T3 Code settings (~/.t3/userdata) into this data directory, with a backup
    #[command(name = "import-t3-settings")]
    ImportT3Settings {
        /// Print the plan without writing anything
        #[arg(long)]
        dry_run: bool,
        /// Restore the values kept before the first import
        #[arg(long, conflicts_with = "dry_run")]
        undo: bool,
        /// T3 user data folder (default ~/.t3/userdata)
        #[arg(long)]
        t3_dir: Option<PathBuf>,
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
    Install {
        #[arg(long, default_value_t = 7433)]
        port: u16,
        #[arg(long)]
        share: bool,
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

fn default_data_dir() -> PathBuf {
    dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join(".fondation/userdata")
}

/// T3 `ModelManifest.refresh`: fetch the manifest once an hour (10 s timeout) and keep it only when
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

fn launchd_plist_path() -> PathBuf {
    dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join("Library/LaunchAgents/com.ultra.fondationd.plist")
}

/// The scripted `replay` provider is a test and demo tool. The daemon embedded in the macOS
/// app (`FONDATION_EMBEDDED=1`, release build) leaves it out unless `FONDATION_ENABLE_REPLAY=1`.
fn replay_enabled() -> bool {
    let flag = |k: &str| std::env::var(k).is_ok_and(|v| v == "1");
    cfg!(debug_assertions) || flag("FONDATION_ENABLE_REPLAY") || !flag("FONDATION_EMBEDDED")
}

/// Test configuration only: scripted agents and nothing else. The E2E user bench sets it so a
/// thread created in the app with its default provider never starts a real, paid agent, and the
/// throwaway daemon does not pick up the user's Claude accounts.
fn replay_only() -> bool {
    replay_enabled() && std::env::var("FONDATION_REPLAY_ONLY").is_ok_and(|v| v == "1")
}

/// Server mode only: one daemon per data directory. A second `fondationd up` on the same directory
/// ends here with one line and `EXIT_DATA_DIR_LOCKED`, before it touches the store or the index.
fn lock_data_dir_or_exit(data_dir: &Path) -> Arc<data_dir_lock::DataDirLock> {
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
                match lock.write_sidecar(port) {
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
fn init_runtime(data_dir: &Path, port: u16) -> Arc<FondationRuntime> {
    try_init_runtime(data_dir, port).unwrap_or_else(|e| {
        eprintln!("fondationd: {e}");
        std::process::exit(1);
    })
}

/// Opens identity, store and assets. Never panics: the daemon reports a store it cannot open
/// instead of crash-looping under launchd `KeepAlive` (audit C1).
fn try_init_runtime(data_dir: &Path, port: u16) -> Result<Arc<FondationRuntime>, String> {
    let identity = HostIdentity::load_or_create(&data_dir.join("identity.json"))
        .map_err(|e| format!("cannot load the host identity: {e}"))?;
    let store = Arc::new(
        FondationStore::open(data_dir).map_err(|e| format!("cannot open the database: {e}"))?,
    );
    let assets = Arc::new(
        AssetStore::new(data_dir.join("assets"))
            .map_err(|e| format!("cannot open the asset store: {e}"))?,
    );
    // Claude accounts T3 already knows ("Claude", "Claude Augura"), created once.
    if let Some(home) = std::env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|_| !replay_only())
    {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis() as i64)
            .unwrap_or(0);
        let created = fondation_remote::provider_accounts::seed_claude_accounts(&store, &home, now);
        if !created.is_empty() {
            tracing::info!(count = created.len(), "claude_accounts_seeded");
        }
    }
    // T3 model manifest: our cached copy wins over the bundled one and T3's when newer.
    fondation_providers::model_catalog::set_cache_path(data_dir.join("model-manifest.json"));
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
    // Before any thread exists: give a GUI-launched daemon the user's real PATH.
    login_path::enrich_process_path();
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(worker_threads())
        .enable_all()
        .build()
        .expect("tokio runtime")
        .block_on(async_main());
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

async fn async_main() {
    let t0 = Instant::now();
    let cli = Cli::parse();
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
        tracing_subscriber::registry()
            .with(filter)
            .with(tracing_subscriber::fmt::layer())
            .with(traces)
            .init();
    }
    // A panicking request or task is logged once and isolated; the daemon keeps running.
    fondation_remote::panic_guard::install_hook();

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
            std::process::exit(connect_cmd::run(connect_cmd::Args { port, action }).await);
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
            })
            .await;
            std::process::exit(code);
        }
        Commands::ImportT3Settings {
            dry_run,
            undo,
            t3_dir,
            mac_defaults,
            json,
        } => {
            let code = import_t3::run(
                &data_dir,
                import_t3::Args {
                    dry_run,
                    undo,
                    t3_dir,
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
                    let addr: SocketAddr =
                        format!("{bind_host}:{port}").parse().expect("valid addr");
                    tokio::select! {
                        served = fondation_remote::store_unavailable::serve(addr, reason) => {
                            if let Err(e) = served {
                                eprintln!("fondationd: cannot serve on {addr}: {e}");
                            }
                            std::process::exit(1);
                        }
                        _ = stop_signal() => std::process::exit(0),
                    }
                }
            };
            // Turns a previous daemon left running (crash, update, quit) end before clients
            // connect, so no thread stays "working" forever. Only the daemon does this: CLI
            // subcommands share `init_runtime` with a daemon that may still be running.
            // Thread worktrees of older builds leave the repository (worktree_migration.rs).
            // First: a turn resumed below starts in its thread's worktree, so that worktree
            // must already sit at its final path. Resuming first started the agent in the old,
            // just-moved folder and the turn failed ("Can't access working directory").
            fondation_remote::worktree_migration::migrate_legacy_worktrees(&rt);
            fondation_remote::boot_recovery::reconcile_interrupted_runs(&rt);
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
            // Page Usage : index des journaux d'agents gardé sur disque, préchauffé au démarrage.
            fondation_store::usage::set_scan_cache_path(
                data_dir.join(fondation_remote::usage_summary::SCAN_FILE),
            );
            if let Some(home) = std::env::var_os("HOME").map(PathBuf::from) {
                fondation_remote::usage_summary::spawn_prewarm(Arc::clone(&rt.store), home);
            }
            let addr: SocketAddr = format!("{bind_host}:{port}").parse().expect("valid addr");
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
                    lock.remove_sidecar();
                    // "Restart Fondation service" from a phone, with no launchd job to start
                    // the daemon again (host_app.rs): start afresh in place.
                    if fondation_remote::host_app::reexec_requested() {
                        println!("Fondation daemon restarting in place");
                        let err = fondation_remote::host_app::reexec_self();
                        eprintln!("fondationd: restart in place failed: {err}");
                    }
                    std::process::exit(0);
                }
            }
        }
        Commands::Pair { host, port } => {
            let h = host
                .or_else(detect_tailscale_ip_passive)
                .unwrap_or_else(|| "127.0.0.1".into());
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
        Commands::Service { action } => {
            let plist = launchd_plist_path();
            match action {
                ServiceAction::Install { port, share } => {
                    let exe = std::env::current_exe().expect("current_exe");
                    let mut args_xml = format!(
                        "    <string>{}</string>\n    <string>up</string>\n    <string>--port</string>\n    <string>{}</string>\n",
                        exe.display(),
                        port
                    );
                    if share {
                        args_xml.push_str("    <string>--share</string>\n");
                    }
                    let xml = format!(
                        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.ultra.fondationd</string>
  <key>ProgramArguments</key>
  <array>
{args_xml}  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>{}/fondationd.log</string>
  <key>StandardErrorPath</key><string>{}/fondationd.err.log</string>
</dict>
</plist>
"#,
                        data_dir.display(),
                        data_dir.display()
                    );
                    if let Some(parent) = plist.parent() {
                        let _ = std::fs::create_dir_all(parent);
                    }
                    std::fs::write(&plist, xml).expect("write plist");
                    let _ = std::process::Command::new("launchctl")
                        .args(["unload", &plist.display().to_string()])
                        .status();
                    let _ = std::process::Command::new("launchctl")
                        .args(["load", "-w", &plist.display().to_string()])
                        .status();
                    println!("Installed & loaded launchd service at {}", plist.display());
                }
                ServiceAction::Uninstall => {
                    let _ = std::process::Command::new("launchctl")
                        .args(["unload", "-w", &plist.display().to_string()])
                        .status();
                    let _ = std::fs::remove_file(&plist);
                    println!("Uninstalled launchd service {}", plist.display());
                }
                ServiceAction::Status => {
                    println!("Plist installed: {} ({})", plist.exists(), plist.display());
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
        Commands::Triage => match fondation_remote::triage::prepare_for_cli(&data_dir) {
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
        Commands::Bench { threads } => {
            let tmp = tempfile::tempdir().expect("tempdir");
            let b0 = Instant::now();
            let rt = init_runtime(tmp.path(), 0);
            let boot_ms = b0.elapsed().as_secs_f64() * 1000.0;
            let idle_mb = current_rss_kb() as f64 / 1024.0;

            rt.dispatch(CommandEnvelope {
                idempotency_key: "bench_proj".into(),
                command: OrchestrationCommand::CreateProject {
                    project_id: "p_bench".into(),
                    name: "Fondation Bench".into(),
                    root_path: tmp.path().display().to_string(),
                },
            })
            .expect("create project");

            let run_start = Instant::now();
            for i in 0..threads {
                let tid = format!("t_{i}");
                rt.dispatch(CommandEnvelope {
                    idempotency_key: format!("ct_{i}"),
                    command: OrchestrationCommand::CreateThread {
                        thread_id: tid.clone(),
                        project_id: "p_bench".into(),
                        title: format!("Bench thread {i}"),
                        provider_instance_id: "replay".into(),
                        model_id: Some("replay-v1".into()),
                        runtime_mode: RuntimeMode::Auto,
                        interaction_mode: InteractionMode::Default,
                        use_worktree: false,
                        base_branch: None,
                        parent_thread_id: None,
                        link_origin: None,
                        is_side_chat: false,
                    },
                })
                .expect("create thread");
                rt.dispatch(CommandEnvelope {
                    idempotency_key: format!("st_{i}"),
                    command: OrchestrationCommand::SendTurn {
                        sender: None,
                        model_options: None,
                        thread_id: tid,
                        run_id: format!("r_{i}"),
                        text: format!("Run benchmark workload #{i} and report metrics"),
                        attachments: vec![],
                        model_id: None,
                        provider_instance_id: None,
                        runtime_mode: None,
                        interaction_mode: None,
                    },
                })
                .expect("send turn");
            }
            tokio::time::sleep(std::time::Duration::from_millis(120)).await;
            let scale_ms = run_start.elapsed().as_secs_f64() * 1000.0;
            let active_mb = current_rss_kb() as f64 / 1024.0;

            let shell = rt.store.get_shell_snapshot(rt.descriptor()).expect("shell");
            let json_bytes = serde_json::to_vec(&shell).unwrap().len();
            let wire_bytes = WireFrame {
                protocol_version: PROTOCOL_VERSION,
                request_id: Some(1),
                payload: FramePayload::Shell { snapshot: shell },
            }
            .encode()
            .unwrap()
            .len();

            println!("=== Fondation Benchmark ===");
            println!(
                "  Cold start (daemon)   : {:.2} ms  (budget < 50 ms)",
                boot_ms
            );
            println!(
                "  RSS idle (0 thread)   : {:.2} MiB (budget < 15 MiB)",
                idle_mb
            );
            println!(
                "  {} active threads run : {:.2} ms | RSS: {:.2} MiB (budget < 60 MiB)",
                threads, scale_ms, active_mb
            );
            println!(
                "  Shell snapshot wire   : {} B (rmp+zstd) vs {} B (JSON) -> {:.1}% smaller",
                wire_bytes,
                json_bytes,
                (1.0 - wire_bytes as f64 / json_bytes as f64) * 100.0
            );
        }
    }
}
