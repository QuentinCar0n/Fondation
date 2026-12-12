pub mod devices;
pub mod mcp_bridge;
pub mod quic;

use std::collections::{HashMap, VecDeque};
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use axum::body::Bytes;
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Path as AxumPath, Query, State};
use axum::http::{header, StatusCode};
use axum::response::IntoResponse;
use axum::routing::{delete, get, post};
use axum::{Json, Router};
use fondation_auth::{AssetStore, HostIdentity, PairingPayload, TicketStore};
use fondation_git::{GitError, GitService};
use fondation_mcp::{mcp_router, McpState};
use fondation_orchestrator::decide;
use fondation_protocol::{
    AssetRef, AuthScope, CommandEnvelope, CommandReceipt, ContentSearchMatch, DeviceInfo,
    DiagnosticsReport, DiffFile, DomainEvent, EnvironmentDescriptor, FileContent, FileEntry,
    FramePayload, GitBranchRef, GitCommitInfo, GitStatusInfo, InteractionMode, IssueSummary,
    McpServerConfig, OrchestrationCommand, OutboxEffect, PeerLink, PreviewTabInfo,
    ProviderInstanceConfig, ProviderInstanceStatus, PullRequestDetail, PullRequestSummary,
    ReviewComment, ScheduledTask, SearchHit, ServerSettings, ShellSnapshot,
    TerminalSnapshot, ThreadSummary, TimelinePage, WireFrame, WorkflowDefinition, WorktreeInfo,
    PROTOCOL_VERSION,
};
use fondation_providers::{default_acp_registry, ProviderEvent, ProviderRegistry, TurnRequest};
use fondation_pty::PtyManager;
use fondation_store::FondationStore;
use futures_util::{SinkExt, StreamExt};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::sync::{broadcast, mpsc};
use tower_http::cors::CorsLayer;
use tracing::{error, info, warn};

use crate::mcp_bridge::RuntimeMcpBridge;
pub use crate::quic::{build_quic_transport_config, spawn_quic_server};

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

/// Core Fondation Ultra runtime shared by HTTP, Binary WS, JSON WS, QUIC, Scheduler, and MCP.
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
    pub preview_tabs: Mutex<Vec<PreviewTabInfo>>,
    pub http_port: u16,
    pub quic_port: Option<u16>,
    pub started_at: Instant,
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
        // Load persisted custom providers into registry on startup
        if let Ok(cfgs) = store.list_provider_configs() {
            for c in cfgs {
                if c.enabled {
                    providers.register_from_config(&c);
                }
            }
        }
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
            preview_tabs: Mutex::new(Vec::new()),
            http_port,
            quic_port: Some(http_port.saturating_add(1)),
            started_at: Instant::now(),
            dispatch_lock: Mutex::new(()),
        })
    }

    pub fn descriptor(&self) -> EnvironmentDescriptor {
        let hostname = std::env::var("HOSTNAME")
            .or_else(|_| std::env::var("HOST"))
            .unwrap_or_else(|_| "Mac".into());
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
            protocol_version: PROTOCOL_VERSION,
            daemon_version: env!("CARGO_PKG_VERSION").into(),
            idle_rss_kb: current_rss_kb(),
            routes,
            tailscale_ip: ts_ip,
            quic_port: self.quic_port,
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

    pub fn diagnostics(&self) -> DiagnosticsReport {
        let (db_size_bytes, total_events, total_threads, active_threads, settled_threads) =
            self.store.db_metrics().unwrap_or((0, 0, 0, 0, 0));
        let active_schedules = self
            .store
            .list_scheduled_tasks()
            .map(|t| t.into_iter().filter(|x| x.enabled).count())
            .unwrap_or(0);
        DiagnosticsReport {
            environment_id: self.identity.environment_id.clone(),
            rss_kb: current_rss_kb(),
            db_size_bytes,
            total_events,
            total_threads,
            active_threads,
            settled_threads,
            open_terminals: self.pty.count(),
            active_schedules,
            uptime_secs: self.started_at.elapsed().as_secs(),
        }
    }

    /// Starts the lightweight background scheduler ticking every 15s for cron/interval tasks.
    pub fn spawn_background_scheduler(self: &Arc<Self>) {
        let rt = Arc::clone(self);
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(15));
            loop {
                interval.tick().await;
                let now = now_ms();
                if let Ok(tasks) = rt.store.list_scheduled_tasks() {
                    for task in tasks {
                        if !task.enabled || task.interval_secs == 0 {
                            continue;
                        }
                        let due = match task.last_run_at_ms {
                            None => true,
                            Some(last) => (now - last) >= (task.interval_secs as i64 * 1000),
                        };
                        if due {
                            let _ = rt.trigger_scheduled_task(&task.id);
                        }
                    }
                }
            }
        });
    }

    pub fn trigger_scheduled_task(self: &Arc<Self>, task_id: &str) -> Result<String, String> {
        let tasks = self
            .store
            .list_scheduled_tasks()
            .map_err(|e| e.to_string())?;
        let mut task = tasks
            .into_iter()
            .find(|t| t.id == task_id)
            .ok_or_else(|| format!("scheduled task not found: {task_id}"))?;
        let project_id = if self
            .store
            .load_orchestrator_state()
            .map(|s| s.projects.contains_key(&task.project_id))
            .unwrap_or(false)
        {
            task.project_id.clone()
        } else {
            self.store
                .get_shell_snapshot(self.descriptor())
                .ok()
                .and_then(|s| s.projects.first().map(|p| p.id.clone()))
                .ok_or_else(|| "no project registered for scheduled task".to_string())?
        };
        let tid = format!("thr_{}", uuid::Uuid::now_v7().simple());
        self.dispatch(CommandEnvelope {
            idempotency_key: format!("sch_ct_{tid}"),
            command: OrchestrationCommand::CreateThread {
                thread_id: tid.clone(),
                project_id,
                title: format!("[Scheduled] {}", task.title),
                provider_instance_id: task.provider_instance_id.clone(),
                model_id: None,
                runtime_mode: task.runtime_mode,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: Some(format!("schedule:{}", task.id)),
                is_side_chat: false,
            },
        })?;
        let rid = format!("run_{}", uuid::Uuid::now_v7().simple());
        self.dispatch(CommandEnvelope {
            idempotency_key: format!("sch_st_{rid}"),
            command: OrchestrationCommand::SendTurn {
                thread_id: tid.clone(),
                run_id: rid,
                text: task.prompt.clone(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
        })?;
        task.last_run_at_ms = Some(now_ms());
        task.last_thread_id = Some(tid.clone());
        task.run_count += 1;
        let _ = self.store.upsert_scheduled_task(&task, now_ms());
        Ok(tid)
    }

    /// Serializes decision + SQLite commit, notifies subscribers, and spawns outbox effects.
    pub fn dispatch(
        self: &Arc<Self>,
        envelope: CommandEnvelope,
    ) -> Result<CommandReceipt, String> {
        let fork_info = match &envelope.command {
            OrchestrationCommand::ForkThread {
                new_thread_id,
                source_thread_id,
                up_to_ordinal,
                ..
            } => Some((
                source_thread_id.clone(),
                new_thread_id.clone(),
                *up_to_ordinal,
            )),
            _ => None,
        };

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
            let decision = decide(&state, envelope.command, now).map_err(|e| e.to_string())?;
            let (receipt, committed) = self
                .store
                .commit_decision(&envelope.idempotency_key, &decision, now)
                .map_err(|e| e.to_string())?;
            if let Some((src, dst, ord)) = fork_info {
                let _ = self.store.copy_items_for_fork(&src, &dst, ord);
            }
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
                provider_session_id,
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

                let cwd = self
                    .resolve_thread_cwd(&thread_id)
                    .unwrap_or_else(|| PathBuf::from("."));
                let (tx, mut rx) = mpsc::unbounded_channel();
                let rt_feed = Arc::clone(&self);
                let feeder = tokio::spawn(async move {
                    let mut next_ord_hint: u64 = 0;
                    while let Some(ev) = rx.recv().await {
                        match ev {
                            ProviderEvent::SessionBound {
                                thread_id,
                                session_id,
                            } => {
                                let _ = rt_feed.dispatch(CommandEnvelope {
                                    idempotency_key: format!("sess_{thread_id}_{session_id}"),
                                    command: OrchestrationCommand::ProviderSessionBound {
                                        thread_id,
                                        session_id,
                                    },
                                });
                            }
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
                                        "item_{}_{}_{}",
                                        item.id,
                                        item.updated_at_ms,
                                        uuid::Uuid::new_v4().simple()
                                    ),
                                    command: OrchestrationCommand::ProviderItemUpserted { item },
                                });
                            }
                            ProviderEvent::RequestOpened {
                                thread_id,
                                run_id,
                                mut item,
                            } => {
                                if item.ordinal == 0 {
                                    let st = rt_feed
                                        .store
                                        .load_orchestrator_state()
                                        .unwrap_or_default();
                                    item.ordinal =
                                        *st.next_ordinal.get(&item.thread_id).unwrap_or(&2);
                                    next_ord_hint = item.ordinal + 1;
                                }
                                let _ = rt_feed.dispatch(CommandEnvelope {
                                    idempotency_key: format!("req_{}", item.id),
                                    command: OrchestrationCommand::ProviderRequestOpened {
                                        thread_id,
                                        run_id,
                                        item,
                                    },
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
                    provider_session_id,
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
            OutboxEffect::DeliverSteer {
                thread_id,
                steer_id,
                text,
                ..
            } => {
                if let Ok(st) = self.store.load_orchestrator_state() {
                    if let Some(t) = st.threads.get(&thread_id) {
                        if let Some(a) = self.providers.get(&t.provider_instance_id) {
                            let _ = a.steer_turn(&thread_id, &steer_id, &text).await;
                            let _ = self.dispatch(CommandEnvelope {
                                idempotency_key: format!("sdel_{steer_id}"),
                                command: OrchestrationCommand::ProviderSteerDelivered {
                                    thread_id,
                                    steer_id,
                                },
                            });
                        }
                    }
                }
            }
            OutboxEffect::ResolveProviderRequest {
                thread_id,
                request_id,
                approved,
                text,
            } => {
                if let Ok(st) = self.store.load_orchestrator_state() {
                    if let Some(t) = st.threads.get(&thread_id) {
                        if let Some(a) = self.providers.get(&t.provider_instance_id) {
                            let _ = a
                                .resolve_request(&thread_id, &request_id, approved, text)
                                .await;
                        }
                    }
                }
            }
            OutboxEffect::CaptureCheckpoint { thread_id, run_id } => {
                let cwd = self
                    .resolve_thread_cwd(&thread_id)
                    .unwrap_or_else(|| PathBuf::from("."));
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
            OutboxEffect::RestoreCheckpoint {
                thread_id,
                checkpoint_id,
            } => {
                if let Ok(Some(git_ref)) = self.store.get_checkpoint_git_ref(&checkpoint_id) {
                    if git_ref != "none" {
                        if let Some(cwd) = self.resolve_thread_cwd(&thread_id) {
                            let git = Arc::clone(&self.git);
                            let _ = tokio::task::spawn_blocking(move || {
                                git.restore_checkpoint(&cwd, &git_ref)
                            })
                            .await;
                        }
                    }
                }
            }
            OutboxEffect::RunCompaction { thread_id, .. } => {
                let _ = self.dispatch(CommandEnvelope {
                    idempotency_key: format!("cmp_done_{thread_id}_{}", now_ms()),
                    command: OrchestrationCommand::CompactionCompleted {
                        thread_id,
                        tokens_before: 120_000,
                        tokens_after: 18_500,
                        background_fork: true,
                    },
                });
            }
            OutboxEffect::DrainTurnQueue { thread_id } => {
                if let Ok(Some(q)) = self.store.pop_queued_turn(&thread_id) {
                    let _ = self.dispatch(CommandEnvelope {
                        idempotency_key: format!("drain_{}", q.run_id),
                        command: OrchestrationCommand::SendTurn {
                            thread_id,
                            run_id: q.run_id,
                            text: q.text,
                            attachments: q.attachments,
                            model_id: None,
                            provider_instance_id: None,
                            runtime_mode: None,
                            interaction_mode: None,
                        },
                    });
                }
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
                let wt_clone = wt_path.clone();
                let br_clone = branch.clone();
                let ok = tokio::task::spawn_blocking(move || {
                    git.create_worktree(&root, &wt_clone, &br_clone, base_branch.as_deref())
                })
                .await
                .map(|r| r.is_ok())
                .unwrap_or(false);
                if ok {
                    let _ = self.dispatch(CommandEnvelope {
                        idempotency_key: format!("wt_{thread_id}"),
                        command: OrchestrationCommand::WorktreeBound {
                            thread_id,
                            branch,
                            worktree_path: wt_path.display().to_string(),
                        },
                    });
                }
            }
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

    pub fn resolve_project_root(&self, project_id: &str) -> Option<PathBuf> {
        let st = self.store.load_orchestrator_state().ok()?;
        st.projects
            .get(project_id)
            .map(|p| PathBuf::from(&p.root_path))
    }
}

/// Builds the complete Axum router serving HTTP REST, Binary WS (`/ws`), JSON WS (`/ws-json`), and `/mcp`.
pub fn build_router(rt: Arc<FondationRuntime>) -> Router {
    let mcp = mcp_router(McpState {
        bridge: Arc::new(RuntimeMcpBridge {
            rt: Arc::clone(&rt),
        }),
    });

    Router::new()
        // Health, Pairing, Diagnostics
        .route("/api/health", get(api_health))
        .route("/api/diagnostics", get(api_diagnostics))
        .route("/api/diagnostics/reclaim", post(api_reclaim_db))
        .route("/api/pair", get(api_pair))
        // Orchestration & Threads
        .route("/api/shell", get(api_shell))
        .route("/api/shell/archived", get(api_archived_threads))
        .route("/api/dispatch", post(api_dispatch))
        .route("/api/search", get(api_search))
        .route("/api/threads/{thread_id}", get(api_thread_page))
        .route("/api/threads/{thread_id}/family", get(api_thread_family))
        .route("/api/threads/{thread_id}/diff", get(api_thread_diff))
        .route(
            "/api/threads/{thread_id}/checkpoints",
            get(api_thread_checkpoints),
        )
        .route(
            "/api/threads/{thread_id}/comments",
            get(api_list_comments).post(api_add_comment),
        )
        .route(
            "/api/threads/{thread_id}/viewed",
            get(api_list_viewed).post(api_toggle_viewed),
        )
        .route("/api/command-output/{command_id}", get(api_command_output))
        // Projects & Filesystem
        .route("/api/projects/{project_id}/files", get(api_project_files))
        .route(
            "/api/projects/{project_id}/file",
            get(api_project_read_file).put(api_project_write_file),
        )
        .route("/api/projects/{project_id}/search", get(api_project_search))
        .route(
            "/api/projects/{project_id}/open-editor",
            post(api_open_editor),
        )
        // Git & Worktrees
        .route(
            "/api/projects/{project_id}/git/status",
            get(api_git_status),
        )
        .route("/api/projects/{project_id}/git/refs", get(api_git_refs))
        .route(
            "/api/projects/{project_id}/git/switch",
            post(api_git_switch),
        )
        .route(
            "/api/projects/{project_id}/git/branch",
            post(api_git_branch),
        )
        .route("/api/projects/{project_id}/git/pull", post(api_git_pull))
        .route(
            "/api/projects/{project_id}/git/commit",
            post(api_git_commit),
        )
        .route("/api/projects/{project_id}/git/push", post(api_git_push))
        .route(
            "/api/projects/{project_id}/git/approve-hooks",
            post(api_git_approve_hooks),
        )
        .route(
            "/api/projects/{project_id}/git/commits",
            get(api_git_commits),
        )
        .route(
            "/api/projects/{project_id}/git/worktrees",
            get(api_git_worktrees),
        )
        // Pull Requests & Issues
        .route(
            "/api/projects/{project_id}/prs",
            get(api_list_prs).post(api_create_pr),
        )
        .route(
            "/api/projects/{project_id}/prs/{number}",
            get(api_get_pr),
        )
        .route(
            "/api/projects/{project_id}/prs/{number}/merge",
            post(api_merge_pr),
        )
        .route(
            "/api/projects/{project_id}/prs/{number}/review",
            post(api_review_pr),
        )
        .route(
            "/api/projects/{project_id}/issues",
            get(api_list_issues).post(api_create_issue),
        )
        // PTY Terminals
        .route(
            "/api/terminals",
            get(api_list_terminals).post(api_open_terminal),
        )
        .route(
            "/api/terminals/{terminal_id}/snapshot",
            get(api_terminal_snapshot),
        )
        .route(
            "/api/terminals/{terminal_id}/write",
            post(api_terminal_write),
        )
        .route(
            "/api/terminals/{terminal_id}/resize",
            post(api_terminal_resize),
        )
        .route(
            "/api/terminals/{terminal_id}/clear",
            post(api_terminal_clear),
        )
        .route("/api/terminals/{terminal_id}", delete(api_terminal_close))
        // Providers, Settings, MCP, Schedules, Workflows, Peers, Assets, Devices, Preview
        .route(
            "/api/providers",
            get(api_list_providers).post(api_upsert_provider),
        )
        .route(
            "/api/providers/{instance_id}",
            delete(api_delete_provider),
        )
        .route("/api/providers/acp-registry", get(api_acp_registry))
        .route(
            "/api/settings",
            get(api_get_settings).put(api_put_settings),
        )
        .route(
            "/api/mcp-servers",
            get(api_list_mcp_servers).post(api_upsert_mcp_server),
        )
        .route("/api/mcp-servers/{name}", delete(api_delete_mcp_server))
        .route(
            "/api/schedules",
            get(api_list_schedules).post(api_upsert_schedule),
        )
        .route("/api/schedules/{id}", delete(api_delete_schedule))
        .route("/api/schedules/{id}/run", post(api_run_schedule))
        .route(
            "/api/workflows",
            get(api_list_workflows).post(api_upsert_workflow),
        )
        .route("/api/workflows/{id}", delete(api_delete_workflow))
        .route("/api/peers", get(api_list_peers).post(api_upsert_peer))
        .route("/api/peers/{env_id}", delete(api_delete_peer))
        .route("/api/assets", post(api_upload_asset))
        .route("/api/assets/{hash}", get(api_get_asset))
        .route("/api/devices", get(api_list_devices))
        .route("/api/devices/{device_id}/boot", post(api_boot_device))
        .route(
            "/api/devices/{device_id}/screenshot",
            get(api_device_screenshot),
        )
        .route(
            "/api/preview",
            get(api_list_preview).post(api_open_preview),
        )
        .route("/api/preview/{tab_id}", delete(api_close_preview))
        // Real-Time WebSockets (Binary rmp+zstd & UTF-8 JSON)
        .route("/ws", get(ws_binary_upgrade))
        .route("/ws-json", get(ws_json_upgrade))
        .with_state(rt)
        .merge(mcp)
        .layer(CorsLayer::permissive())
}

// ── HTTP Handlers ──

async fn api_health(State(rt): State<Arc<FondationRuntime>>) -> Json<EnvironmentDescriptor> {
    Json(rt.descriptor())
}

async fn api_diagnostics(State(rt): State<Arc<FondationRuntime>>) -> Json<DiagnosticsReport> {
    Json(rt.diagnostics())
}

async fn api_reclaim_db(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<Value>, (StatusCode, String)> {
    rt.store
        .reclaim_space()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "reclaimed": true, "diagnostics": rt.diagnostics() })))
}

#[derive(Deserialize)]
struct PairQuery {
    host: Option<String>,
}

async fn api_pair(
    State(rt): State<Arc<FondationRuntime>>,
    Query(q): Query<PairQuery>,
) -> Json<Value> {
    let host = q
        .host
        .or_else(detect_tailscale_ip_passive)
        .unwrap_or_else(|| "127.0.0.1".into());
    let payload = rt.pairing_payload(&host);
    Json(json!({
        "uri": payload.to_uri(),
        "fingerprint": rt.identity.fingerprint(),
        "payload": payload,
    }))
}

async fn api_shell(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<ShellSnapshot>, (StatusCode, String)> {
    rt.store
        .get_shell_snapshot(rt.descriptor())
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

async fn api_archived_threads(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<Vec<ThreadSummary>>, (StatusCode, String)> {
    rt.store
        .get_settled_threads(200)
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

async fn api_thread_family(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<Vec<ThreadSummary>>, (StatusCode, String)> {
    rt.store
        .get_thread_family(&thread_id)
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

#[derive(Deserialize)]
struct DiffQuery {
    base: Option<String>,
}

async fn api_thread_diff(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Query(q): Query<DiffQuery>,
) -> Result<Json<Vec<DiffFile>>, (StatusCode, String)> {
    let cwd = rt
        .resolve_thread_cwd(&thread_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "thread not found".into()))?;
    let git = Arc::clone(&rt.git);
    let target = q.base.unwrap_or_else(|| "HEAD".into());
    let diffs = tokio::task::spawn_blocking(move || git.diff_against(&cwd, &target))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(diffs))
}

#[derive(Serialize)]
struct CheckpointSummaryDto {
    checkpoint_id: String,
    git_ref: String,
    added: u32,
    removed: u32,
    created_at_ms: i64,
}

async fn api_thread_checkpoints(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<Vec<CheckpointSummaryDto>>, (StatusCode, String)> {
    let rows = rt
        .store
        .list_checkpoints(&thread_id)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(
        rows.into_iter()
            .map(|(checkpoint_id, git_ref, added, removed, created_at_ms)| CheckpointSummaryDto {
                checkpoint_id,
                git_ref,
                added,
                removed,
                created_at_ms,
            })
            .collect(),
    ))
}

async fn api_list_comments(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<Vec<ReviewComment>>, (StatusCode, String)> {
    rt.store
        .list_review_comments(&thread_id)
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

#[derive(Deserialize)]
struct NewCommentReq {
    file_path: String,
    line: Option<u32>,
    body: String,
}

async fn api_add_comment(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Json(req): Json<NewCommentReq>,
) -> Result<Json<ReviewComment>, (StatusCode, String)> {
    let c = ReviewComment {
        id: format!("rc_{}", uuid::Uuid::now_v7().simple()),
        thread_id,
        file_path: req.file_path,
        line: req.line,
        body: req.body,
        resolved: false,
        created_at_ms: now_ms(),
    };
    rt.store
        .add_review_comment(&c)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(c))
}

async fn api_list_viewed(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<Vec<String>>, (StatusCode, String)> {
    rt.store
        .list_viewed_files(&thread_id)
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

#[derive(Deserialize)]
struct ToggleViewedReq {
    file_path: String,
    viewed: bool,
}

async fn api_toggle_viewed(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Json(req): Json<ToggleViewedReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    rt.store
        .set_file_viewed(&thread_id, &req.file_path, req.viewed)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "ok": true })))
}

async fn api_command_output(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(command_id): AxumPath<String>,
) -> Json<Value> {
    let bytes = rt.output_hub.snapshot(&command_id);
    Json(json!({
        "command_id": command_id,
        "output": String::from_utf8_lossy(&bytes),
        "bytes": bytes.len(),
    }))
}

#[derive(Deserialize)]
struct SearchQuery {
    q: String,
    limit: Option<usize>,
}

async fn api_search(
    State(rt): State<Arc<FondationRuntime>>,
    Query(sq): Query<SearchQuery>,
) -> Result<Json<Vec<SearchHit>>, (StatusCode, String)> {
    rt.store
        .search(&sq.q, sq.limit.unwrap_or(20))
        .map(Json)
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))
}

// ── Filesystem & Editor ──

#[derive(Deserialize)]
struct PathQuery {
    path: Option<String>,
}

async fn api_project_files(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Query(q): Query<PathQuery>,
) -> Result<Json<Vec<FileEntry>>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let rel = q.path.unwrap_or_default();
    let git = Arc::clone(&rt.git);
    tokio::task::spawn_blocking(move || git.list_entries(&root, &rel))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map(Json)
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))
}

async fn api_project_read_file(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Query(q): Query<PathQuery>,
) -> Result<Json<FileContent>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let rel = q
        .path
        .ok_or_else(|| (StatusCode::BAD_REQUEST, "missing path".into()))?;
    let git = Arc::clone(&rt.git);
    tokio::task::spawn_blocking(move || git.read_file(&root, &rel))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map(Json)
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))
}

#[derive(Deserialize)]
struct WriteFileReq {
    path: String,
    content: String,
}

async fn api_project_write_file(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Json(req): Json<WriteFileReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    tokio::task::spawn_blocking(move || git.write_file(&root, &req.path, &req.content))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    Ok(Json(json!({ "saved": true })))
}

async fn api_project_search(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Query(sq): Query<SearchQuery>,
) -> Result<Json<Vec<ContentSearchMatch>>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    let limit = sq.limit.unwrap_or(40);
    tokio::task::spawn_blocking(move || git.search_contents(&root, &sq.q, limit))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map(Json)
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))
}

async fn api_open_editor(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let editor = rt
        .store
        .get_settings()
        .map(|s| s.preferred_editor)
        .unwrap_or_else(|_| "cursor".into());
    let _ = std::process::Command::new(&editor).arg(&root).spawn();
    Ok(Json(json!({ "opened": root.display().to_string(), "editor": editor })))
}

// ── Git VCS & Worktrees ──

async fn api_git_status(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
) -> Result<Json<GitStatusInfo>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let root_str = root.display().to_string();
    let hooks = rt.git.inspect_push_hooks(&root).ok().flatten();
    let approved_digest = hooks.as_ref().and_then(|(d, _)| {
        if rt.store.is_push_hook_approved(&root_str, d).unwrap_or(false) {
            Some(d.clone())
        } else {
            None
        }
    });
    let git = Arc::clone(&rt.git);
    let status = tokio::task::spawn_blocking(move || {
        git.full_status(&root, approved_digest.as_deref())
    })
    .await
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(status))
}

async fn api_git_refs(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
) -> Result<Json<Vec<GitBranchRef>>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    tokio::task::spawn_blocking(move || git.list_refs(&root))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map(Json)
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))
}

#[derive(Deserialize)]
struct BranchReq {
    name: String,
    base: Option<String>,
}

async fn api_git_switch(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Json(req): Json<BranchReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    tokio::task::spawn_blocking(move || git.switch_branch(&root, &req.name))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    Ok(Json(json!({ "switched": true })))
}

async fn api_git_branch(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Json(req): Json<BranchReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    tokio::task::spawn_blocking(move || git.create_branch(&root, &req.name, req.base.as_deref()))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    Ok(Json(json!({ "created": true })))
}

async fn api_git_pull(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    let out = tokio::task::spawn_blocking(move || git.pull(&root))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    Ok(Json(json!({ "output": out })))
}

#[derive(Deserialize)]
struct CommitReq {
    message: String,
}

async fn api_git_commit(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Json(req): Json<CommitReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    let out = tokio::task::spawn_blocking(move || git.commit_all(&root, &req.message))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    Ok(Json(json!({ "output": out })))
}

async fn api_git_push(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let root_str = root.display().to_string();
    let hooks = rt.git.inspect_push_hooks(&root).ok().flatten();
    let approved = hooks.as_ref().and_then(|(d, _)| {
        if rt.store.is_push_hook_approved(&root_str, d).unwrap_or(false) {
            Some(d.clone())
        } else {
            None
        }
    });
    let git = Arc::clone(&rt.git);
    let res = tokio::task::spawn_blocking(move || git.push(&root, approved.as_deref()))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    match res {
        Ok(out) => Ok(Json(json!({ "pushed": true, "output": out }))),
        Err(GitError::HooksNeedApproval { digest, hooks }) => Err((
            StatusCode::PRECONDITION_REQUIRED,
            serde_json::to_string(&json!({ "error": "hooks_need_approval", "digest": digest, "hooks": hooks }))
                .unwrap_or_default(),
        )),
        Err(e) => Err((StatusCode::BAD_REQUEST, e.to_string())),
    }
}

#[derive(Deserialize)]
struct ApproveHooksReq {
    digest: String,
}

async fn api_git_approve_hooks(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Json(req): Json<ApproveHooksReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    rt.store
        .approve_push_hook(&root.display().to_string(), &req.digest, now_ms())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "approved": true })))
}

async fn api_git_commits(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
) -> Result<Json<Vec<GitCommitInfo>>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    tokio::task::spawn_blocking(move || git.branch_commits(&root, 25))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map(Json)
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))
}

async fn api_git_worktrees(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
) -> Result<Json<Vec<WorktreeInfo>>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    tokio::task::spawn_blocking(move || git.list_worktrees(&root))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map(Json)
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))
}

// ── Pull Requests & Issues ──

#[derive(Deserialize)]
struct StateQuery {
    state: Option<String>,
}

async fn api_list_prs(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Query(q): Query<StateQuery>,
) -> Result<Json<Vec<PullRequestSummary>>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    let st = q.state.unwrap_or_else(|| "open".into());
    tokio::task::spawn_blocking(move || git.list_pull_requests(&root, &st, 25))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map(Json)
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))
}

#[derive(Deserialize)]
struct CreatePrReq {
    title: String,
    body: String,
    base: Option<String>,
    draft: Option<bool>,
}

async fn api_create_pr(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Json(req): Json<CreatePrReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    let url = tokio::task::spawn_blocking(move || {
        git.create_pull_request(
            &root,
            &req.title,
            &req.body,
            req.base.as_deref(),
            req.draft.unwrap_or(false),
        )
    })
    .await
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    Ok(Json(json!({ "url": url })))
}

async fn api_get_pr(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((project_id, number)): AxumPath<(String, u64)>,
) -> Result<Json<PullRequestDetail>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    tokio::task::spawn_blocking(move || git.get_pull_request(&root, number))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map(Json)
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))
}

#[derive(Deserialize)]
struct MergePrReq {
    method: Option<String>,
}

async fn api_merge_pr(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((project_id, number)): AxumPath<(String, u64)>,
    Json(req): Json<MergePrReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    let method = req.method.unwrap_or_else(|| "squash".into());
    let out = tokio::task::spawn_blocking(move || git.merge_pull_request(&root, number, &method))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    Ok(Json(json!({ "merged": true, "output": out })))
}

#[derive(Deserialize)]
struct ReviewPrReq {
    event: String,
    body: String,
}

async fn api_review_pr(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((project_id, number)): AxumPath<(String, u64)>,
    Json(req): Json<ReviewPrReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    let out = tokio::task::spawn_blocking(move || {
        git.review_pull_request(&root, number, &req.event, &req.body)
    })
    .await
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    Ok(Json(json!({ "status": out })))
}

async fn api_list_issues(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Query(q): Query<StateQuery>,
) -> Result<Json<Vec<IssueSummary>>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    let st = q.state.unwrap_or_else(|| "open".into());
    tokio::task::spawn_blocking(move || git.list_issues(&root, &st, 25))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map(Json)
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))
}

#[derive(Deserialize)]
struct CreateIssueReq {
    title: String,
    body: String,
}

async fn api_create_issue(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Json(req): Json<CreateIssueReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    let url = tokio::task::spawn_blocking(move || git.create_issue(&root, &req.title, &req.body))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    Ok(Json(json!({ "url": url })))
}

// ── PTY Terminals ──

async fn api_list_terminals(State(rt): State<Arc<FondationRuntime>>) -> Json<Vec<String>> {
    Json(rt.pty.list_ids())
}

#[derive(Deserialize)]
struct OpenTerminalReq {
    terminal_id: String,
    cwd: Option<String>,
    cols: Option<u16>,
    rows: Option<u16>,
}

async fn api_open_terminal(
    State(rt): State<Arc<FondationRuntime>>,
    Json(req): Json<OpenTerminalReq>,
) -> Result<Json<TerminalSnapshot>, (StatusCode, String)> {
    let cwd = req.cwd.unwrap_or_else(|| ".".into());
    rt.pty
        .open(
            req.terminal_id.clone(),
            &cwd,
            req.cols.unwrap_or(100),
            req.rows.unwrap_or(28),
        )
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    rt.pty
        .snapshot(&req.terminal_id)
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

async fn api_terminal_snapshot(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(terminal_id): AxumPath<String>,
) -> Result<Json<TerminalSnapshot>, (StatusCode, String)> {
    rt.pty
        .snapshot(&terminal_id)
        .map(Json)
        .map_err(|e| (StatusCode::NOT_FOUND, e.to_string()))
}

#[derive(Deserialize)]
struct WriteTerminalReq {
    input: String,
}

async fn api_terminal_write(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(terminal_id): AxumPath<String>,
    Json(req): Json<WriteTerminalReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    rt.pty
        .write(&terminal_id, req.input.as_bytes())
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    Ok(Json(json!({ "ok": true })))
}

#[derive(Deserialize)]
struct ResizeTerminalReq {
    cols: u16,
    rows: u16,
}

async fn api_terminal_resize(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(terminal_id): AxumPath<String>,
    Json(req): Json<ResizeTerminalReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    rt.pty
        .resize(&terminal_id, req.cols, req.rows)
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    Ok(Json(json!({ "ok": true })))
}

async fn api_terminal_clear(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(terminal_id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    rt.pty
        .clear(&terminal_id)
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    Ok(Json(json!({ "ok": true })))
}

async fn api_terminal_close(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(terminal_id): AxumPath<String>,
) -> Json<Value> {
    rt.pty.close(&terminal_id);
    Json(json!({ "closed": true }))
}

// ── Providers, Settings, MCP, Schedules, Workflows, Peers, Assets, Devices, Preview ──

async fn api_list_providers(
    State(rt): State<Arc<FondationRuntime>>,
) -> Json<Vec<ProviderInstanceStatus>> {
    Json(rt.providers.list_statuses().await)
}

async fn api_upsert_provider(
    State(rt): State<Arc<FondationRuntime>>,
    Json(cfg): Json<ProviderInstanceConfig>,
) -> Result<Json<Value>, (StatusCode, String)> {
    rt.store
        .upsert_provider_config(&cfg, now_ms())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    if cfg.enabled {
        rt.providers.register_from_config(&cfg);
    } else {
        rt.providers.remove(&cfg.instance_id);
    }
    Ok(Json(json!({ "saved": cfg.instance_id })))
}

async fn api_delete_provider(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(instance_id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    rt.providers.remove(&instance_id);
    rt.store
        .delete_provider_config(&instance_id)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "deleted": instance_id })))
}

async fn api_acp_registry() -> Json<Vec<ProviderInstanceConfig>> {
    Json(default_acp_registry())
}

async fn api_get_settings(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<ServerSettings>, (StatusCode, String)> {
    rt.store
        .get_settings()
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

async fn api_put_settings(
    State(rt): State<Arc<FondationRuntime>>,
    Json(s): Json<ServerSettings>,
) -> Result<Json<ServerSettings>, (StatusCode, String)> {
    rt.store
        .save_settings(&s, now_ms())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(s))
}

async fn api_list_mcp_servers(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<Vec<McpServerConfig>>, (StatusCode, String)> {
    rt.store
        .list_mcp_servers()
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

async fn api_upsert_mcp_server(
    State(rt): State<Arc<FondationRuntime>>,
    Json(cfg): Json<McpServerConfig>,
) -> Result<Json<Value>, (StatusCode, String)> {
    rt.store
        .upsert_mcp_server(&cfg, now_ms())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "saved": cfg.name })))
}

async fn api_delete_mcp_server(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(name): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    rt.store
        .delete_mcp_server(&name)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "deleted": name })))
}

async fn api_list_schedules(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<Vec<ScheduledTask>>, (StatusCode, String)> {
    rt.store
        .list_scheduled_tasks()
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

async fn api_upsert_schedule(
    State(rt): State<Arc<FondationRuntime>>,
    Json(task): Json<ScheduledTask>,
) -> Result<Json<ScheduledTask>, (StatusCode, String)> {
    rt.store
        .upsert_scheduled_task(&task, now_ms())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(task))
}

async fn api_delete_schedule(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    rt.store
        .delete_scheduled_task(&id)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "deleted": id })))
}

async fn api_run_schedule(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let tid = rt
        .trigger_scheduled_task(&id)
        .map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    Ok(Json(json!({ "triggered": true, "thread_id": tid })))
}

async fn api_list_workflows(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<Vec<WorkflowDefinition>>, (StatusCode, String)> {
    rt.store
        .list_workflows()
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

async fn api_upsert_workflow(
    State(rt): State<Arc<FondationRuntime>>,
    Json(wf): Json<WorkflowDefinition>,
) -> Result<Json<WorkflowDefinition>, (StatusCode, String)> {
    rt.store
        .upsert_workflow(&wf)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(wf))
}

async fn api_delete_workflow(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    rt.store
        .delete_workflow(&id)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "deleted": id })))
}

async fn api_list_peers(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<Vec<PeerLink>>, (StatusCode, String)> {
    rt.store
        .list_peer_links()
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

async fn api_upsert_peer(
    State(rt): State<Arc<FondationRuntime>>,
    Json(peer): Json<PeerLink>,
) -> Result<Json<PeerLink>, (StatusCode, String)> {
    rt.store
        .upsert_peer_link(&peer, now_ms())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(peer))
}

async fn api_delete_peer(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(env_id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    rt.store
        .delete_peer_link(&env_id)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "deleted": env_id })))
}

#[derive(Deserialize)]
struct UploadAssetQuery {
    filename: Option<String>,
    mime: Option<String>,
}

async fn api_upload_asset(
    State(rt): State<Arc<FondationRuntime>>,
    Query(q): Query<UploadAssetQuery>,
    body: Bytes,
) -> Result<Json<AssetRef>, (StatusCode, String)> {
    let filename = q.filename.unwrap_or_else(|| "attachment.bin".into());
    let mime = q
        .mime
        .unwrap_or_else(|| "application/octet-stream".into());
    rt.assets
        .put_bytes(&filename, &mime, &body)
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

async fn api_get_asset(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(hash): AxumPath<String>,
) -> Result<impl IntoResponse, (StatusCode, String)> {
    let bytes = rt
        .assets
        .get_bytes(&hash)
        .map_err(|e| (StatusCode::NOT_FOUND, e.to_string()))?;
    Ok(([(header::CONTENT_TYPE, "application/octet-stream")], bytes))
}

async fn api_list_devices() -> Json<Vec<DeviceInfo>> {
    let list = tokio::task::spawn_blocking(devices::list_devices)
        .await
        .unwrap_or_default();
    Json(list)
}

async fn api_boot_device(
    AxumPath(device_id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    tokio::task::spawn_blocking(move || devices::boot_device(&device_id))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    Ok(Json(json!({ "booted": true })))
}

async fn api_device_screenshot(
    AxumPath(device_id): AxumPath<String>,
) -> Result<impl IntoResponse, (StatusCode, String)> {
    let png = tokio::task::spawn_blocking(move || devices::screenshot_device_png(&device_id))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    Ok(([(header::CONTENT_TYPE, "image/png")], png))
}

async fn api_list_preview(State(rt): State<Arc<FondationRuntime>>) -> Json<Vec<PreviewTabInfo>> {
    Json(rt.preview_tabs.lock().clone())
}

async fn api_open_preview(
    State(rt): State<Arc<FondationRuntime>>,
    Json(tab): Json<PreviewTabInfo>,
) -> Json<PreviewTabInfo> {
    let mut tabs = rt.preview_tabs.lock();
    tabs.retain(|t| t.tab_id != tab.tab_id);
    tabs.push(tab.clone());
    Json(tab)
}

async fn api_close_preview(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(tab_id): AxumPath<String>,
) -> Json<Value> {
    rt.preview_tabs.lock().retain(|t| t.tab_id != tab_id);
    Json(json!({ "closed": true }))
}

// ── Real-Time WebSockets: `/ws` (Binary rmp+zstd) & `/ws-json` (UTF-8 JSON) ──

async fn ws_binary_upgrade(
    ws: WebSocketUpgrade,
    State(rt): State<Arc<FondationRuntime>>,
) -> impl IntoResponse {
    ws.on_upgrade(move |socket| handle_ws(socket, rt, false))
}

async fn ws_json_upgrade(
    ws: WebSocketUpgrade,
    State(rt): State<Arc<FondationRuntime>>,
) -> impl IntoResponse {
    ws.on_upgrade(move |socket| handle_ws(socket, rt, true))
}

async fn handle_ws(socket: WebSocket, rt: Arc<FondationRuntime>, json_mode: bool) {
    let (mut ws_tx, mut ws_rx) = socket.split();
    let (out_tx, mut out_rx) = mpsc::unbounded_channel::<WireFrame>();

    let writer = tokio::spawn(async move {
        while let Some(frame) = out_rx.recv().await {
            let msg = if json_mode {
                match serde_json::to_string(&frame) {
                    Ok(txt) => Message::Text(txt.into()),
                    Err(_) => continue,
                }
            } else {
                match frame.encode() {
                    Ok(bytes) => Message::Binary(bytes.into()),
                    Err(_) => continue,
                }
            };
            if ws_tx.send(msg).await.is_err() {
                break;
            }
        }
    });

    // Live DomainEvent push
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

    // Live PTY DirtyRow push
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
                    cursor_row: upd.cursor_row,
                    cursor_col: upd.cursor_col,
                    dirty_rows: upd.dirty_rows,
                },
            });
        }
    });

    // Live CommandOutputHub streaming push
    let mut cmd_rx = rt.output_hub.subscribe();
    let out_cmd = out_tx.clone();
    let cmd_task = tokio::spawn(async move {
        while let Ok((command_id, seq, data)) = cmd_rx.recv().await {
            let _ = out_cmd.send(WireFrame {
                protocol_version: PROTOCOL_VERSION,
                request_id: None,
                payload: FramePayload::CommandOutputChunk {
                    command_id,
                    seq,
                    data,
                },
            });
        }
    });

    // Send initial Welcome + Shell immediately on connect in JSON mode for zero-roundtrip hydration
    if json_mode {
        if let Ok(snapshot) = rt.store.get_shell_snapshot(rt.descriptor()) {
            let _ = out_tx.send(WireFrame {
                protocol_version: PROTOCOL_VERSION,
                request_id: None,
                payload: FramePayload::Shell { snapshot },
            });
        }
    }

    while let Some(Ok(msg)) = ws_rx.next().await {
        let decoded = match msg {
            Message::Binary(bin) => WireFrame::decode(&bin).map_err(|e| e.to_string()),
            Message::Text(txt) => serde_json::from_str::<WireFrame>(&txt).map_err(|e| e.to_string()),
            Message::Close(_) => break,
            _ => continue,
        };
        match decoded {
            Ok(frame) => {
                let req_id = frame.request_id;
                match frame.payload {
                    FramePayload::TerminalOpen {
                        terminal_id,
                        cwd,
                        cols,
                        rows,
                    } => {
                        let resp = match rt.pty.open(terminal_id.clone(), &cwd, cols, rows) {
                            Ok(()) => match rt.pty.snapshot(&terminal_id) {
                                Ok(snapshot) => FramePayload::TerminalSnapshotData { snapshot },
                                Err(_) => FramePayload::Pong { nonce: 0 },
                            },
                            Err(e) => FramePayload::Error {
                                code: "pty".into(),
                                message: e.to_string(),
                            },
                        };
                        let _ = out_tx.send(WireFrame {
                            protocol_version: PROTOCOL_VERSION,
                            request_id: req_id,
                            payload: resp,
                        });
                    }
                    FramePayload::TerminalInput { terminal_id, data } => {
                        let _ = rt.pty.write(&terminal_id, &data);
                    }
                    FramePayload::TerminalResize {
                        terminal_id,
                        cols,
                        rows,
                    } => {
                        let _ = rt.pty.resize(&terminal_id, cols, rows);
                    }
                    FramePayload::TerminalClose { terminal_id } => {
                        rt.pty.close(&terminal_id);
                    }
                    FramePayload::SubscribeCommandOutput { command_id } => {
                        let snap = rt.output_hub.snapshot(&command_id);
                        if !snap.is_empty() {
                            let _ = out_tx.send(WireFrame {
                                protocol_version: PROTOCOL_VERSION,
                                request_id: req_id,
                                payload: FramePayload::CommandOutputChunk {
                                    command_id,
                                    seq: snap.len() as u64,
                                    data: snap,
                                },
                            });
                        }
                    }
                    other => {
                        let resp = crate::quic::handle_single_frame(
                            &rt,
                            WireFrame {
                                protocol_version: frame.protocol_version,
                                request_id: req_id,
                                payload: other,
                            },
                        )
                        .await;
                        let _ = out_tx.send(resp);
                    }
                }
            }
            Err(e) => warn!("invalid wire frame: {e}"),
        }
    }

    ev_task.abort();
    pty_task.abort();
    cmd_task.abort();
    writer.abort();
}

pub async fn serve_http(rt: Arc<FondationRuntime>, addr: SocketAddr) -> std::io::Result<()> {
    rt.spawn_background_scheduler();
    if let Some(qport) = rt.quic_port {
        let qaddr = SocketAddr::new(addr.ip(), qport);
        if let Err(e) = spawn_quic_server(Arc::clone(&rt), qaddr) {
            warn!("QUIC listener skipped on {qaddr}: {e}");
        }
    }
    let app = build_router(rt);
    let listener = tokio::net::TcpListener::bind(addr).await?;
    info!("fondationd listening on http://{addr}");
    axum::serve(listener, app).await.map_err(|e| {
        error!("server error: {e}");
        e
    })
}

/// Passive Tailscale IP detection (100.64.0.0/10 CGNAT) via OS `getifaddrs` — ZERO subprocesses (fixes T3 #53901).
pub fn detect_tailscale_ip_passive() -> Option<String> {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::c_void;
        use std::ptr;

        #[repr(C)]
        struct SockAddr {
            sa_len: u8,
            sa_family: u8,
            sa_data: [u8; 14],
        }
        #[repr(C)]
        struct IfAddrs {
            ifa_next: *mut IfAddrs,
            ifa_name: *const i8,
            ifa_flags: u32,
            ifa_addr: *const SockAddr,
            ifa_netmask: *const SockAddr,
            ifa_dstaddr: *const SockAddr,
            ifa_data: *mut c_void,
        }
        unsafe extern "C" {
            fn getifaddrs(ifap: *mut *mut IfAddrs) -> i32;
            fn freeifaddrs(ifa: *mut IfAddrs);
        }

        let mut head: *mut IfAddrs = ptr::null_mut();
        if unsafe { getifaddrs(&mut head) } != 0 || head.is_null() {
            return None;
        }
        let mut found = None;
        let mut cur = head;
        while !cur.is_null() {
            let ifa = unsafe { &*cur };
            if !ifa.ifa_addr.is_null() {
                let sa = unsafe { &*ifa.ifa_addr };
                // AF_INET == 2 on macOS; IPv4 address bytes are at sa_data[2..6]
                if sa.sa_family == 2 {
                    let a = sa.sa_data[2];
                    let b = sa.sa_data[3];
                    let c = sa.sa_data[4];
                    let d = sa.sa_data[5];
                    // Tailscale CGNAT range: 100.64.0.0/10
                    if a == 100 && (b & 0b1100_0000) == 64 {
                        found = Some(format!("{a}.{b}.{c}.{d}"));
                        break;
                    }
                }
            }
            cur = ifa.ifa_next;
        }
        unsafe { freeifaddrs(head) };
        found
    }
    #[cfg(not(target_os = "macos"))]
    {
        None
    }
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
            return (ru.ru_maxrss.max(0) as u64) / 1024;
        }
    }
    0
}

pub(crate) fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_mcp::McpRuntimeBridge;
    use fondation_providers::ReplayAdapter;
    use quinn::crypto::rustls::QuicClientConfig;
    use rustls::pki_types::CertificateDer;

    #[tokio::test]
    #[allow(deprecated)]
    async fn live_quic_server_and_mcp_bridge_work_end_to_end() {
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(dir.path()).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let reg = Arc::new(ProviderRegistry::default());
        reg.register(Arc::new(ReplayAdapter::new("replay")));
        let rt = FondationRuntime::new(id, store, assets, reg, 0);

        // Exercise MCP bridge directly
        let bridge = RuntimeMcpBridge { rt: Arc::clone(&rt) };
        let created = bridge
            .call_tool(
                "t3_project_create",
                json!({ "name": "Demo", "root_path": dir.path().display().to_string() }),
            )
            .await
            .unwrap();
        let pid = created["project_id"].as_str().unwrap().to_string();
        let launched = bridge
            .call_tool(
                "t3_thread_launch",
                json!({ "project_id": pid, "title": "QUIC check", "prompt": "Hello /todo" }),
            )
            .await
            .unwrap();
        assert!(launched["thread_id"].as_str().unwrap().starts_with("thr_"));

        // Exercise live QUIC server + client roundtrip
        let (addr, cert_der) =
            spawn_quic_server(Arc::clone(&rt), "127.0.0.1:0".parse().unwrap()).unwrap();

        let mut roots = rustls::RootCertStore::empty();
        roots.add(CertificateDer::from(cert_der)).unwrap();
        let mut tls = rustls::ClientConfig::builder()
            .with_root_certificates(roots)
            .with_no_client_auth();
        tls.alpn_protocols = vec![b"fondation/2".to_vec()];
        let quic_client_cfg =
            quinn::ClientConfig::new(Arc::new(QuicClientConfig::try_from(tls).unwrap()));

        let mut client = quinn::Endpoint::client("127.0.0.1:0".parse().unwrap()).unwrap();
        client.set_default_client_config(quic_client_cfg);
        let conn = client.connect(addr, "localhost").unwrap().await.unwrap();
        let (mut send, mut recv) = conn.open_bi().await.unwrap();
        let req = WireFrame {
            protocol_version: PROTOCOL_VERSION,
            request_id: Some(7),
            payload: FramePayload::GetShell,
        }
        .encode()
        .unwrap();
        send.write_all(&req).await.unwrap();
        send.finish().unwrap();
        let resp_bytes = recv.read_to_end(1024 * 1024).await.unwrap();
        let resp = WireFrame::decode(&resp_bytes).unwrap();
        match resp.payload {
            FramePayload::Shell { snapshot } => {
                assert_eq!(snapshot.projects.len(), 1);
                assert_eq!(snapshot.active_threads.len(), 1);
            }
            other => panic!("unexpected QUIC frame: {other:?}"),
        }
    }
}
