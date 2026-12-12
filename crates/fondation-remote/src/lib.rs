use std::collections::{HashMap, VecDeque};
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Path as AxumPath, Query, State};
use axum::http::StatusCode;
use axum::response::IntoResponse;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_auth::{AssetStore, HostIdentity, PairingPayload, TicketStore};
use fondation_git::GitService;
use fondation_mcp::{mcp_router, McpState};
use fondation_orchestrator::decide;
use fondation_protocol::{
    AuthScope, CommandEnvelope, CommandReceipt, DomainEvent, EnvironmentDescriptor, FramePayload,
    OrchestrationCommand, OutboxEffect, ShellSnapshot, TimelinePage, WireFrame, PROTOCOL_VERSION,
};
use fondation_providers::{ProviderEvent, ProviderRegistry, TurnRequest};
use fondation_pty::PtyManager;
use fondation_store::FondationStore;
use futures_util::{SinkExt, StreamExt};
use parking_lot::Mutex;
use serde::Deserialize;
use tokio::sync::{broadcast, mpsc};
use tower_http::cors::CorsLayer;
use tracing::{error, info, warn};

const COMMAND_RING_MAX_BYTES: usize = 1024 * 1024;

/// In-memory bounded ring buffer for live command output (NEVER stored in SQLite).
#[derive(Default)]
pub struct CommandOutputHub {
    buffers: Mutex<HashMap<String, VecDeque<u8>>>,
    tx: Option<broadcast::Sender<(String, u64, Vec<u8>)>>,
}

impl CommandOutputHub {
    pub fn new() -> Self {
        let (tx, _) = broadcast::channel(512);
        Self {
            buffers: Mutex::new(HashMap::new()),
            tx: Some(tx),
        }
    }

    pub fn push(&self, command_id: &str, chunk: &[u8]) {
        let mut map = self.buffers.lock();
        let buf = map.entry(command_id.to_string()).or_default();
        for &b in chunk {
            if buf.len() >= COMMAND_RING_MAX_BYTES {
                buf.pop_front();
            }
            buf.push_back(b);
        }
        let seq = buf.len() as u64;
        if let Some(tx) = &self.tx {
            let _ = tx.send((command_id.to_string(), seq, chunk.to_vec()));
        }
    }

    pub fn snapshot(&self, command_id: &str) -> Vec<u8> {
        self.buffers
            .lock()
            .get(command_id)
            .map(|d| d.iter().copied().collect())
            .unwrap_or_default()
    }

    pub fn subscribe(&self) -> broadcast::Receiver<(String, u64, Vec<u8>)> {
        self.tx
            .as_ref()
            .expect("CommandOutputHub initialized")
            .subscribe()
    }
}

/// Core Fondation Ultra runtime shared by HTTP, WebSocket, QUIC, and MCP handlers.
pub struct FondationRuntime {
    pub identity: HostIdentity,
    pub store: Arc<FondationStore>,
    pub assets: Arc<AssetStore>,
    pub git: Arc<GitService>,
    pub pty: Arc<PtyManager>,
    pub providers: Arc<ProviderRegistry>,
    pub tickets: Arc<TicketStore>,
    pub output_hub: Arc<CommandOutputHub>,
    pub events_tx: broadcast::Sender<(u64, DomainEvent)>,
    pub http_port: u16,
    dispatch_lock: Mutex<()>,
}

impl FondationRuntime {
    pub fn new(
        identity: HostIdentity,
        store: Arc<FondationStore>,
        assets: Arc<AssetStore>,
        providers: Arc<ProviderRegistry>,
        http_port: u16,
    ) -> Arc<Self> {
        let _ = store.retire_pending_outbox_on_startup();
        let (events_tx, _) = broadcast::channel(1024);
        Arc::new(Self {
            identity,
            store,
            assets,
            git: Arc::new(GitService::default()),
            pty: Arc::new(PtyManager::default()),
            providers,
            tickets: Arc::new(TicketStore::default()),
            output_hub: Arc::new(CommandOutputHub::new()),
            events_tx,
            http_port,
            dispatch_lock: Mutex::new(()),
        })
    }

    pub fn descriptor(&self) -> EnvironmentDescriptor {
        let hostname = std::env::var("HOSTNAME")
            .or_else(|_| std::env::var("HOST"))
            .unwrap_or_else(|_| "Mac".into());
        EnvironmentDescriptor {
            environment_id: self.identity.environment_id.clone(),
            name: hostname.clone(),
            hostname,
            os: std::env::consts::OS.into(),
            arch: std::env::consts::ARCH.into(),
            always_on: false,
            protocol_version: PROTOCOL_VERSION,
            daemon_version: env!("CARGO_PKG_VERSION").into(),
            idle_rss_kb: current_rss_kb(),
            routes: vec![format!("ws://127.0.0.1:{}/ws", self.http_port)],
        }
    }

    pub fn pairing_payload(&self, host_ip: &str) -> PairingPayload {
        PairingPayload {
            environment_id: self.identity.environment_id.clone(),
            endpoint: format!("ws://{}:{}/ws", host_ip, self.http_port),
            host_pubkey_b64: self.identity.public_key_b64(),
            secret: self
                .tickets
                .mint("paired-client".into(), AuthScope::ALL.to_vec(), 3600),
        }
    }

    /// Serializes decision + SQLite commit, notifies subscribers, and spawns outbox effects.
    pub fn dispatch(
        self: &Arc<Self>,
        envelope: CommandEnvelope,
    ) -> Result<CommandReceipt, String> {
        let (receipt, committed, effects) = {
            let _guard = self.dispatch_lock.lock();
            if let Ok(Some(existing)) = self.store.get_receipt(&envelope.idempotency_key) {
                return Ok(existing);
            }
            let state = self
                .store
                .load_orchestrator_state()
                .map_err(|e| e.to_string())?;
            let now = now_ms();
            let decision =
                decide(&state, envelope.command, now).map_err(|e| e.to_string())?;
            let (receipt, committed) = self
                .store
                .commit_decision(&envelope.idempotency_key, &decision, now)
                .map_err(|e| e.to_string())?;
            (receipt, committed, decision.effects)
        };

        for (seq, ev) in committed {
            let _ = self.events_tx.send((seq, ev));
        }

        for eff in effects {
            let rt = Arc::clone(self);
            tokio::spawn(async move {
                rt.execute_effect(eff).await;
            });
        }

        Ok(receipt)
    }

    async fn execute_effect(self: Arc<Self>, effect: OutboxEffect) {
        match effect {
            OutboxEffect::StartProviderTurn {
                thread_id,
                run_id,
                provider_instance_id,
                model_id,
                runtime_mode,
                interaction_mode,
                text,
                handoff_context,
                ..
            } => {
                let Some(adapter) = self.providers.get(&provider_instance_id) else {
                    let _ = self.dispatch(CommandEnvelope {
                        idempotency_key: format!("fail_{run_id}"),
                        command: OrchestrationCommand::ProviderTurnFailed {
                            thread_id,
                            run_id,
                            code: "provider_not_found".into(),
                            message: format!("Unknown provider instance: {provider_instance_id}"),
                        },
                    });
                    return;
                };

                let cwd = self.resolve_thread_cwd(&thread_id).unwrap_or_else(|| PathBuf::from("."));
                let (tx, mut rx) = mpsc::unbounded_channel();
                let rt_feed = Arc::clone(&self);
                let feeder = tokio::spawn(async move {
                    let mut next_ord_hint: u64 = 0;
                    while let Some(ev) = rx.recv().await {
                        match ev {
                            ProviderEvent::TurnStarted { thread_id, run_id } => {
                                let _ = rt_feed.dispatch(CommandEnvelope {
                                    idempotency_key: format!("started_{run_id}"),
                                    command: OrchestrationCommand::ProviderTurnStarted {
                                        thread_id,
                                        run_id,
                                    },
                                });
                            }
                            ProviderEvent::ItemUpserted(mut item) => {
                                if item.ordinal == 0 {
                                    if next_ord_hint == 0 {
                                        let st = rt_feed
                                            .store
                                            .load_orchestrator_state()
                                            .unwrap_or_default();
                                        next_ord_hint =
                                            *st.next_ordinal.get(&item.thread_id).unwrap_or(&2);
                                    }
                                    item.ordinal = next_ord_hint;
                                    next_ord_hint += 1;
                                }
                                let _ = rt_feed.dispatch(CommandEnvelope {
                                    idempotency_key: format!(
                                        "item_{}_{}",
                                        item.id, item.updated_at_ms
                                    ),
                                    command: OrchestrationCommand::ProviderItemUpserted { item },
                                });
                            }
                            ProviderEvent::CommandOutput { command_id, data } => {
                                rt_feed.output_hub.push(&command_id, &data);
                            }
                            ProviderEvent::TurnCompleted { thread_id, run_id } => {
                                let _ = rt_feed.dispatch(CommandEnvelope {
                                    idempotency_key: format!("done_{run_id}"),
                                    command: OrchestrationCommand::ProviderTurnCompleted {
                                        thread_id,
                                        run_id,
                                    },
                                });
                            }
                            ProviderEvent::UsageLimited {
                                thread_id,
                                run_id,
                                reset_at_ms,
                            } => {
                                let _ = rt_feed.dispatch(CommandEnvelope {
                                    idempotency_key: format!("limit_{run_id}"),
                                    command: OrchestrationCommand::ProviderUsageLimited {
                                        thread_id,
                                        run_id,
                                        reset_at_ms,
                                        auto_resume: true,
                                    },
                                });
                            }
                            ProviderEvent::TurnFailed {
                                thread_id,
                                run_id,
                                code,
                                message,
                            } => {
                                let _ = rt_feed.dispatch(CommandEnvelope {
                                    idempotency_key: format!("err_{run_id}"),
                                    command: OrchestrationCommand::ProviderTurnFailed {
                                        thread_id,
                                        run_id,
                                        code,
                                        message,
                                    },
                                });
                            }
                        }
                    }
                });

                let req = TurnRequest {
                    thread_id: thread_id.clone(),
                    run_id: run_id.clone(),
                    cwd,
                    text,
                    model_id,
                    runtime_mode,
                    interaction_mode,
                    mcp_endpoint_url: Some(format!("http://127.0.0.1:{}/mcp", self.http_port)),
                    handoff_context,
                };
                if let Err(e) = adapter.run_turn(req, tx).await {
                    let _ = self.dispatch(CommandEnvelope {
                        idempotency_key: format!("runerr_{run_id}"),
                        command: OrchestrationCommand::ProviderTurnFailed {
                            thread_id,
                            run_id,
                            code: "adapter_error".into(),
                            message: e.to_string(),
                        },
                    });
                }
                let _ = feeder.await;
            }
            OutboxEffect::CaptureCheckpoint { thread_id, run_id } => {
                let cwd = self.resolve_thread_cwd(&thread_id).unwrap_or_else(|| PathBuf::from("."));
                let git = Arc::clone(&self.git);
                let tid = thread_id.clone();
                let res = tokio::task::spawn_blocking(move || {
                    if git.repo_status(&cwd).is_repo {
                        git.capture_checkpoint(&cwd, &tid, now_ms() as u64).ok()
                    } else {
                        None
                    }
                })
                .await
                .ok()
                .flatten();

                let (cp_id, git_ref, added, removed) = match res {
                    Some(c) => (c.checkpoint_id, c.git_ref, c.added, c.removed),
                    None => (format!("cp_{run_id}"), "none".into(), 0, 0),
                };
                let _ = self.dispatch(CommandEnvelope {
                    idempotency_key: format!("cp_{run_id}"),
                    command: OrchestrationCommand::CheckpointCaptured {
                        thread_id,
                        run_id,
                        checkpoint_id: cp_id,
                        git_ref,
                        added,
                        removed,
                    },
                });
            }
            OutboxEffect::CancelProviderTurn { thread_id, .. } => {
                if let Ok(st) = self.store.load_orchestrator_state() {
                    if let Some(t) = st.threads.get(&thread_id) {
                        if let Some(a) = self.providers.get(&t.provider_instance_id) {
                            let _ = a.cancel_turn(&thread_id).await;
                        }
                    }
                }
            }
            OutboxEffect::EnsureWorktree {
                thread_id,
                project_root,
                base_branch,
            } => {
                let wt_path = PathBuf::from(&project_root)
                    .join(".fondation-worktrees")
                    .join(&thread_id);
                let branch = format!("fondation/{}", &thread_id[..8.min(thread_id.len())]);
                let git = Arc::clone(&self.git);
                let root = PathBuf::from(project_root);
                let _ = tokio::task::spawn_blocking(move || {
                    git.create_worktree(&root, &wt_path, &branch, base_branch.as_deref())
                })
                .await;
            }
            _ => {}
        }
    }

    pub fn resolve_thread_cwd(&self, thread_id: &str) -> Option<PathBuf> {
        let st = self.store.load_orchestrator_state().ok()?;
        let t = st.threads.get(thread_id)?;
        if let Some(wt) = &t.worktree_path {
            return Some(PathBuf::from(wt));
        }
        st.projects
            .get(&t.project_id)
            .map(|p| PathBuf::from(&p.root_path))
    }
}

/// Builds the Axum router serving HTTP REST (for quick Swift/CLI calls), Binary WS (`postcard+zstd`), and `/mcp`.
pub fn build_router(rt: Arc<FondationRuntime>) -> Router {
    let mcp = mcp_router(McpState {
        store: Arc::clone(&rt.store),
        environment: rt.descriptor(),
    });

    Router::new()
        .route("/api/health", get(api_health))
        .route("/api/shell", get(api_shell))
        .route("/api/dispatch", post(api_dispatch))
        .route("/api/threads/{thread_id}", get(api_thread_page))
        .route("/api/threads/{thread_id}/diff", get(api_thread_diff))
        .route("/api/search", get(api_search))
        .route("/ws", get(ws_upgrade))
        .with_state(rt)
        .merge(mcp)
        .layer(CorsLayer::permissive())
}

async fn api_health(State(rt): State<Arc<FondationRuntime>>) -> Json<EnvironmentDescriptor> {
    Json(rt.descriptor())
}

async fn api_shell(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<ShellSnapshot>, (StatusCode, String)> {
    let desc = rt.descriptor();
    rt.store
        .get_shell_snapshot(desc)
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

async fn api_dispatch(
    State(rt): State<Arc<FondationRuntime>>,
    Json(env): Json<CommandEnvelope>,
) -> Result<Json<CommandReceipt>, (StatusCode, String)> {
    rt.dispatch(env)
        .map(Json)
        .map_err(|e| (StatusCode::BAD_REQUEST, e))
}

#[derive(Deserialize)]
struct PageQuery {
    before_ordinal: Option<u64>,
    limit: Option<u32>,
}

async fn api_thread_page(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Query(q): Query<PageQuery>,
) -> Result<Json<TimelinePage>, (StatusCode, String)> {
    rt.store
        .get_thread_page(&thread_id, q.before_ordinal, q.limit.unwrap_or(80))
        .map(Json)
        .map_err(|e| (StatusCode::NOT_FOUND, e.to_string()))
}

async fn api_thread_diff(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<Vec<fondation_protocol::DiffFile>>, (StatusCode, String)> {
    let cwd = rt
        .resolve_thread_cwd(&thread_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "thread not found".into()))?;
    let git = Arc::clone(&rt.git);
    let diffs = tokio::task::spawn_blocking(move || git.workspace_diff(&cwd))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(diffs))
}

#[derive(Deserialize)]
struct SearchQuery {
    q: String,
    limit: Option<usize>,
}

async fn api_search(
    State(rt): State<Arc<FondationRuntime>>,
    Query(sq): Query<SearchQuery>,
) -> Result<Json<Vec<fondation_protocol::SearchHit>>, (StatusCode, String)> {
    rt.store
        .search(&sq.q, sq.limit.unwrap_or(20))
        .map(Json)
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))
}

async fn ws_upgrade(
    ws: WebSocketUpgrade,
    State(rt): State<Arc<FondationRuntime>>,
) -> impl IntoResponse {
    ws.on_upgrade(move |socket| handle_ws(socket, rt))
}

async fn handle_ws(socket: WebSocket, rt: Arc<FondationRuntime>) {
    let (mut ws_tx, mut ws_rx) = socket.split();
    let (out_tx, mut out_rx) = mpsc::unbounded_channel::<WireFrame>();

    let writer = tokio::spawn(async move {
        while let Some(frame) = out_rx.recv().await {
            if let Ok(bytes) = frame.encode() {
                if ws_tx.send(Message::Binary(bytes.into())).await.is_err() {
                    break;
                }
            }
        }
    });

    // Forward domain event deltas live
    let mut ev_rx = rt.events_tx.subscribe();
    let out_ev = out_tx.clone();
    let ev_task = tokio::spawn(async move {
        while let Ok((seq, event)) = ev_rx.recv().await {
            let _ = out_ev.send(WireFrame {
                protocol_version: PROTOCOL_VERSION,
                request_id: None,
                payload: FramePayload::EventDelta { seq, event },
            });
        }
    });

    // Forward PTY DirtyRow updates live
    let mut pty_rx = rt.pty.subscribe();
    let out_pty = out_tx.clone();
    let pty_task = tokio::spawn(async move {
        while let Ok(upd) = pty_rx.recv().await {
            let _ = out_pty.send(WireFrame {
                protocol_version: PROTOCOL_VERSION,
                request_id: None,
                payload: FramePayload::TerminalGridDiff {
                    terminal_id: upd.terminal_id,
                    cols: upd.cols,
                    rows: upd.rows,
                    dirty_rows: upd.dirty_rows,
                },
            });
        }
    });

    while let Some(Ok(msg)) = ws_rx.next().await {
        if let Message::Binary(bin) = msg {
            match WireFrame::decode(&bin) {
                Ok(frame) => {
                    let req_id = frame.request_id;
                    let resp_payload = match frame.payload {
                        FramePayload::Hello { .. } => FramePayload::Welcome {
                            environment: rt.descriptor(),
                            granted_scopes: AuthScope::ALL.to_vec(),
                        },
                        FramePayload::Ping(n) => FramePayload::Pong(n),
                        FramePayload::GetShell => match rt.store.get_shell_snapshot(rt.descriptor()) {
                            Ok(s) => FramePayload::Shell(s),
                            Err(e) => FramePayload::Error {
                                code: "store".into(),
                                message: e.to_string(),
                            },
                        },
                        FramePayload::Dispatch(env) => match rt.dispatch(env) {
                            Ok(r) => FramePayload::Receipt(r),
                            Err(e) => FramePayload::Error {
                                code: "dispatch".into(),
                                message: e,
                            },
                        },
                        FramePayload::GetThreadPage {
                            thread_id,
                            before_ordinal,
                            limit,
                        } => match rt.store.get_thread_page(&thread_id, before_ordinal, limit) {
                            Ok(p) => FramePayload::ThreadPage(p),
                            Err(e) => FramePayload::Error {
                                code: "not_found".into(),
                                message: e.to_string(),
                            },
                        },
                        FramePayload::GetDiff { thread_id } => {
                            let cwd = rt
                                .resolve_thread_cwd(&thread_id)
                                .unwrap_or_else(|| PathBuf::from("."));
                            let git = Arc::clone(&rt.git);
                            match tokio::task::spawn_blocking(move || git.workspace_diff(&cwd)).await {
                                Ok(Ok(d)) => FramePayload::Diff(d),
                                _ => FramePayload::Diff(vec![]),
                            }
                        }
                        FramePayload::Search { query, limit } => {
                            match rt.store.search(&query, limit as usize) {
                                Ok(hits) => FramePayload::SearchResults(hits),
                                Err(e) => FramePayload::Error {
                                    code: "search".into(),
                                    message: e.to_string(),
                                },
                            }
                        }
                        FramePayload::TerminalOpen {
                            terminal_id,
                            cwd,
                            cols,
                            rows,
                        } => match rt.pty.open(terminal_id, &cwd, cols, rows) {
                            Ok(()) => FramePayload::Pong(0),
                            Err(e) => FramePayload::Error {
                                code: "pty".into(),
                                message: e.to_string(),
                            },
                        },
                        FramePayload::TerminalInput { terminal_id, data } => {
                            let _ = rt.pty.write(&terminal_id, &data);
                            continue;
                        }
                        FramePayload::TerminalResize {
                            terminal_id,
                            cols,
                            rows,
                        } => {
                            let _ = rt.pty.resize(&terminal_id, cols, rows);
                            continue;
                        }
                        FramePayload::TerminalClose { terminal_id } => {
                            rt.pty.close(&terminal_id);
                            continue;
                        }
                        _ => continue,
                    };
                    let _ = out_tx.send(WireFrame {
                        protocol_version: PROTOCOL_VERSION,
                        request_id: req_id,
                        payload: resp_payload,
                    });
                }
                Err(e) => warn!("invalid wire frame: {e}"),
            }
        }
    }

    ev_task.abort();
    pty_task.abort();
    writer.abort();
}

/// Builds a mobile-tuned QUIC server endpoint (`quinn`) with 30s idle timeout and 15s keep-alive.
pub fn build_quic_transport_config() -> quinn::TransportConfig {
    let mut cfg = quinn::TransportConfig::default();
    cfg.keep_alive_interval(Some(Duration::from_secs(15)));
    if let Ok(timeout) = quinn::IdleTimeout::try_from(Duration::from_secs(30)) {
        cfg.max_idle_timeout(Some(timeout));
    }
    cfg
}

pub async fn serve_http(rt: Arc<FondationRuntime>, addr: SocketAddr) -> std::io::Result<()> {
    let app = build_router(rt);
    let listener = tokio::net::TcpListener::bind(addr).await?;
    info!("fondationd listening on http://{addr}");
    axum::serve(listener, app).await.map_err(|e| {
        error!("server error: {e}");
        e
    })
}

/// Reads current process RSS in KiB without spawning any subprocess (0% polling overhead).
pub fn current_rss_kb() -> u64 {
    #[cfg(target_os = "macos")]
    {
        use std::mem::MaybeUninit;
        #[repr(C)]
        struct Rusage {
            ru_utime: [i64; 2],
            ru_stime: [i64; 2],
            ru_maxrss: i64,
            _pad: [i64; 13],
        }
        unsafe extern "C" {
            fn getrusage(who: i32, usage: *mut Rusage) -> i32;
        }
        let mut ru = MaybeUninit::<Rusage>::zeroed();
        let rc = unsafe { getrusage(0, ru.as_mut_ptr()) };
        if rc == 0 {
            let ru = unsafe { ru.assume_init() };
            // macOS reports ru_maxrss in bytes.
            return (ru.ru_maxrss.max(0) as u64) / 1024;
        }
    }
    0
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}
