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
use fondation_providers::{ClaudeCliAdapter, ProviderRegistry, ReplayAdapter};
use fondation_remote::{current_rss_kb, serve_http, FondationRuntime};
use fondation_store::FondationStore;

#[derive(Parser)]
#[command(name = "fondationd", version, about = "Fondation Ultra — Rust control plane daemon & CLI")]
struct Cli {
    #[arg(long, global = true)]
    data_dir: Option<PathBuf>,
    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// Start the Fondation Ultra daemon (HTTP + binary WS + MCP)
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
        #[arg(long, default_value = "127.0.0.1")]
        host: String,
        #[arg(long, default_value_t = 7433)]
        port: u16,
    },
    /// Check local environment, providers, and binary health
    Doctor,
    /// Run performance benchmarks (cold start, idle RSS, 10-thread scaling, wire budget)
    Bench {
        #[arg(long, default_value_t = 10)]
        threads: usize,
    },
}

fn default_data_dir() -> PathBuf {
    dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join(".fondation/userdata")
}

fn init_runtime(data_dir: &PathBuf, port: u16) -> Arc<FondationRuntime> {
    let identity = HostIdentity::load_or_create(&data_dir.join("identity.json"))
        .expect("load host identity");
    let store = Arc::new(FondationStore::open(data_dir).expect("open sqlite store"));
    let assets = Arc::new(AssetStore::new(data_dir.join("assets")).expect("open asset store"));
    let mut reg = ProviderRegistry::default();
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    reg.register(Arc::new(ClaudeCliAdapter::new("claude-default", None)));
    FondationRuntime::new(identity, store, assets, Arc::new(reg), port)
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
            if share {
                let payload = rt.pairing_payload(&bind_host);
                println!("Pairing URI: {}", payload.to_uri());
            }
            let addr: SocketAddr = format!("{bind_host}:{port}").parse().expect("valid addr");
            serve_http(rt, addr).await.expect("serve_http");
        }
        Commands::Pair { host, port } => {
            let rt = init_runtime(&data_dir, port);
            let payload = rt.pairing_payload(&host);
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
            for pid in rt.providers.list_ids() {
                if let Some(p) = rt.providers.get(&pid) {
                    let ok = p.health_check().await;
                    println!("  Provider {:15} ({:6}) : {}", pid, p.driver_kind(), if ok { "OK" } else { "not found" });
                }
            }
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
                payload: FramePayload::Shell(shell),
            }
            .encode()
            .unwrap()
            .len();

            println!("=== Fondation Ultra Benchmark ===");
            println!("  Cold start (daemon)   : {:.2} ms  (budget < 50 ms)", boot_ms);
            println!("  RSS idle (0 thread)   : {:.2} MiB (budget < 15 MiB)", idle_mb);
            println!("  {} active threads run : {:.2} ms | RSS: {:.2} MiB (budget < 60 MiB)", threads, scale_ms, active_mb);
            println!("  Shell snapshot wire   : {} B (rmp+zstd) vs {} B (JSON) -> {:.1}% smaller",
                wire_bytes, json_bytes, (1.0 - wire_bytes as f64 / json_bytes as f64) * 100.0);
        }
    }
}
