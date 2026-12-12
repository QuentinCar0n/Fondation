use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Instant;

use clap::{Parser, Subcommand};
use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    CommandEnvelope, FramePayload, InteractionMode, OrchestrationCommand, RuntimeMode, WireFrame,
    PROTOCOL_VERSION,
};
use fondation_providers::{
    default_acp_registry, ClaudeCliAdapter, CodexAppServerAdapter, ProviderRegistry, ReplayAdapter,
};
use fondation_remote::{
    current_rss_kb, detect_tailscale_ip_passive, serve_http, FondationRuntime,
};
use fondation_store::FondationStore;

#[derive(Parser)]
#[command(
    name = "fondationd",
    version,
    about = "Fondation Ultra — Rust control plane daemon & CLI (macOS / iOS)"
)]
struct Cli {
    #[arg(long, global = true)]
    data_dir: Option<PathBuf>,
    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// Start the Fondation Ultra daemon (HTTP + Binary WS + JSON WS + QUIC + MCP + Scheduler)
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
    /// Run performance benchmarks (cold start, idle RSS, N-thread scaling, wire budget)
    Bench {
        #[arg(long, default_value_t = 10)]
        threads: usize,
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

fn launchd_plist_path() -> PathBuf {
    dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join("Library/LaunchAgents/com.ultra.fondationd.plist")
}

fn init_runtime(data_dir: &PathBuf, port: u16) -> Arc<FondationRuntime> {
    let identity = HostIdentity::load_or_create(&data_dir.join("identity.json"))
        .expect("load host identity");
    let store = Arc::new(FondationStore::open(data_dir).expect("open sqlite store"));
    let assets = Arc::new(AssetStore::new(data_dir.join("assets")).expect("open asset store"));
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    reg.register(Arc::new(ClaudeCliAdapter::new("claude-default", None)));
    reg.register(Arc::new(CodexAppServerAdapter::new("codex-default", None)));
    for acp in default_acp_registry() {
        if acp.enabled {
            reg.register_from_config(&acp);
        }
    }
    FondationRuntime::new(identity, store, assets, reg, port)
}

#[tokio::main]
async fn main() {
    let t0 = Instant::now();
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "fondationd=info,fondation_remote=info".into()),
        )
        .init();

    let cli = Cli::parse();
    let data_dir = cli.data_dir.unwrap_or_else(default_data_dir);

    match cli.command {
        Commands::Up { host, port, share } => {
            let bind_host = if share { "0.0.0.0".to_string() } else { host };
            let rt = init_runtime(&data_dir, port);
            let boot_ms = t0.elapsed().as_secs_f64() * 1000.0;
            println!(
                "Fondation Ultra daemon ready in {:.1} ms (RSS: {:.1} MiB, env: {})",
                boot_ms,
                current_rss_kb() as f64 / 1024.0,
                rt.identity.environment_id
            );
            if let Some(ts) = detect_tailscale_ip_passive() {
                println!("Tailscale IP (passive): {ts}");
            }
            if share {
                let pair_host = detect_tailscale_ip_passive().unwrap_or_else(|| "127.0.0.1".into());
                let payload = rt.pairing_payload(&pair_host);
                println!("Pairing URI: {}", payload.to_uri());
            }
            let addr: SocketAddr = format!("{bind_host}:{port}").parse().expect("valid addr");
            serve_http(rt, addr).await.expect("serve_http");
        }
        Commands::Pair { host, port } => {
            let rt = init_runtime(&data_dir, port);
            let h = host
                .or_else(detect_tailscale_ip_passive)
                .unwrap_or_else(|| "127.0.0.1".into());
            let payload = rt.pairing_payload(&h);
            println!("Environment: {}", payload.environment_id);
            println!("Fingerprint: {}", rt.identity.fingerprint());
            println!("Pairing URI: {}", payload.to_uri());
        }
        Commands::Doctor => {
            let rt = init_runtime(&data_dir, 7433);
            println!("Fondation Ultra Doctor");
            println!("  Environment ID : {}", rt.identity.environment_id);
            println!("  Data directory : {}", data_dir.display());
            println!("  RSS (current)  : {:.2} MiB", current_rss_kb() as f64 / 1024.0);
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
                    println!(
                        "Plist installed: {} ({})",
                        plist.exists(),
                        plist.display()
                    );
                }
            }
        }
        Commands::Thread { action } => {
            let rt = init_runtime(&data_dir, 7433);
            match action {
                ThreadAction::List => {
                    let shell = rt.store.get_shell_snapshot(rt.descriptor()).unwrap();
                    for t in shell.active_threads {
                        println!(
                            "{} | {:14} | +{} -{} | {}",
                            t.id, t.provider_instance_id, t.diff_added, t.diff_removed, t.title
                        );
                    }
                }
                ThreadAction::Read { thread_id } => {
                    let page = rt.store.get_thread_page(&thread_id, None, 50).unwrap();
                    println!("{}", serde_json::to_string_pretty(&page).unwrap());
                }
                ThreadAction::Search { query } => {
                    let hits = rt.store.search(&query, 20).unwrap();
                    for h in hits {
                        println!("{}#{} ({}) — {}", h.thread_id, h.ordinal, h.thread_title, h.snippet);
                    }
                }
                ThreadAction::Settle { thread_id } => {
                    rt.dispatch(CommandEnvelope {
                        idempotency_key: format!("cli_settle_{thread_id}"),
                        command: OrchestrationCommand::SettleThread {
                            thread_id: thread_id.clone(),
                            settled: true,
                        },
                    })
                    .unwrap();
                    println!("Settled {thread_id}");
                }
            }
        }
        Commands::Project { action } => {
            let rt = init_runtime(&data_dir, 7433);
            match action {
                ProjectAction::List => {
                    let shell = rt.store.get_shell_snapshot(rt.descriptor()).unwrap();
                    for p in shell.projects {
                        println!("{} [{}] {} -> {}", p.id, p.monogram, p.name, p.root_path);
                    }
                }
                ProjectAction::Add { name, root_path } => {
                    let pid = format!("prj_{}", uuid::Uuid::now_v7().simple());
                    rt.dispatch(CommandEnvelope {
                        idempotency_key: format!("cli_add_{pid}"),
                        command: OrchestrationCommand::CreateProject {
                            project_id: pid.clone(),
                            name,
                            root_path: root_path.display().to_string(),
                        },
                    })
                    .unwrap();
                    println!("Added project {pid}");
                }
            }
        }
        Commands::Diagnostics { vacuum } => {
            let rt = init_runtime(&data_dir, 7433);
            if vacuum {
                rt.store.reclaim_space().unwrap();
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
            let rt = init_runtime(&tmp.path().to_path_buf(), 0);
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

            println!("=== Fondation Ultra Benchmark ===");
            println!("  Cold start (daemon)   : {:.2} ms  (budget < 50 ms)", boot_ms);
            println!("  RSS idle (0 thread)   : {:.2} MiB (budget < 15 MiB)", idle_mb);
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
