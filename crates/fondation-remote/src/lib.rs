pub(crate) mod activity;
pub(crate) mod agent_browser;
pub(crate) mod agent_devices;
pub(crate) mod auto_settle;
pub(crate) mod automations_glue;
pub mod boot_recovery;
pub(crate) mod bot_channels;
pub mod bots_glue;
mod bots_journal_sweep;
pub mod bots_native;
pub mod bots_team_host;
pub(crate) mod checkpoint_revert;
pub(crate) mod child_approvals;
pub(crate) mod clone_to_machine;
pub(crate) mod cloud_certs;
pub(crate) mod cloud_direct;
pub(crate) mod cloud_mux;
pub(crate) mod cloud_relay;
pub(crate) mod cloud_webhooks;
mod command_ring;
pub(crate) mod composer;
pub(crate) mod connection_scopes;
pub(crate) mod desktop;
pub(crate) mod device_approval;
pub mod device_connectors;
pub(crate) mod devices;
pub mod extension_status;
pub(crate) mod faults;
pub(crate) mod force_stop;
pub(crate) mod forge_cache;
pub(crate) mod git_actions;
pub(crate) mod git_scope;
pub mod github_app;
pub(crate) mod guest_share;
pub mod host_app;
pub(crate) mod host_pressure;
mod item_ordinal;
pub(crate) mod linked_threads;
pub mod local_guard;
pub(crate) mod long_poll;
pub(crate) mod managed_policy;
pub(crate) mod mcp_bridge;
pub(crate) mod mcp_oauth;
mod mcp_tools_attachments;
mod mcp_tools_issues;
mod mcp_tools_prs;
mod mcp_tools_threads;
pub(crate) mod media;
pub(crate) mod memory_backup;
pub(crate) mod merge_conflicts;
pub(crate) mod mobile_pr;
pub(crate) mod mobile_push;
pub(crate) mod models_refresh;
pub(crate) mod native_child_work;
pub mod no_project;
pub(crate) mod notice_presence;
pub mod observability;
pub mod panic_guard;
pub(crate) mod peer_link_map;
pub(crate) mod peer_threads;
pub(crate) mod pr_code;
pub(crate) mod pr_poll;
pub mod presence;
pub(crate) mod preview_browser;
pub(crate) mod preview_control;
pub(crate) mod preview_host;
pub(crate) mod preview_stream;
pub(crate) mod project_clone;
pub(crate) mod project_icon;
pub(crate) mod project_repositories;
pub mod provider_accounts;
pub(crate) mod provider_order;
pub(crate) mod provider_sign_out;
pub(crate) mod repository_status;
pub(crate) mod requests;
pub(crate) mod resource_telemetry;
pub mod restart_resume;
pub(crate) mod review_guide;
pub mod schedule_options;
pub(crate) mod scm_discovery;
pub(crate) mod screens_extras;
pub(crate) mod secret_providers;
pub(crate) mod secret_requests;
pub mod self_update;
pub(crate) mod settings_extras;
pub(crate) mod shell;
pub(crate) mod sim_stream;
pub(crate) mod speech_models;
pub mod store_unavailable;
pub(crate) mod stream_deltas;
pub mod t3_import;
pub(crate) mod thread_branch;
pub(crate) mod thread_bulk;
pub(crate) mod thread_goals;
pub(crate) mod thread_handoff;
pub(crate) mod thread_links;
pub(crate) mod thread_merge_back;
pub(crate) mod thread_remote_agents;
pub(crate) mod thread_task_folder;
pub(crate) mod thread_titles;
pub(crate) mod timeline;
pub mod triage;
pub(crate) mod turn_effects;
mod turn_options;
pub(crate) mod turn_queue;
pub(crate) mod turn_retry;
pub(crate) mod turn_watchdog;
pub mod usage_limit;
pub(crate) mod usage_limit_sources;
pub(crate) mod usage_limits;
pub(crate) mod usage_prices;
pub mod usage_summary;
pub(crate) mod voice;
pub(crate) mod voice_openrouter;
pub(crate) mod webhook_deliveries;
mod wire_frames;
// Custom Home Screen widgets ("Make your own widgets"): spec, store, sources, MCP tools.
pub(crate) mod widgets;
// Health: daily Apple Health summaries synced from the phone, `fondation-health` MCP tools.
pub(crate) mod health;
pub(crate) mod workflows_labs;
pub(crate) mod workspace_folder;
pub(crate) mod worktree_layout;
pub mod worktree_migration;
pub(crate) mod worktree_repositories;
pub(crate) mod worktree_setup;
mod ws_outbound;

use std::collections::HashMap;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use axum::body::Bytes;
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Path as AxumPath, Query, State};
use axum::http::{StatusCode, header};
use axum::response::IntoResponse;
use axum::routing::{delete, get, post};
use axum::{Json, Router};
use fondation_auth::{AssetStore, HostIdentity, PairingPayload, TicketStore};
use fondation_git::{GitError, GitService};
use fondation_mcp::{McpState, mcp_router};
use fondation_orchestrator::decide;
use fondation_protocol::{
    AssetRef, AuthScope, CommandEnvelope, CommandReceipt, ContentSearchMatch, DeviceInfo,
    DiagnosticsReport, DomainEvent, EnvironmentDescriptor, FileContent, FileEntry, FramePayload,
    GitBranchRef, GitCommitInfo, GitStatusInfo, InteractionMode, IssueSummary, McpServerConfig,
    OrchestrationCommand, OutboxEffect, PROTOCOL_VERSION, PeerLink, PreviewTabInfo,
    ProviderInstanceConfig, ProviderInstanceStatus, PullRequestDetail, PullRequestSummary,
    ReviewComment, ScheduledTask, SearchHit, ServerSettings, ShellSnapshot, TerminalSnapshot,
    ThreadSummary, TimelinePage, TurnItem, TurnItemKind, WireFrame, WorktreeInfo,
};
use fondation_providers::{ProviderEvent, ProviderRegistry, TurnRequest, default_acp_registry};
use fondation_pty::PtyManager;
use fondation_store::FondationStore;
use futures_util::{SinkExt, StreamExt};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::{broadcast, mpsc};
use tracing::{error, info, warn};

use crate::{local_guard::keep_auth, mcp_bridge::RuntimeMcpBridge};

const COMMAND_RING_MAX_BYTES: usize = 1024 * 1024;

/// Streaming assistant snapshots (`streaming: true`) are committed at most once per window;
/// each commit is a SQLite transaction + search-index write + broadcast, so committing every
/// token caps a turn at ~20 tokens/s and backs up the provider channel. The final
/// (`streaming: false`) item is always committed immediately, so no text is ever lost.
/// `FONDATION_STREAM_COALESCE_MS` overrides the 50 ms default (`0` commits every snapshot).
fn stream_coalesce() -> Duration {
    static WINDOW: std::sync::OnceLock<Duration> = std::sync::OnceLock::new();
    *WINDOW.get_or_init(|| {
        let ms = std::env::var("FONDATION_STREAM_COALESCE_MS")
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .unwrap_or(50);
        Duration::from_millis(ms)
    })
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

    /// Whether any output of this command is still held (T3 « Output is no longer available. »).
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
struct ThreadLocation {
    project_id: String,
    worktree_path: Option<String>,
    provider_instance_id: String,
}

/// In-memory index of project roots and thread locations. Built once from the store, then
/// kept exact by applying the `Project*` / `Thread*` events of every dispatch (all project
/// and thread writes go through `dispatch`). Saves a full `load_orchestrator_state()` scan
/// (every turn item of every thread, deserialized) on each diff / git / file request.
#[derive(Default)]
struct LocationIndex {
    projects: HashMap<String, String>,
    threads: HashMap<String, ThreadLocation>,
}

impl LocationIndex {
    fn from_state(st: &fondation_orchestrator::OrchestratorState) -> Self {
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

    fn apply(&mut self, ev: &DomainEvent) {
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
    pub started_at: Instant,
    /// Bots runtime, set once by `bots_glue::install` (from `build_router`).
    pub bots: std::sync::OnceLock<fondation_bots::BotsRuntime>,
    /// The bot host behind `bots`, kept typed for the per-turn system notes.
    bot_host: std::sync::OnceLock<Arc<bots_glue::RuntimeBotHost>>,
    dispatch_lock: Mutex<()>,
    /// Secrets typed by the user, held in RAM only until the provider request is resolved.
    /// Keyed by request id; the event log only ever sees the `memory:<request_id>` marker.
    secret_vault: Mutex<HashMap<String, String>>,
    /// Lazily built; `None` until the first lookup.
    locations: Mutex<Option<LocationIndex>>,
    /// Shutdown stage: a restart drains, then freezes the dispatch path (restart_resume.rs).
    pub lifecycle: restart_resume::Lifecycle,
    /// Launcher and relaunch state of the host routes (host_app.rs).
    pub host_control: host_app::HostControl,
    /// Worktree creations a thread's first turn waits for (turn_effects.rs, B6).
    pub(crate) worktree_gates: turn_effects::WorktreeGates,
    /// Cancelled at shutdown: the background loops (schedulers, tickers, pruners) end then
    /// instead of running, and holding the runtime, forever.
    pub shutdown: tokio_util::sync::CancellationToken,
}

impl FondationRuntime {
    /// Values typed in `request_secret` cards still held in RAM: the conversation backup masks
    /// them wherever an agent may have echoed one (memory_backup::redact).
    pub(crate) fn secret_values_in_memory(&self) -> Vec<String> {
        self.secret_vault.lock().values().cloned().collect()
    }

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
                } else {
                    // A persisted disabled config wins over built-in defaults.
                    providers.remove(&c.instance_id);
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
            started_at: Instant::now(),
            bots: std::sync::OnceLock::new(),
            bot_host: std::sync::OnceLock::new(),
            dispatch_lock: Mutex::new(()),
            secret_vault: Mutex::new(HashMap::new()),
            locations: Mutex::new(None),
            lifecycle: restart_resume::Lifecycle::default(),
            host_control: host_app::HostControl::from_env(),
            worktree_gates: turn_effects::WorktreeGates::default(),
            shutdown: tokio_util::sync::CancellationToken::new(),
        })
    }

    /// Waits for `wait`, or returns `None` once the runtime shuts down (`shutdown`).
    pub(crate) async fn until_shutdown<F: std::future::Future>(
        &self,
        wait: F,
    ) -> Option<F::Output> {
        tokio::select! {
            biased;
            _ = self.shutdown.cancelled() => None,
            out = wait => Some(out),
        }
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
            // Test configuration only: FONDATION_TEST_PROTOCOL_VERSION announces another protocol so a
            // client can show "Client not supported" (T3 ThreadRouteScreen) without an old build.
            protocol_version: std::env::var("FONDATION_TEST_PROTOCOL_VERSION")
                .ok()
                .and_then(|v| v.parse().ok())
                .unwrap_or(PROTOCOL_VERSION),
            daemon_version: self_update::CURRENT_VERSION.into(),
            idle_rss_kb: current_rss_kb(),
            routes,
            tailscale_ip: ts_ip,
            // No QUIC listener: the field stays in the descriptor for older clients.
            quic_port: None,
            capabilities: environment_capabilities(),
            extensions: Vec::new(), // No extension is installed yet (phase 2 of the audit).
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
            undecodable_rows: fondation_store::undecodable_rows_skipped(),
        }
    }

    /// Starts the lightweight background scheduler ticking every 15s for cron/interval tasks.
    pub fn spawn_background_scheduler(self: &Arc<Self>) {
        let rt = Arc::clone(self);
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(15));
            loop {
                if rt.until_shutdown(interval.tick()).await.is_none() {
                    break;
                }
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
                            schedule_options::run_due_task(&rt, &task.id);
                        }
                    }
                }
            }
        });
    }

    pub fn trigger_scheduled_task(self: &Arc<Self>, task_id: &str) -> Result<String, String> {
        self.trigger_scheduled_task_with(task_id, None)
    }

    /// Runs a scheduled task. `prompt` overrides the task prompt (webhook payload filled in).
    /// Options from `schedule.<id>.options`: destination thread and workspace (T3 editor).
    /// The outcome is kept under `schedule.<id>.last_error` (T3 « Last run failed: … »).
    pub fn trigger_scheduled_task_with(
        self: &Arc<Self>,
        task_id: &str,
        prompt: Option<String>,
    ) -> Result<String, String> {
        self.trigger_scheduled_task_keyed(task_id, prompt, None)
    }

    /// `trigger_scheduled_task_with` plus the rendered webhook coalesce key, used by a bot
    /// destination to merge pending runs (`schedule_options::bot_coalesce_key`).
    pub fn trigger_scheduled_task_keyed(
        self: &Arc<Self>,
        task_id: &str,
        prompt: Option<String>,
        coalesce: Option<String>,
    ) -> Result<String, String> {
        self.trigger_scheduled_run(
            task_id,
            prompt,
            coalesce,
            fondation_bots::InboxOrigin::Local,
        )
        .map(|run| run.thread_id)
    }

    /// `trigger_scheduled_task_keyed` that also tells whether a bot destination merged the run
    /// into a pending entry (`api_hook` logs such a delivery as `coalesced`). `origin` marks
    /// the bot inbox entry: `Webhook` for a webhook delivery, whose turn runs Supervised at most.
    pub fn trigger_scheduled_run(
        self: &Arc<Self>,
        task_id: &str,
        prompt: Option<String>,
        coalesce: Option<String>,
        origin: fondation_bots::InboxOrigin,
    ) -> Result<schedule_options::ScheduledRun, String> {
        let prompt = prompt.map(schedule_options::RunPrompt::Text);
        self.trigger_scheduled_run_with(task_id, prompt, coalesce, origin)
    }

    /// A webhook delivery: the task's prompt is rendered with `request` when the run is sent,
    /// for the destination read then (a bot gets the values wrapped as data). The run is
    /// webhook-origin (a bot turn runs Supervised at most).
    pub fn trigger_webhook_run(
        self: &Arc<Self>,
        task_id: &str,
        request: Value,
        coalesce: Option<String>,
    ) -> Result<schedule_options::ScheduledRun, String> {
        self.trigger_scheduled_run_with(
            task_id,
            Some(schedule_options::RunPrompt::Webhook(request)),
            coalesce,
            fondation_bots::InboxOrigin::Webhook,
        )
    }

    fn trigger_scheduled_run_with(
        self: &Arc<Self>,
        task_id: &str,
        prompt: Option<schedule_options::RunPrompt>,
        coalesce: Option<String>,
        origin: fondation_bots::InboxOrigin,
    ) -> Result<schedule_options::ScheduledRun, String> {
        let res = self.run_scheduled_task(task_id, prompt, coalesce, origin);
        schedule_options::record_run_result(
            &self.store,
            task_id,
            res.as_ref().err().map(String::as_str),
        );
        res
    }

    fn run_scheduled_task(
        self: &Arc<Self>,
        task_id: &str,
        prompt: Option<schedule_options::RunPrompt>,
        coalesce: Option<String>,
        origin: fondation_bots::InboxOrigin,
    ) -> Result<schedule_options::ScheduledRun, String> {
        let mut opts = schedule_options::load(&self.store, task_id);
        let tasks = self
            .store
            .list_scheduled_tasks()
            .map_err(|e| e.to_string())?;
        let mut task = tasks
            .into_iter()
            .find(|t| t.id == task_id)
            .ok_or_else(|| format!("scheduled task not found: {task_id}"))?;
        // The text sent instead of the task's prompt, rendered now for the destination read
        // above (M8): a bot gets the webhook values wrapped as data.
        let bot_destination = matches!(
            opts.destination,
            Some(schedule_options::ScheduleDestination::Bot { .. })
        );
        let prompt = prompt.map(|p| match p {
            schedule_options::RunPrompt::Text(t) => t,
            schedule_options::RunPrompt::Webhook(request) if bot_destination => {
                schedule_options::render_bot_prompt(&task.prompt, &request)
            }
            schedule_options::RunPrompt::Webhook(request) => {
                schedule_options::render_template(&task.prompt, &request)
            }
        });
        // A bot destination: the run is a `schedule` entry of the bot inbox, no thread.
        if let Some(schedule_options::ScheduleDestination::Bot { bot_id }) = &opts.destination {
            let body = prompt.clone().unwrap_or_else(|| task.prompt.clone());
            let key =
                schedule_options::bot_coalesce_key(&task.id, coalesce.as_deref().unwrap_or(""));
            let (home, coalesced) =
                bots_glue::push_scheduled(self, bot_id, &task, body, key, origin)?;
            task.last_run_at_ms = Some(now_ms());
            task.last_thread_id = Some(home.clone());
            task.run_count += 1;
            let _ = self.store.upsert_scheduled_task(&task, now_ms());
            return Ok(schedule_options::ScheduledRun {
                thread_id: home,
                coalesced,
                prompt,
            });
        }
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
                .and_then(|s| {
                    fondation_orchestrator::default_project(&s.projects).map(|p| p.id.clone())
                })
                .ok_or_else(|| "no project registered for scheduled task".to_string())?
        };
        let reuse = if opts.thread_mode != "new_thread" {
            opts.thread_id.clone().filter(|id| {
                self.store
                    .load_orchestrator_state()
                    .map(|s| s.threads.contains_key(id))
                    .unwrap_or(false)
            })
        } else {
            None
        };
        let tid = match reuse {
            Some(id) => {
                // T3 `fresh_session`: same thread, new provider session for each later run.
                if opts.thread_mode == "fresh_session" {
                    schedule_options::start_fresh_session(self, &id)?;
                }
                id
            }
            None => {
                let tid = format!("thr_{}", uuid::Uuid::now_v7().simple());
                self.dispatch(CommandEnvelope {
                    idempotency_key: format!("sch_ct_{tid}"),
                    command: OrchestrationCommand::CreateThread {
                        thread_id: tid.clone(),
                        project_id,
                        title: format!("[Scheduled] {}", task.title),
                        provider_instance_id: task.provider_instance_id.clone(),
                        model_id: None,
                        // T3 clampManagedRuntimeMode: a task above the ceiling runs at it.
                        runtime_mode: managed_policy::clamp_runtime_mode(task.runtime_mode),
                        interaction_mode: InteractionMode::Default,
                        use_worktree: opts.workspace == "worktree",
                        base_branch: opts.base_branch.clone().filter(|b| !b.trim().is_empty()),
                        parent_thread_id: None,
                        link_origin: Some(format!("schedule:{}", task.id)),
                        is_side_chat: false,
                    },
                })?;
                if opts.thread_mode != "new_thread" {
                    opts.thread_id = Some(tid.clone());
                    schedule_options::save(&self.store, &task.id, &opts);
                }
                tid
            }
        };
        let rid = format!("run_{}", uuid::Uuid::now_v7().simple());
        self.dispatch(CommandEnvelope {
            idempotency_key: format!("sch_st_{rid}"),
            command: OrchestrationCommand::SendTurn {
                sender: Some(fondation_protocol::QueuedSender {
                    attribution: "automation".into(),
                    label: Some(task.title.clone()),
                    thread_id: None,
                    task_id: Some(task.id.clone()),
                }),
                model_options: None,
                thread_id: tid.clone(),
                run_id: rid,
                text: prompt.clone().unwrap_or_else(|| task.prompt.clone()),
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
        Ok(schedule_options::ScheduledRun {
            thread_id: tid,
            coalesced: false,
            prompt,
        })
    }

    /// Serializes decision + SQLite commit, notifies subscribers, and spawns outbox effects.
    pub fn dispatch(self: &Arc<Self>, envelope: CommandEnvelope) -> Result<CommandReceipt, String> {
        self.dispatch_with(envelope, false)
    }

    /// `dispatch` for the bots runtime's own creation of a bot project and home thread: the only
    /// caller allowed past `guard_bot_project_reserved` ("Bot projects are reserved for their
    /// bot."). Clients only reach `dispatch`.
    pub fn dispatch_bot_runtime(
        self: &Arc<Self>,
        envelope: CommandEnvelope,
    ) -> Result<CommandReceipt, String> {
        self.dispatch_with(envelope, true)
    }

    fn dispatch_with(
        self: &Arc<Self>,
        envelope: CommandEnvelope,
        bot_runtime: bool,
    ) -> Result<CommandReceipt, String> {
        // `decide` below: the bots runtime path skips the bot project reservation only.
        let decide = if bot_runtime {
            fondation_orchestrator::decide_for_bot_runtime
        } else {
            decide
        };
        // The team room is read-only for the human: bots post their reports there.
        if let Some(reason) = bots_team_host::room_write_refusal(self, &envelope.command) {
            return Err(reason);
        }
        // A message typed in a bot home thread goes to the bot inbox (bots_glue.rs).
        if let Some(r) = bots_glue::intercept(self, &envelope, bot_runtime) {
            return r;
        }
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
        // A merged thread that was still working settles as soon as its turn ends.
        let turn_ended = matches!(
            envelope.command,
            OrchestrationCommand::CheckpointCaptured { .. }
                | OrchestrationCommand::ProviderTurnFailed { .. }
        );
        // A run ended by Stop or a failure: its open rows close (boot_recovery.rs).
        let closes_run = match &envelope.command {
            OrchestrationCommand::CancelRun { thread_id, .. }
            | OrchestrationCommand::ProviderTurnFailed { thread_id, .. } => Some(thread_id.clone()),
            _ => None,
        };

        let title_hook;
        let (receipt, effects) = {
            let _guard = self.dispatch_lock.lock();
            if let Ok(Some(existing)) = self.store.get_receipt(&envelope.idempotency_key) {
                return Ok(existing);
            }
            let state = self
                .store
                .load_orchestrator_state()
                .map_err(|e| e.to_string())?;
            // T3 server: a thread, mode switch or turn above the managed policy's
            // limits.maxRuntimeMode, or on a driver it does not allow, is refused whatever the
            // client sent (managedRuntimeModeDenial, isManagedDriverAllowed).
            {
                let configs = std::cell::OnceCell::new();
                let driver_of = |id: &str| {
                    configs
                        .get_or_init(|| self.store.list_provider_configs().unwrap_or_default())
                        .iter()
                        .find(|c: &&ProviderInstanceConfig| c.instance_id == id)
                        .map(|c| (c.driver_kind.clone(), c.label.clone()))
                };
                if let Some(reason) =
                    managed_policy::command_denial(&state, &envelope.command, driver_of)
                {
                    return Err(reason);
                }
            }
            let now = now_ms();
            title_hook = TitleHook::of(&state, &envelope);
            let mut command = envelope.command;
            // A restart in progress: no new turn while draining, nothing at all once frozen,
            // so the turns it interrupts stay in flight for the next boot to resume.
            if let Some(reason) = restart_resume::refusal(&self.lifecycle, &command) {
                return Err(reason.to_string());
            }
            item_ordinal::normalize(&self.store, &state, &mut command);
            thread_branch::fill_initial_branch(&state, &mut command);
            // B7: a run the thread is no longer on (Stop then the next turn, "Edit from here")
            // adds no row; it may only close a row it already has. One indexed lookup, only for
            // such a run's rows.
            let superseded = fondation_orchestrator::superseded_new_row(&state, &command, |id| {
                !matches!(self.store.item_ordinal(id), Ok(None))
            });
            let decision = if let Some(item) = superseded {
                tracing::debug!(thread_id = %item.thread_id, run_id = %item.run_id, item_id = %item.id, "superseded_run_row_dropped");
                fondation_orchestrator::Decision::superseded_row(item)
            } else {
                decide(&state, command, now).map_err(|e| e.to_string())?
            };
            // C6: the fork's history is copied in the fork's own transaction.
            let fork_copy = fork_info.map(|(src, dst, ord)| fondation_store::ForkCopy {
                source_thread_id: src,
                target_thread_id: dst,
                up_to_ordinal: ord,
            });
            let (receipt, committed) = self
                .store
                .commit_decision_with_fork(
                    &envelope.idempotency_key,
                    &decision,
                    now,
                    fork_copy.as_ref(),
                )
                .map_err(|e| e.to_string())?;
            if let Some(f) = &fork_copy {
                // Session neuve sur le fork : son premier tour reçoit la conversation copiée.
                timeline::mark_context_replay(&self.store, &f.target_thread_id);
            }
            // Provider switch: the fresh session on the new provider gets the conversation so
            // far (the old provider's native session cannot carry over).
            for ev in &decision.events {
                if let fondation_protocol::DomainEvent::ContextHandoffCreated {
                    thread_id,
                    summary,
                    ..
                } = ev
                {
                    timeline::mark_handoff_replay(&self.store, thread_id, summary);
                }
                if let fondation_protocol::DomainEvent::ThreadDeleted { thread_id } = ev {
                    extension_status::forget(thread_id);
                }
            }
            if let Some(idx) = self.locations.lock().as_mut() {
                for (_, ev) in &committed {
                    idx.apply(ev);
                }
            }
            // Published under the dispatch lock: two concurrent dispatches reach subscribers in
            // commit order (seq 10 before 11), never reversed. `send` never blocks.
            for (seq, ev) in committed {
                let _ = self.events_tx.send((seq, ev));
            }
            (receipt, decision.effects)
        };

        // B6: a worktree asked for by this decision is marked before any effect starts, so the
        // turn of the same decision waits for it.
        for eff in &effects {
            if let OutboxEffect::EnsureWorktree { thread_id, .. } = eff {
                self.worktree_gates.open(thread_id);
            }
        }
        for eff in effects {
            let rt = Arc::clone(self);
            // B5: a turn effect that panics must not leave its run "working". A native bot turn
            // is closed by its run host (bots_native.rs), which cancels a lost job itself.
            let turn = match &eff {
                OutboxEffect::StartProviderTurn {
                    thread_id,
                    run_id,
                    provider_instance_id,
                    ..
                } if provider_instance_id != bots_native::NATIVE_INSTANCE_ID => {
                    Some((thread_id.clone(), run_id.clone()))
                }
                _ => None,
            };
            tokio::spawn(async move {
                let inner = tokio::spawn({
                    let rt = Arc::clone(&rt);
                    async move { rt.execute_effect(eff).await }
                });
                if let Err(e) = inner.await
                    && let Some((thread_id, run_id)) = turn
                {
                    error!(thread_id = %thread_id, run_id = %run_id, error = %e, "provider_turn_effect_panicked");
                    rt.end_orphaned_run(&thread_id, &run_id, "the turn effect panicked")
                        .await;
                }
            });
        }

        if turn_ended {
            auto_settle::settle_merged_due(self, now_ms());
        }
        if let Some(thread_id) = closes_run {
            boot_recovery::close_rows_of_ended_run(self, &thread_id);
        }

        match title_hook {
            TitleHook::FirstMessage(id, text) => thread_titles::spawn_auto_title(self, id, text),
            TitleHook::UserRenamed(id) => thread_titles::mark_user_renamed(self, &id),
            TitleHook::None => {}
        }

        Ok(receipt)
    }

    async fn execute_effect(self: Arc<Self>, effect: OutboxEffect) {
        match effect {
            // Written by a newer build (a downgrade): skipped, never retried.
            OutboxEffect::Unknown => tracing::debug!("outbox_effect_unknown_skipped"),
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
                model_options,
                ..
            } => {
                let Some(adapter) = self.providers.get(&provider_instance_id) else {
                    let _ = self
                        .report(
                            CommandEnvelope {
                                idempotency_key: format!("fail_{run_id}"),
                                command: OrchestrationCommand::ProviderTurnFailed {
                                    thread_id,
                                    run_id,
                                    code: "provider_not_found".into(),
                                    message: format!(
                                        "Unknown provider instance: {provider_instance_id}"
                                    ),
                                    detail: None,
                                },
                            },
                            true,
                        )
                        .await;
                    return;
                };

                // B6: the first turn of a worktree thread runs in that worktree, never in the
                // main checkout: it waits for the worktree and fails when it cannot be made.
                if let Err(reason) = self
                    .worktree_gates
                    .wait(&thread_id, turn_effects::WORKTREE_WAIT)
                    .await
                {
                    warn!(thread_id = %thread_id, run_id = %run_id, error = %reason, "provider_turn_worktree_unavailable");
                    let _ = self
                        .report(
                            CommandEnvelope {
                                idempotency_key: format!("fail_{run_id}"),
                                command: OrchestrationCommand::ProviderTurnFailed {
                                    thread_id,
                                    run_id,
                                    code: turn_effects::WORKTREE_FAILED_CODE.into(),
                                    message: format!(
                                        "The thread's worktree could not be created: {reason}"
                                    ),
                                    detail: None,
                                },
                            },
                            true,
                        )
                        .await;
                    return;
                }

                let cwd = self
                    .resolve_thread_cwd(&thread_id)
                    .unwrap_or_else(|| PathBuf::from("."));
                let (tx, mut rx) = mpsc::unbounded_channel();
                // First-event watchdog: a turn whose agent never answers fails with a reason.
                let progress = turn_watchdog::Progress::default();
                let feed_progress = progress.clone();
                let rt_feed = Arc::clone(&self);
                let settings = self.store.get_settings().unwrap_or_default();
                // `stream_reasoning = false`: reasoning items keep their ordinal but are only
                // published once the turn ends, instead of streaming while the model thinks.
                let stream_reasoning = settings.stream_reasoning;
                // `keep_awake_while_working`: hold a `caffeinate -i` assertion for the turn.
                // A guard: it ends with this effect, a panic included (B5).
                let awake_guard = turn_effects::KeepAwake::start(settings.keep_awake_while_working);
                let feeder = tokio::spawn(async move {
                    let mut ordinals = item_ordinal::FeedOrdinals::default();
                    let mut deferred_reasoning: Vec<TurnItem> = Vec::new();
                    // Latest `streaming: true` snapshot not yet committed (see `stream_coalesce`).
                    let mut pending: Option<TurnItem> = None;
                    let window = stream_coalesce();
                    let mut last_flush = Instant::now()
                        .checked_sub(window)
                        .unwrap_or_else(Instant::now);
                    loop {
                        let ev = match pending.as_ref() {
                            Some(_) => {
                                let deadline = tokio::time::Instant::from_std(last_flush + window);
                                tokio::select! {
                                    ev = rx.recv() => ev,
                                    _ = tokio::time::sleep_until(deadline) => {
                                        if let Some(it) = pending.take() {
                                            rt_feed.report_provider_item(it).await;
                                            last_flush = Instant::now();
                                        }
                                        continue;
                                    }
                                }
                            }
                            None => rx.recv().await,
                        };
                        let Some(ev) = ev else { break };
                        feed_progress.observe(&ev);
                        // Keep event order: anything but an item upsert first commits the
                        // pending snapshot.
                        if !matches!(ev, ProviderEvent::ItemUpserted(_))
                            && let Some(it) = pending.take()
                        {
                            rt_feed.report_provider_item(it).await;
                            last_flush = Instant::now();
                        }
                        if matches!(
                            ev,
                            ProviderEvent::TurnCompleted { .. } | ProviderEvent::TurnFailed { .. }
                        ) {
                            for item in deferred_reasoning.drain(..) {
                                rt_feed.report_provider_item(item).await;
                            }
                        }
                        match ev {
                            ProviderEvent::SessionBound {
                                thread_id,
                                session_id,
                            } => {
                                let _ = rt_feed
                                    .report(
                                        CommandEnvelope {
                                            idempotency_key: format!(
                                                "sess_{thread_id}_{session_id}"
                                            ),
                                            command: OrchestrationCommand::ProviderSessionBound {
                                                thread_id,
                                                session_id,
                                            },
                                        },
                                        false,
                                    )
                                    .await;
                            }
                            ProviderEvent::TurnStarted { thread_id, run_id } => {
                                let _ = rt_feed
                                    .report(
                                        CommandEnvelope {
                                            idempotency_key: format!("started_{run_id}"),
                                            command: OrchestrationCommand::ProviderTurnStarted {
                                                thread_id,
                                                run_id,
                                            },
                                        },
                                        true,
                                    )
                                    .await;
                            }
                            ProviderEvent::ItemUpserted(mut item) => {
                                if let TurnItemKind::CommandExecution {
                                    command_id,
                                    exit_code: Some(_),
                                    ..
                                } = &item.kind
                                {
                                    rt_feed.output_hub.mark_finished(command_id);
                                }
                                let tid = item.thread_id.clone();
                                ordinals.assign(&mut item, || rt_feed.next_ordinal(&tid));
                                if !stream_reasoning
                                    && matches!(item.kind, TurnItemKind::Reasoning { .. })
                                {
                                    deferred_reasoning.retain(|d| d.id != item.id);
                                    deferred_reasoning.push(item);
                                    continue;
                                }
                                let streaming = matches!(
                                    item.kind,
                                    TurnItemKind::AssistantMessage {
                                        streaming: true,
                                        ..
                                    }
                                );
                                let same = pending.as_ref().is_some_and(|p| p.id == item.id);
                                if !same && let Some(it) = pending.take() {
                                    rt_feed.report_provider_item(it).await;
                                    last_flush = Instant::now();
                                }
                                if streaming {
                                    // Newer snapshot of the same message replaces the old one.
                                    pending = Some(item);
                                    if last_flush.elapsed() >= window
                                        && let Some(it) = pending.take()
                                    {
                                        rt_feed.report_provider_item(it).await;
                                        last_flush = Instant::now();
                                    }
                                } else {
                                    // A final item supersedes its own pending snapshot.
                                    pending = None;
                                    rt_feed.report_provider_item(item).await;
                                    last_flush = Instant::now();
                                }
                            }
                            ProviderEvent::RequestOpened {
                                thread_id,
                                run_id,
                                mut item,
                            } => {
                                let stored = rt_feed.next_ordinal(&item.thread_id);
                                ordinals.assign_request(&mut item, stored);
                                let _ = rt_feed
                                    .report(
                                        CommandEnvelope {
                                            idempotency_key: format!("req_{}", item.id),
                                            command: OrchestrationCommand::ProviderRequestOpened {
                                                thread_id,
                                                run_id,
                                                item,
                                            },
                                        },
                                        true,
                                    )
                                    .await;
                            }
                            ProviderEvent::CommandOutput { command_id, data } => {
                                rt_feed.output_hub.push(&command_id, &data);
                            }
                            ProviderEvent::TurnCompleted { thread_id, run_id } => {
                                let _ = rt_feed
                                    .report(
                                        CommandEnvelope {
                                            idempotency_key: format!("done_{run_id}"),
                                            command: OrchestrationCommand::ProviderTurnCompleted {
                                                thread_id,
                                                run_id,
                                            },
                                        },
                                        true,
                                    )
                                    .await;
                            }
                            ProviderEvent::UsageLimited {
                                thread_id,
                                run_id,
                                reset_at_ms,
                            } => {
                                let _ = rt_feed
                                    .report(
                                        CommandEnvelope {
                                            idempotency_key: format!("limit_{run_id}"),
                                            command: OrchestrationCommand::ProviderUsageLimited {
                                                thread_id,
                                                run_id,
                                                reset_at_ms,
                                                auto_resume: true,
                                            },
                                        },
                                        true,
                                    )
                                    .await;
                            }
                            ProviderEvent::TurnUsage {
                                thread_id,
                                run_id,
                                usage,
                            } => {
                                // Usage ledger: kept when the thread is deleted.
                                let tokens = fondation_store::usage_ledger::TurnTokens {
                                    input_tokens: usage.input_tokens,
                                    output_tokens: usage.output_tokens,
                                    cache_read_tokens: usage.cache_read_tokens,
                                    cache_write_tokens: usage.cache_write_tokens,
                                    reasoning_tokens: usage.reasoning_tokens,
                                    cost_usd: usage.cost_usd,
                                    model: usage.model,
                                };
                                if let Err(e) = rt_feed.store.record_turn_usage(
                                    &thread_id,
                                    &run_id,
                                    &tokens,
                                    now_ms(),
                                ) {
                                    tracing::warn!(error = %e, run_id = %run_id, "usage_ledger_record_failed");
                                }
                            }
                            ProviderEvent::ExtensionStatus {
                                thread_id,
                                key,
                                text,
                            } => {
                                extension_status::apply(&thread_id, &key, &text);
                            }
                            // Liveness only (the first-output watchdog counts it), nothing to show.
                            ProviderEvent::AgentActivity { .. } => {}
                            ProviderEvent::TurnFailed {
                                thread_id,
                                run_id,
                                code,
                                message,
                                detail,
                            } => {
                                let _ = rt_feed
                                    .report(
                                        CommandEnvelope {
                                            idempotency_key: format!("err_{run_id}"),
                                            command: OrchestrationCommand::ProviderTurnFailed {
                                                thread_id,
                                                run_id,
                                                code,
                                                message,
                                                detail,
                                            },
                                        },
                                        true,
                                    )
                                    .await;
                            }
                        }
                    }
                    if let Some(it) = pending.take() {
                        rt_feed.report_provider_item(it).await;
                    }
                    for item in deferred_reasoning.drain(..) {
                        rt_feed.report_provider_item(item).await;
                    }
                });

                // Settings > Providers > Environment variables, secrets read from their
                // secret provider now (secret_providers.rs). Unresolved ones are left out.
                let env = self.resolve_provider_env(&provider_instance_id).await;
                // T3: a native session the provider no longer has (transcript cleaned up, or made
                // under another account) is not resumed. The new session gets the conversation.
                let mut lost_session = false;
                let provider_session_id = match provider_session_id {
                    Some(sid) if adapter.session_resumable(&sid, &env) == Some(false) => {
                        tracing::warn!(thread_id = %thread_id, provider = %provider_instance_id, "provider session missing, starting a fresh one with the conversation replayed");
                        lost_session = true;
                        None
                    }
                    other => other,
                };
                // Après "Edit from here" ou un fork, la session native est oubliée : la session
                // neuve reçoit la conversation conservée (tronquée ou copiée).
                let handoff_context = match (&provider_session_id, handoff_context) {
                    (None, None) if lost_session => {
                        timeline::lost_session_context(&self.store, &thread_id, &run_id)
                    }
                    (None, None) => timeline::take_replay_context(&self.store, &thread_id, &run_id),
                    // Provider switch: the handoff note alone gave the new provider no history.
                    (None, Some(h)) => Some(timeline::take_handoff_context(
                        &self.store,
                        &thread_id,
                        &run_id,
                        &h,
                    )),
                    (_, h) => h,
                };
                // "Merge back to source" : le dernier tour d'un fork passe avant le prompt.
                let handoff_context =
                    thread_merge_back::take_context(&self.store, &thread_id, handoff_context);
                // A turn resuming one a restart interrupted: the "do not redo" instruction.
                let handoff_context =
                    restart_resume::take_context(&self.store, &thread_id, handoff_context);
                // Bot home threads: a webhook turn gets no primary Fondation MCP server, and a
                // bot turn reaches it on its own path (bots_glue.rs, C-1 and C-3).
                // A native bot turn runs inside the daemon (bots_native.rs): no MCP session,
                // so no `fondation-computer` token is issued for it.
                let native = provider_instance_id == bots_native::NATIVE_INSTANCE_ID;
                let bot_turn = if native {
                    bots_glue::BotTurnSession::default()
                } else {
                    bots_glue::session_for_turn(self.as_ref(), &thread_id)
                };
                let mcp_endpoint_url = if native {
                    None
                } else {
                    bot_turn.primary_mcp_url(self.http_port, &thread_id)
                };
                let req = TurnRequest {
                    thread_id: thread_id.clone(),
                    run_id: run_id.clone(),
                    cwd,
                    // [ios-screens] liens « Assistant quote » : le fournisseur reçoit le texte cité.
                    text: screens_extras::expand_citations_for_provider(&text),
                    model_id,
                    provider_session_id,
                    runtime_mode,
                    interaction_mode,
                    mcp_endpoint_url,
                    // Fondation MCP servers of the session. `fondation-browser` (agent browser
                    // access, agent_browser.rs) or an "off" note; `fondation-device` (device
                    // connectors and secrets vault) joins only when the user enabled a connector.
                    session_mcp: 'session: {
                        if native {
                            break 'session fondation_providers::SessionMcp::default();
                        }
                        // `fondation-computer` and the bot's notes: bot home threads only. A
                        // webhook turn of a bot gets that alone (Ruling I10): no browser,
                        // devices, connectors, memory or widgets for webhook data to reach.
                        let b = bot_turn.session;
                        if bot_turn.webhook {
                            break 'session b;
                        }
                        let mut s = agent_browser::session_for(self.as_ref(), &thread_id);
                        // `fondation-devices` (simulators, agent-device): on unless "Allow
                        // agents to control devices" is turned off.
                        let d = agent_devices::session_for(self.as_ref(), &thread_id);
                        s.servers.extend(d.servers);
                        s.notes.extend(d.notes);
                        s.servers.extend(b.servers);
                        s.notes.extend(b.notes);
                        s.servers.extend(device_connectors::session_server(
                            self.http_port,
                            &thread_id,
                        ));
                        // OnePass (Passwords > OnePass on): its own stdio relay, same command
                        // as `onepass-mcp install`; OnePass pairs and approves the agent.
                        if let Some(onepass) = device_connectors::onepass_session_server() {
                            s.servers.push(onepass);
                            s.notes
                                .push(device_connectors::password_sources::ONEPASS_NOTE.into());
                        }
                        // `fondation-memory` (conversation backup as memory) and the project's
                        // MEMORY.md when "Use memory in new threads" is on.
                        let m = memory_backup::session_for(&self, &thread_id);
                        s.servers.extend(m.servers);
                        s.notes.extend(m.notes);
                        // `fondation-widgets`: Home Screen widgets the agent writes as JSON.
                        let w = widgets::mcp::session_for(self.http_port, &thread_id);
                        s.servers.extend(w.servers);
                        s.notes.extend(w.notes);
                        // `fondation-health`: only while Health is on and a category is allowed.
                        let h = health::mcp::session_for(
                            &health::shared(self.store.data_dir()),
                            self.http_port,
                            &thread_id,
                        );
                        s.servers.extend(h.servers);
                        s.notes.extend(h.notes);
                        s
                    },
                    handoff_context,
                    model_options,
                    env,
                    // A session that still looks resumable can be refused by the CLI once the
                    // turn runs: the fresh session then gets the conversation too.
                    // Always given (built lazily): ACP agents start a fresh session with it when theirs is gone.
                    lost_session_replay: Some({
                        let rt = Arc::clone(&self);
                        let (tid, rid) = (thread_id.clone(), run_id.clone());
                        fondation_providers::ReplayContext::new(move || {
                            timeline::lost_session_context_for(&rt.store, &tid, &rid)
                        })
                    }),
                };
                let watchdog = turn_watchdog::spawn(
                    &self,
                    &progress,
                    &thread_id,
                    &run_id,
                    &provider_instance_id,
                );
                // B13: a force stop (or any end) that landed while the environment resolved:
                // the CLI must not start and write into the chat.
                let still_waiting = self
                    .store
                    .load_orchestrator_state()
                    .ok()
                    .and_then(|st| st.threads.get(&thread_id).map(|t| t.run_state.clone()))
                    .is_some_and(|s| turn_watchdog::run_is_waiting(&s, &run_id));
                if !still_waiting {
                    info!(thread_id = %thread_id, run_id = %run_id, "provider_turn_skipped_run_ended");
                    if let Some(w) = watchdog {
                        w.abort();
                    }
                    drop(req);
                    drop(tx);
                    let _ = feeder.await;
                    drop(awake_guard);
                    return;
                }
                let result = adapter.run_turn(req, tx).await;
                if let Some(w) = watchdog {
                    w.abort();
                }
                if let Err(e) = result {
                    let _ = self
                        .report(
                            CommandEnvelope {
                                idempotency_key: format!("runerr_{run_id}"),
                                command: OrchestrationCommand::ProviderTurnFailed {
                                    thread_id: thread_id.clone(),
                                    run_id: run_id.clone(),
                                    code: "adapter_error".into(),
                                    message: e.to_string(),
                                    detail: None,
                                },
                            },
                            true,
                        )
                        .await;
                }
                if let Err(e) = feeder.await {
                    error!(thread_id = %thread_id, run_id = %run_id, error = %e, "provider_event_feeder_panicked");
                }
                // B5: the adapter returned and every event was handled; a run still open now
                // would stay "working" forever. A native bot turn is closed by its run host
                // (bots_native.rs), which cancels a lost job itself.
                if !native {
                    self.end_orphaned_run(
                        &thread_id,
                        &run_id,
                        "the agent returned without reporting the end of the turn",
                    )
                    .await;
                    // Late rows of a stopped process close once it is gone (boot_recovery.rs).
                    boot_recovery::close_rows_after_process_end(&self, &thread_id, &run_id);
                }
                drop(awake_guard);
            }
            OutboxEffect::DeliverSteer {
                thread_id,
                steer_id,
                text,
                ..
            } => {
                let adapter = self
                    .thread_provider(&thread_id)
                    .and_then(|pid| self.providers.get(&pid));
                let delivered = match adapter {
                    Some(a) => a.steer_turn(&thread_id, &steer_id, &text).await,
                    None => Err(fondation_providers::ProviderError::Unavailable(
                        "no provider for this thread".into(),
                    )),
                };
                // A1: delivered only when the agent got it; otherwise the steer becomes the next
                // queued turn instead of vanishing.
                let envelope = match delivered {
                    Ok(()) => CommandEnvelope {
                        idempotency_key: format!("sdel_{steer_id}"),
                        command: OrchestrationCommand::ProviderSteerDelivered {
                            thread_id,
                            steer_id,
                        },
                    },
                    Err(e) => {
                        info!(thread_id = %thread_id, steer_id = %steer_id, error = %e, "steer_not_delivered_queued");
                        CommandEnvelope {
                            idempotency_key: format!("sund_{steer_id}"),
                            command: OrchestrationCommand::SteerUndelivered {
                                thread_id,
                                steer_id,
                                text,
                            },
                        }
                    }
                };
                let _ = self.report(envelope, true).await;
            }
            OutboxEffect::ResolveProviderRequest {
                thread_id,
                request_id,
                approved,
                text,
                answers,
            } => {
                // A bot card is answered to the waiting `fondation-computer` call, never to the
                // provider adapter (bots_glue.rs).
                if request_id.starts_with(fondation_bots::BOT_REQUEST_PREFIX) {
                    bots_glue::resolve_card(
                        &self,
                        &thread_id,
                        &request_id,
                        approved,
                        text.as_deref(),
                    );
                    return;
                }
                // A secret answer arrives as `memory:<request_id>`: swap the marker for the
                // value held in RAM so the real secret never touches the event log.
                let text = match text {
                    Some(t) if t.starts_with("memory:") => {
                        let key = t.trim_start_matches("memory:").to_string();
                        self.secret_vault.lock().remove(&key)
                    }
                    other => other,
                };
                let adapter = self
                    .thread_provider(&thread_id)
                    .and_then(|pid| self.providers.get(&pid));
                if let Some(a) = adapter {
                    // Answers by question id (Claude `AskUserQuestion`): the adapter builds the
                    // provider's own answer payload from them.
                    let _ = if answers.is_empty() {
                        a.resolve_request(&thread_id, &request_id, approved, text)
                            .await
                    } else {
                        a.resolve_user_input(&thread_id, &request_id, &answers, text)
                            .await
                    };
                }
            }
            OutboxEffect::CaptureCheckpoint { thread_id, run_id } => {
                let cwd = self
                    .resolve_thread_cwd(&thread_id)
                    .unwrap_or_else(|| PathBuf::from("."));
                let git = Arc::clone(&self.git);
                let tid = thread_id.clone();
                // `auto_capture_checkpoints = false`: no git snapshot is taken, but the
                // orchestrator still receives a `none` checkpoint so the run can finish.
                let capture = self
                    .store
                    .get_settings()
                    .map(|s| s.auto_capture_checkpoints)
                    .unwrap_or(true);
                let capture_task = tokio::task::spawn_blocking(move || {
                    // `is_repo` only: `repo_status` would also walk the whole worktree.
                    if capture && git.is_repo(&cwd) {
                        git.capture_checkpoint(&cwd, &tid, now_ms() as u64).ok()
                    } else {
                        None
                    }
                });
                // B8: a git capture that hangs (huge tree, lock, network filesystem) must not
                // hold the run in `AwaitingCheckpoint`: past the limit the run ends with a
                // `none` checkpoint and the capture is left to finish on its own.
                let res = match tokio::time::timeout(
                    turn_effects::CHECKPOINT_CAPTURE_TIMEOUT,
                    capture_task,
                )
                .await
                {
                    Ok(joined) => joined.ok().flatten(),
                    Err(_) => {
                        warn!(thread_id = %thread_id, run_id = %run_id, timeout_s = turn_effects::CHECKPOINT_CAPTURE_TIMEOUT.as_secs(), "checkpoint_capture_timed_out");
                        None
                    }
                };

                let (cp_id, git_ref, added, removed) = match res {
                    Some(c) => (c.checkpoint_id, c.git_ref, c.added, c.removed),
                    None => (format!("cp_{run_id}"), "none".into(), 0, 0),
                };
                let _ = self
                    .report(
                        CommandEnvelope {
                            idempotency_key: format!("cp_{run_id}"),
                            command: OrchestrationCommand::CheckpointCaptured {
                                thread_id,
                                run_id,
                                checkpoint_id: cp_id,
                                git_ref,
                                added,
                                removed,
                            },
                        },
                        true,
                    )
                    .await;
            }
            OutboxEffect::RestoreCheckpoint {
                thread_id,
                checkpoint_id,
            } => {
                // Files, timeline, counters and provider session (checkpoint_revert.rs).
                if let Err((_, e)) = self.revert_to_checkpoint(&thread_id, &checkpoint_id).await {
                    warn!(thread_id = %thread_id, checkpoint_id = %checkpoint_id, error = %e, "checkpoint_revert_failed");
                }
            }
            OutboxEffect::RunCompaction { thread_id, .. } => {
                self.run_compaction(thread_id).await;
            }
            OutboxEffect::DrainTurnQueue { thread_id } => {
                // C8: the message leaves the queue only once its turn committed.
                self.drain_turn_queue(&thread_id);
            }
            OutboxEffect::CancelProviderTurn { thread_id, .. } => {
                let adapter = self
                    .thread_provider(&thread_id)
                    .and_then(|pid| self.providers.get(&pid));
                if let Some(a) = adapter {
                    let _ = a.cancel_turn(&thread_id).await;
                }
            }
            OutboxEffect::EnsureWorktree {
                thread_id,
                project_root,
                base_branch,
            } => {
                // B6: the thread's turn waits on this gate; dropped without an outcome (panic,
                // early return) it fails the turn instead of leaving it waiting.
                let gate = turn_effects::GateGuard::new(&self.worktree_gates, &thread_id);
                // Projet multi-dépôts : un worktree par dépôt choisi (worktree_repositories.rs).
                let chosen = self.worktree_repositories_for_thread(&thread_id);
                // Hors du dépôt (T3 `~/.t3/worktrees`) : la copie principale reste propre.
                let worktrees_root = self.worktrees_root();
                let wt_path = worktree_repositories::thread_workspace(
                    &worktrees_root,
                    std::path::Path::new(&project_root),
                    &thread_id,
                );
                let branch = format!("fondation/{}", turn_effects::branch_suffix(&thread_id));
                let git = Arc::clone(&self.git);
                let root = PathBuf::from(project_root);
                let wt_clone = wt_path.clone();
                let br_clone = branch.clone();
                // Réglage "Worktree submodules" : surcharge du projet, environnement, puis t3.json
                // (worktree_layout.rs), défaut récursif.
                let thread_project = self
                    .store
                    .load_orchestrator_state()
                    .ok()
                    .and_then(|st| st.threads.get(&thread_id).map(|t| t.project_id.clone()));
                let submodules = worktree_layout::resolve_submodules(
                    |k| self.store.get_kv(k).ok().flatten(),
                    thread_project.as_deref(),
                    &root,
                );
                // `worktreeLayout.create` du t3.json, seulement s'il est approuvé tel quel.
                let layout_create = thread_project.as_deref().and_then(|p| {
                    let approved = self
                        .store
                        .get_kv(&worktree_layout::approvals_key(p))
                        .ok()
                        .flatten()
                        .unwrap_or_default();
                    worktree_layout::runnable(&root, &approved, "create")
                });
                // Suivi réel des étapes (worktree_setup.rs, carte T3 "Worktree setup").
                let setup_script = self.store.load_orchestrator_state().ok().and_then(|st| {
                    let pid = st.threads.get(&thread_id)?.project_id.clone();
                    st.projects.get(&pid)?.setup_script.clone()
                });
                let tracker = worktree_setup::SetupTracker::begin(
                    &thread_id,
                    &branch,
                    base_branch.as_deref(),
                    &wt_path,
                    setup_script.as_deref(),
                );
                let tr = tracker.clone();
                let res = tokio::task::spawn_blocking(move || {
                    tr.stage("fetch", "running", None);
                    match worktree_setup::fetch_base(&root, base_branch.as_deref()) {
                        None => tr.stage("fetch", "skipped", None),
                        Some(Ok(())) => tr.stage("fetch", "done", None),
                        Some(Err(e)) => tr.stage("fetch", "warning", Some(e)),
                    }
                    tr.stage("checkout", "running", None);
                    let tid = wt_clone
                        .file_name()
                        .map(|n| n.to_string_lossy().into_owned())
                        .unwrap_or_default();
                    let r = if let Some(cmd) = layout_create.as_deref() {
                        // Le projet monte lui-même le dossier du fil (t3.json worktreeLayout.create).
                        let repos = chosen.clone().unwrap_or_default();
                        let env = worktree_layout::LayoutEnv {
                            project_root: &root,
                            worktree_root: &wt_clone,
                            branch: &br_clone,
                            base: base_branch.as_deref(),
                            repositories: &repos,
                        };
                        worktree_layout::run(cmd, &env, worktree_layout::CREATE_TIMEOUT, |l| {
                            tr.push_tail("checkout", l)
                        })
                    } else {
                        worktree_repositories::create_thread_worktrees(
                            &git,
                            &worktrees_root,
                            &root,
                            &tid,
                            &br_clone,
                            base_branch.as_deref(),
                            chosen.as_deref(),
                            &submodules,
                        )
                        .map(|_| ())
                        .map_err(|e| e.to_string())
                    };
                    match &r {
                        Ok(()) => {
                            tr.stage("checkout", "done", None);
                            let sub =
                                if submodules == "none" || !worktree_setup::has_submodules(&root) {
                                    "skipped"
                                } else {
                                    "done"
                                };
                            tr.stage("submodules", sub, None);
                        }
                        Err(_) => tr.stage("checkout", "failed", None),
                    }
                    r
                })
                .await
                .unwrap_or_else(|e| Err(e.to_string()));
                match res {
                    Ok(()) => {
                        let bound = self
                            .report(
                                CommandEnvelope {
                                    idempotency_key: format!("wt_{thread_id}"),
                                    command: OrchestrationCommand::WorktreeBound {
                                        thread_id: thread_id.clone(),
                                        branch,
                                        worktree_path: wt_path.display().to_string(),
                                    },
                                },
                                true,
                            )
                            .await;
                        // The turn may start once the thread points at its worktree.
                        gate.finish(bound.map(|_| ()));
                        let tr = tracker.clone();
                        let cwd = wt_path.clone();
                        // Détaché : un script de setup long ne bloque pas les autres effets.
                        drop(tokio::task::spawn_blocking(move || {
                            // Managed policy (T3 worktreeLayoutCommands: false): none runs.
                            let denied = managed_policy::capability_denial(
                                managed_policy::Capability::WorktreeLayoutCommands,
                            );
                            match tr.setup_command() {
                                Some(_) if denied.is_some() => {
                                    let reason = denied.unwrap_or_default();
                                    tr.push_tail("setup-script", reason.clone());
                                    tr.stage("setup-script", "skipped", Some(reason));
                                }
                                Some(cmd) => {
                                    tr.stage("setup-script", "running", None);
                                    let ok = worktree_setup::run_setup_script(&tr, &cwd, &cmd);
                                    tr.stage(
                                        "setup-script",
                                        if ok { "done" } else { "failed" },
                                        None,
                                    );
                                }
                                None => tr.stage("setup-script", "skipped", None),
                            }
                            tr.stage("agent", "done", None);
                            tr.finish("done", None);
                        }));
                    }
                    Err(e) => {
                        warn!(thread_id = %thread_id, error = %e, "worktree_create_failed");
                        gate.finish(Err(e.clone()));
                        tracker.finish("failed", Some(e));
                    }
                }
            }
        }
    }

    fn dispatch_provider_item(self: &Arc<Self>, item: TurnItem) {
        linked_threads::ensure_link_targets(self, &item);
        let item_id = item.id.clone();
        if let Err(e) = self.dispatch(provider_item_envelope(item)) {
            warn!(item_id = %item_id, error = %e, "provider_item_dispatch_failed");
        }
    }

    /// A provider item from the turn feeder (C3): logged on failure, and a final item (not a
    /// streaming snapshot, which the next one replaces) is retried while the store is busy, so
    /// the final answer is never lost to a locked database.
    async fn report_provider_item(self: &Arc<Self>, item: TurnItem) {
        linked_threads::ensure_link_targets(self, &item);
        let retry = !matches!(
            item.kind,
            TurnItemKind::AssistantMessage {
                streaming: true,
                ..
            }
        );
        let _ = self.report(provider_item_envelope(item), retry).await;
    }

    /// Runs `f` on the location index, building it from the store if needed. On a miss the
    /// index is rebuilt once (covers rows written outside `dispatch`, e.g. in tests).
    fn with_locations<T>(&self, f: impl Fn(&LocationIndex) -> Option<T>) -> Option<T> {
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

    /// Provider instance currently bound to a thread.
    fn thread_provider(&self, thread_id: &str) -> Option<String> {
        self.with_locations(|idx| {
            idx.threads
                .get(thread_id)
                .map(|t| t.provider_instance_id.clone())
        })
    }

    /// Next free timeline ordinal of a thread (`MAX(ordinal) + 1`, 2 for an empty thread),
    /// read from the last item only instead of loading the whole orchestrator state.
    fn next_ordinal(&self, thread_id: &str) -> u64 {
        match self.store.get_thread_page(thread_id, None, 1) {
            Ok(page) => page.items.last().map(|i| i.ordinal + 1).unwrap_or(2),
            Err(_) => 2,
        }
    }
}

/// Builds the complete Axum router serving HTTP REST, Binary WS (`/ws`), JSON WS (`/ws-json`), and `/mcp`.
pub fn build_router(rt: Arc<FondationRuntime>) -> Router {
    let guard = Arc::new(local_guard::Guard::for_data_dir(rt.store.data_dir()));
    let activity = activity::activity_router(Arc::clone(&rt));
    let composer = composer::composer_router(Arc::clone(&rt));
    let timeline = timeline::timeline_router(Arc::clone(&rt));
    let peer_threads = peer_threads::peer_threads_router(Arc::clone(&rt));
    let peer_link_map = peer_link_map::peer_link_map_router(Arc::clone(&rt));
    let shell = shell::shell_router(Arc::clone(&rt));
    let no_project = no_project::no_project_router(Arc::clone(&rt));
    let project_clone = project_clone::project_clone_router(Arc::clone(&rt));
    let triage = triage::triage_router(Arc::clone(&rt));
    let usage_limit = usage_limit::usage_limit_router(Arc::clone(&rt));
    auto_settle::spawn_ticker(Arc::clone(&rt));
    let force_stop = force_stop::force_stop_router(Arc::clone(&rt));
    let restart_resume_routes = restart_resume::restart_resume_router(Arc::clone(&rt));
    let turn_retry_routes = turn_retry::turn_retry_router(Arc::clone(&rt));
    let host_pressure = host_pressure::host_pressure_router(Arc::clone(&rt));
    let usage_prices = usage_prices::usage_prices_router(Arc::clone(&rt));
    let settings_extras = settings_extras::settings_extras_router(Arc::clone(&rt));
    let schedule_options_routes = schedule_options::schedule_options_router(Arc::clone(&rt));
    let device_approval = device_approval::device_approval_router(Arc::clone(&rt));
    let device_connectors_routes = device_connectors::device_connectors_router(Arc::clone(&rt));
    let pr_code = pr_code::pr_code_router(Arc::clone(&rt));
    let mobile_pr = mobile_pr::mobile_pr_router(Arc::clone(&rt));
    let review_guide = review_guide::review_guide_router(Arc::clone(&rt));
    // `/api/bots` and `POST /mcp/computer/{thread_id}`, behind the same guard (bots_glue.rs).
    let bots_routes = bots_glue::install(&rt, None);
    // `/api/automations` (automations_glue.rs, docs/automations/SPEC.md).
    let automations_routes = automations_glue::install(&rt);
    let workflows_routes =
        workflows_labs::workflows_labs_router(Some(Arc::new(workflows_labs::RuntimeAgentHost {
            rt: Arc::clone(&rt),
        })));
    let mcp_oauth_routes = mcp_oauth::mcp_oauth_router(Arc::clone(&rt));
    let observability_routes = observability::observability_router(Arc::clone(&rt));
    let cloud_relay_routes = cloud_relay::cloud_relay_router(Arc::clone(&rt));
    let agent_browser_routes = agent_browser::agent_browser_router(Arc::clone(&rt));
    let agent_devices_routes = agent_devices::agent_devices_router(Arc::clone(&rt));
    let desktop_routes = desktop::desktop_router(Arc::clone(&rt));
    let presence_routes = presence::presence_router(Arc::clone(&rt));
    let github_app_routes = github_app::github_app_router(Arc::clone(&rt));
    let memory_backup_routes = memory_backup::memory_backup_router(Arc::clone(&rt));
    let widgets_routes = widgets::widgets_router(Arc::clone(&rt));
    let health_routes = health::health_router(Arc::clone(&rt));
    let media_routes = media::media_router(Arc::clone(&rt));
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
        .route("/api/shell", get(api_shell).layer(page_compression()))
        .route(
            "/api/shell/archived",
            get(api_archived_threads).layer(page_compression()),
        )
        .route(
            "/api/shell/active",
            get(api_active_threads).layer(page_compression()),
        )
        .route("/api/dispatch", post(api_dispatch))
        .route("/api/search", get(api_search))
        .route(
            "/api/threads/{thread_id}",
            get(api_thread_page).layer(page_compression()),
        )
        .route("/api/threads/{thread_id}/family", get(api_thread_family))
        .route(
            "/api/threads/{thread_id}/native-child-work",
            get(native_child_work::api_native_child_work),
        )
        .route("/api/threads/{thread_id}/diff", get(api_thread_diff))
        .route(
            "/api/threads/{thread_id}/repositories",
            get(api_thread_repositories),
        )
        .route(
            "/api/threads/{thread_id}/requests/{request_id}/secret",
            post(api_respond_secret),
        )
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
            "/api/projects/{project_id}/files/search",
            get(api_project_search_files),
        )
        .route(
            "/api/projects/{project_id}/files/first",
            get(api_project_first_files),
        )
        .route(
            "/api/projects/{project_id}/file/raw",
            get(api_project_read_file_raw),
        )
        .route(
            "/api/projects/{project_id}/open-editor",
            post(api_open_editor),
        )
        // Git & Worktrees
        .route("/api/projects/{project_id}/git/status", get(api_git_status))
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
        .route("/api/projects/{project_id}/prs/{number}", get(api_get_pr))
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
        .route("/api/terminals/status", get(api_terminal_statuses))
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
        .route("/api/providers/{instance_id}", delete(api_delete_provider))
        .route("/api/providers/acp-registry", get(api_acp_registry))
        .route("/api/providers/configs", get(api_list_provider_configs))
        .route(
            "/api/kv/{key}",
            get(api_get_kv).put(api_put_kv).delete(api_delete_kv),
        )
        .route("/api/settings", get(api_get_settings).put(api_put_settings))
        .route("/api/import/t3-settings", post(api_import_t3_settings))
        .route(
            "/api/import/t3-settings/undo",
            post(api_import_t3_settings_undo),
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
        .route("/api/peers", get(api_list_peers).post(api_upsert_peer))
        .route("/api/peers/{env_id}", delete(api_delete_peer))
        .route("/api/assets", post(api_upload_asset))
        .route("/api/assets/{hash}", get(api_get_asset))
        .route("/api/devices", get(api_list_devices))
        .route("/api/devices/{device_id}/boot", post(api_boot_device))
        .route(
            "/api/devices/{device_id}/shutdown",
            post(api_shutdown_device),
        )
        .route(
            "/api/devices/{device_id}/screenshot",
            get(api_device_screenshot),
        )
        .route("/api/preview", get(api_list_preview).post(api_open_preview))
        .route("/api/preview/{tab_id}", delete(api_close_preview))
        // Real-Time WebSockets (Binary rmp+zstd & UTF-8 JSON)
        .route("/ws", get(ws_binary_upgrade))
        .route("/ws-json", get(ws_json_upgrade))
        .merge(requests::requests_router())
        .merge(host_app::host_app_router(Arc::clone(&rt)))
        .merge(extension_status::extension_status_router())
        .merge(child_approvals::child_approvals_router())
        .merge(connection_scopes::connection_scopes_router())
        .merge(thread_task_folder::thread_task_folder_router())
        .merge(repository_status::repository_status_router())
        .merge(models_refresh::models_refresh_router())
        .merge(provider_sign_out::provider_sign_out_router())
        .merge(git_actions::git_actions_router())
        .merge(checkpoint_revert::checkpoint_revert_router())
        .merge(clone_to_machine::clone_to_machine_router())
        .merge(thread_handoff::thread_handoff_router())
        .merge(thread_remote_agents::thread_remote_agents_router())
        .merge(project_repositories::project_repositories_router())
        .merge(worktree_repositories::worktree_repositories_router())
        .merge(worktree_setup::worktree_setup_router())
        .merge(worktree_layout::worktree_layout_router())
        .merge(secret_providers::secret_providers_router())
        .merge(usage_limit_sources::usage_limit_sources_router())
        .merge(usage_limit_sources::text_generators_router())
        .merge(usage_limits::usage_limits_router())
        .merge(screens_extras::screens_extras_router())
        .merge(project_icon::project_icon_router())
        .merge(thread_links::thread_links_router())
        .merge(thread_goals::thread_goals_router())
        .merge(thread_bulk::thread_bulk_router())
        .merge(thread_merge_back::thread_merge_back_router())
        .merge(merge_conflicts::merge_conflicts_router())
        .merge(workspace_folder::workspace_folder_router())
        .merge(turn_queue::turn_queue_router())
        .merge(notice_presence::notice_presence_router())
        .with_state(rt)
        .merge(mcp)
        .merge(cloud_relay_routes)
        .merge(activity)
        .merge(composer)
        .merge(timeline)
        .merge(peer_threads)
        .merge(peer_link_map)
        .merge(shell)
        .merge(no_project)
        .merge(project_clone)
        .merge(triage)
        .merge(usage_limit)
        .merge(force_stop)
        .merge(restart_resume_routes)
        .merge(turn_retry_routes)
        .merge(host_pressure)
        .merge(devices::devices_router())
        .merge(device_approval)
        .merge(device_connectors_routes)
        .merge(pr_code)
        .merge(mobile_pr)
        .merge(review_guide)
        .merge(bots_routes)
        .merge(automations_routes)
        .merge(workflows_routes)
        .merge(usage_prices)
        .merge(settings_extras)
        .merge(scm_discovery::scm_discovery_router())
        .merge(preview_control::preview_control_router())
        .merge(preview_host::preview_host_router())
        .merge(preview_stream::preview_stream_router())
        .merge(agent_browser_routes)
        .merge(agent_devices_routes)
        .merge(desktop_routes)
        .merge(presence_routes)
        .merge(schedule_options_routes)
        .merge(mcp_oauth_routes)
        .merge(observability_routes)
        .merge(speech_models::speech_models_router())
        .merge(voice::voice_router())
        .merge(github_app_routes)
        .merge(memory_backup_routes)
        .merge(widgets_routes)
        .merge(health_routes)
        .merge(media_routes)
        .merge(managed_policy::policy_router())
        .layer(axum::middleware::from_fn(long_poll::no_store_by_default))
        .layer(axum::middleware::from_fn(managed_policy::enforce))
        .layer(axum::middleware::from_fn(faults::inject_faults))
        .layer(axum::middleware::from_fn(observability::trace_http))
        // Host allowlist, Origin check and API token for non-local peers (report F-2). No CORS
        // layer: browsers on other origins cannot read any answer.
        .layer(axum::middleware::from_fn_with_state(
            guard,
            local_guard::enforce,
        ))
        // Outermost: a handler that panics answers 500 and the daemon keeps serving.
        .layer(axum::middleware::from_fn(panic_guard::catch_panics))
}

/// Gzip for the JSON pages the clients fetch most (a long thread's first page is about 130 KB, 60 KB
/// gzipped). Only on these routes: streamed answers (previews, events) must not wait in an encoder.
/// Clients that do not send `Accept-Encoding: gzip` get the plain body.
fn page_compression() -> tower_http::compression::CompressionLayer {
    tower_http::compression::CompressionLayer::new()
        .gzip(true)
        .quality(tower_http::CompressionLevel::Fastest)
}

/// Prevents idle sleep while a provider turn runs (macOS `caffeinate -i`).
/// Returns `None` when the tool is missing or on other platforms.
/// One provider item upsert, under a key unique to this version of the item.
fn provider_item_envelope(item: TurnItem) -> CommandEnvelope {
    CommandEnvelope {
        idempotency_key: format!(
            "item_{}_{}_{}",
            item.id,
            item.updated_at_ms,
            uuid::Uuid::new_v4().simple()
        ),
        command: OrchestrationCommand::ProviderItemUpserted { item },
    }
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
    // On the blocking pool: the incremental steps release the store between them (C4).
    let store = Arc::clone(&rt.store);
    tokio::task::spawn_blocking(move || store.reclaim_space())
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(
        json!({ "reclaimed": true, "diagnostics": rt.diagnostics() }),
    ))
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

#[derive(Debug, Deserialize, Default)]
struct ActivePageQuery {
    offset: Option<usize>,
    limit: Option<usize>,
}

/// `GET /api/shell/active?offset=&limit=`: active threads past the ones the shell carries
/// (audit C10: the shell held 200 and older active threads vanished from the list).
async fn api_active_threads(
    State(rt): State<Arc<FondationRuntime>>,
    Query(q): Query<ActivePageQuery>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let limit = q.limit.unwrap_or(200).clamp(1, 1000);
    let offset = q.offset.unwrap_or(0);
    let threads = rt
        .store
        .get_active_threads_page(limit, offset)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let total = rt
        .store
        .active_thread_count()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(
        json!({ "threads": threads, "total": total, "offset": offset }),
    ))
}

/// [threads-A] `?offset=&limit=` pages older settled threads (Arrange threads "Show more").
#[derive(Debug, Deserialize, Default)]
struct ArchivedPageQuery {
    offset: Option<usize>,
    limit: Option<usize>,
    /// `exclude` (default), `include` or `only` archived threads.
    archived: Option<String>,
}

async fn api_archived_threads(
    State(rt): State<Arc<FondationRuntime>>,
    Query(q): Query<ArchivedPageQuery>,
) -> Result<Json<Vec<ThreadSummary>>, (StatusCode, String)> {
    let offset = q.offset.unwrap_or(0);
    // Test hook: an older page fails, so the client shows "Could not load older threads. Retry".
    if offset > 0 && std::env::var("FONDATION_TEST_ARCHIVED_PAGE_FAIL").as_deref() == Ok("1") {
        return Err((
            StatusCode::SERVICE_UNAVAILABLE,
            "older settled threads unavailable".into(),
        ));
    }
    let filter = fondation_store::thread_archive::ArchivedFilter::parse(q.archived.as_deref())
        .ok_or((
            StatusCode::BAD_REQUEST,
            "archived must be exclude, include or only".to_string(),
        ))?;
    rt.store
        .get_settled_threads_page_filtered(q.limit.unwrap_or(200).min(500), offset, filter)
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

async fn api_dispatch(
    State(rt): State<Arc<FondationRuntime>>,
    Json(env): Json<CommandEnvelope>,
) -> Result<Json<CommandReceipt>, axum::response::Response> {
    // The team room is read-only: refused before anything, a `/goal` command included.
    if let Some(refused) = bots_team_host::room_dispatch_refusal(&rt, &env.command) {
        return Err(refused);
    }
    // `/goal ...` (T3 parseGoalCommand) : commande d'objectif, jamais envoyée à l'agent.
    if let Some((tid, text, n)) = thread_goals::turn_text(&env.command) {
        let tid = tid.to_string();
        if let Some(r) = thread_goals::apply_text_command(&rt, &tid, text, n) {
            return r
                .map(|_| {
                    Json(CommandReceipt {
                        idempotency_key: env.idempotency_key.clone(),
                        committed_seq: 0,
                        thread_id: Some(tid),
                    })
                })
                .map_err(IntoResponse::into_response);
        }
    }
    if let Some(refused) = workspace_folder::move_refusal(&rt, &env.command) {
        return Err(refused.into_response());
    }
    if let Some(refused) = thread_handoff::send_refusal(&rt, &env.command) {
        return Err(refused.into_response());
    }
    if let Some(refused) = connection_scopes::refusal(&env.command) {
        return Err(refused.into_response());
    }
    rt.dispatch(env)
        .map(Json)
        .map_err(|e| (bots_glue::dispatch_error_status(&e), e).into_response())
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
    /// Comparison target. `auto` (or absent with a scope) resolves to the default branch.
    base: Option<String>,
    /// T3 diff scope: `changes` (vs merge-base), `uncommitted` (vs HEAD),
    /// `turn` (between the last two checkpoints), `commits` (merge-base..HEAD).
    scope: Option<String>,
    ignore_ws: Option<bool>,
    /// T3 ReviewSheet "Repository" picker: relative path of one repository of a multi-repository
    /// thread workspace. Absent on such a workspace = "All repositories" (paths are prefixed).
    repo: Option<String>,
}

async fn api_thread_diff(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Query(q): Query<DiffQuery>,
) -> Result<impl IntoResponse, (StatusCode, String)> {
    let cwd = rt
        .resolve_thread_cwd(&thread_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "thread not found".into()))?;
    let git = Arc::clone(&rt.git);
    let ignore_ws = q.ignore_ws.unwrap_or(false);
    let Some(scope) = q.scope.clone() else {
        // Legacy form: `?base=<ref>` diffs the working tree against that ref.
        let target = q.base.unwrap_or_else(|| "HEAD".into());
        let label = target.clone();
        let diffs = tokio::task::spawn_blocking(move || {
            if ignore_ws {
                git.diff_with_options(&cwd, &target, None, false, true)
            } else {
                git.diff_against(&cwd, &target)
            }
        })
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(merge_conflicts::git_error_status)?;
        return Ok(([("x-fondation-diff-base", label)], Json(diffs)));
    };
    let checkpoints: Vec<String> = if scope == "turn" {
        rt.store
            .list_checkpoints(&thread_id)
            .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
            .into_iter()
            .map(|(_, git_ref, ..)| git_ref)
            .filter(|r| r != "none")
            .take(2)
            .collect()
    } else {
        Vec::new()
    };
    let requested = q.base.filter(|b| !b.is_empty() && b != "auto");
    // Multi-repository thread workspace (worktree_repositories.rs): its folder is not a repository,
    // each chosen repository has its own worktree below it. Diff each one, or the picked one.
    if !cwd.join(".git").exists() || q.repo.as_deref().is_some_and(|r| r != "." && !r.is_empty()) {
        let root = cwd.clone();
        let only = q.repo.clone().filter(|r| r != "." && !r.is_empty());
        let (label, diffs) = tokio::task::spawn_blocking(move || {
            let repos = project_repositories::discover(&root);
            let mut out = Vec::new();
            let mut label = String::from("HEAD");
            for r in repos
                .iter()
                .filter(|r| only.as_ref().is_none_or(|o| o == &r.relative_path))
            {
                let path = std::path::PathBuf::from(&r.repository_path);
                let base = requested
                    .clone()
                    .or_else(|| git.default_base_ref(&path))
                    .unwrap_or_else(|| "HEAD".into());
                let res = match scope.as_str() {
                    "uncommitted" => git.diff_with_options(&path, "HEAD", None, false, ignore_ws),
                    "commits" => git.diff_with_options(&path, &base, Some("HEAD"), true, ignore_ws),
                    // Checkpoints are refs of the thread's root repository only.
                    "turn" => Ok(Vec::new()),
                    _ => git.diff_with_options(&path, &base, None, true, ignore_ws),
                };
                label = if scope == "uncommitted" {
                    "HEAD".into()
                } else {
                    base
                };
                let Ok(files) = res else { continue };
                for mut f in files {
                    if only.is_none() && r.relative_path != "." && !r.relative_path.is_empty() {
                        f.path = format!("{}/{}", r.relative_path, f.path);
                    }
                    out.push(f);
                }
            }
            (label, out)
        })
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        return Ok(([("x-fondation-diff-base", label)], Json(diffs)));
    }
    let (label, diffs) = tokio::task::spawn_blocking(move || {
        let base = requested
            .or_else(|| git.default_base_ref(&cwd))
            .unwrap_or_else(|| "HEAD".into());
        match scope.as_str() {
            "uncommitted" => git
                .diff_with_options(&cwd, "HEAD", None, false, ignore_ws)
                .map(|d| ("HEAD".to_string(), d)),
            "commits" => git
                .diff_with_options(&cwd, &base, Some("HEAD"), true, ignore_ws)
                .map(|d| (base, d)),
            "turn" => match checkpoints.as_slice() {
                [latest, prev, ..] => git
                    .diff_with_options(&cwd, prev, Some(latest), false, ignore_ws)
                    .map(|d| ("previous turn".to_string(), d)),
                [latest] => git
                    .diff_with_options(&cwd, &format!("{latest}^"), Some(latest), false, ignore_ws)
                    .map(|d| ("turn start".to_string(), d)),
                [] => Ok(("no turn yet".to_string(), Vec::new())),
            },
            _ => git
                .diff_with_options(&cwd, &base, None, true, ignore_ws)
                .map(|d| (base, d)),
        }
    })
    .await
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(([("x-fondation-diff-base", label)], Json(diffs)))
}

/// Repositories of a thread's workspace (T3 ReviewSheet "Repository" picker): the folder itself
/// when it is a repository, else every repository worktree below it.
async fn api_thread_repositories(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<Vec<project_repositories::ProjectRepository>>, (StatusCode, String)> {
    let cwd = rt
        .resolve_thread_cwd(&thread_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "thread not found".into()))?;
    let list = tokio::task::spawn_blocking(move || project_repositories::discover(&cwd))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(list))
}

/// Answers a secret card (T3 `SecretRequestAnswerInput`, or Fondation's `{ value, declined }`).
/// An agent's `request_secret` call gets the answer through `secret_requests`; a provider-originated
/// request keeps the value in RAM and the dispatched `RespondSecret` only carries a
/// `memory:<request_id>` marker. Failures return `{ reason, message }` with T3's reason codes.
async fn api_respond_secret(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((thread_id, request_id)): AxumPath<(String, String)>,
    Json(req): Json<secret_requests::SecretAnswerBody>,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    let fail = |code: StatusCode, reason: &str| {
        (
            code,
            Json(json!({ "reason": reason, "message": secret_requests::failure_message(reason) })),
        )
    };
    let answer =
        secret_requests::parse_answer(req).map_err(|r| fail(StatusCode::BAD_REQUEST, r))?;
    match secret_requests::answer(&thread_id, &request_id, answer) {
        Ok(secret_requests::Delivered::Waiter) => Ok(Json(json!({ "ok": true }))),
        Ok(secret_requests::Delivered::NoWaiter(answer)) => {
            let declined = matches!(answer, secret_requests::Answer::Declined);
            match answer {
                secret_requests::Answer::Secret(v) => {
                    rt.secret_vault.lock().insert(request_id.clone(), v);
                }
                secret_requests::Answer::Values(_) => {
                    return Err(fail(StatusCode::CONFLICT, "fields_mismatch"));
                }
                secret_requests::Answer::Declined => {}
            }
            let res = rt.dispatch(CommandEnvelope {
                idempotency_key: format!("secret_{request_id}"),
                command: OrchestrationCommand::RespondSecret {
                    thread_id,
                    request_id: request_id.clone(),
                    delivered_via: if declined {
                        "declined".into()
                    } else {
                        format!("memory:{request_id}")
                    },
                },
            });
            match res {
                Ok(r) => Ok(Json(serde_json::to_value(r).unwrap_or_default())),
                Err(_) => {
                    rt.secret_vault.lock().remove(&request_id);
                    Err(fail(StatusCode::NOT_FOUND, "not_found"))
                }
            }
        }
        Err(reason) => Err(fail(
            match reason {
                "not_found" => StatusCode::NOT_FOUND,
                "agent_stopped" => StatusCode::GONE,
                _ => StatusCode::CONFLICT,
            },
            reason,
        )),
    }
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
            .map(
                |(checkpoint_id, git_ref, added, removed, created_at_ms)| CheckpointSummaryDto {
                    checkpoint_id,
                    git_ref,
                    added,
                    removed,
                    created_at_ms,
                },
            )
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
        "available": rt.output_hub.contains(&command_id),
        "kept_since_ms": rt.output_hub.kept_since_ms(),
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

/// Recherche de fichiers par nom (panneau Files, "Search files").
async fn api_project_search_files(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Query(sq): Query<SearchQuery>,
) -> Result<Json<Vec<FileEntry>>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    let limit = sq.limit.unwrap_or(200).min(1000);
    tokio::task::spawn_blocking(move || git.search_files(&root, &sq.q, limit))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map(Json)
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))
}

#[derive(Deserialize)]
struct FirstFilesQuery {
    limit: Option<usize>,
}

/// Go to file sans requête : les premiers fichiers du projet et leur total.
async fn api_project_first_files(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Query(q): Query<FirstFilesQuery>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let git = Arc::clone(&rt.git);
    let limit = q.limit.unwrap_or(100).min(1000);
    let (files, total) = tokio::task::spawn_blocking(move || git.first_files(&root, limit))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "files": files, "total": total })))
}

/// Type MIME d'aperçu d'après l'extension (images surtout).
fn preview_mime(path: &str) -> &'static str {
    let ext = path.rsplit('.').next().unwrap_or("").to_ascii_lowercase();
    match ext.as_str() {
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "heic" => "image/heic",
        "bmp" => "image/bmp",
        "tif" | "tiff" => "image/tiff",
        "ico" => "image/x-icon",
        "svg" => "image/svg+xml",
        "pdf" => "application/pdf",
        _ => "application/octet-stream",
    }
}

/// Octets bruts d'un fichier du projet (aperçu d'images), 32 MiB au plus.
async fn api_project_read_file_raw(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Query(q): Query<PathQuery>,
) -> Result<impl IntoResponse, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let rel = q
        .path
        .ok_or_else(|| (StatusCode::BAD_REQUEST, "missing path".into()))?;
    let mime = preview_mime(&rel);
    let git = Arc::clone(&rt.git);
    let bytes = tokio::task::spawn_blocking(move || git.read_file_bytes(&root, &rel, 32 << 20))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    Ok(([(header::CONTENT_TYPE, mime)], bytes))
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
    Ok(Json(
        json!({ "opened": root.display().to_string(), "editor": editor }),
    ))
}

// ── Git VCS & Worktrees ──

async fn api_git_status(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Query(scope): Query<git_scope::GitScope>,
) -> Result<Json<GitStatusInfo>, (StatusCode, String)> {
    let root = git_scope::root(&rt, &project_id, &scope)?;
    let root_str = root.display().to_string();
    let git = Arc::clone(&rt.git);
    // Hooks are read once (inside `full_status`); approval is then looked up for that digest.
    let mut status = tokio::task::spawn_blocking(move || git.full_status(&root, None))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    if let Some(h) = status.push_hooks.as_mut() {
        h.approved = rt
            .store
            .is_push_hook_approved(&root_str, &h.digest)
            .unwrap_or(false);
    }
    Ok(Json(status))
}

async fn api_git_refs(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Query(scope): Query<git_scope::GitScope>,
) -> Result<Json<Vec<GitBranchRef>>, (StatusCode, String)> {
    let root = git_scope::root(&rt, &project_id, &scope)?;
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
    Query(scope): Query<git_scope::GitScope>,
    Json(req): Json<BranchReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = git_scope::root(&rt, &project_id, &scope)?;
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
    Query(scope): Query<git_scope::GitScope>,
    Json(req): Json<BranchReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = git_scope::root(&rt, &project_id, &scope)?;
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
    Query(scope): Query<git_scope::GitScope>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = git_scope::root(&rt, &project_id, &scope)?;
    let git = Arc::clone(&rt.git);
    let out = tokio::task::spawn_blocking(move || git.pull_summary(&root))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    Ok(Json(json!({
        "output": out.output,
        "status": out.status,
        "ref_name": out.ref_name,
        "upstream_ref": out.upstream_ref,
    })))
}

#[derive(Deserialize)]
struct CommitReq {
    message: String,
}

async fn api_git_commit(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Query(scope): Query<git_scope::GitScope>,
    Json(req): Json<CommitReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = git_scope::root(&rt, &project_id, &scope)?;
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
    Query(scope): Query<git_scope::GitScope>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = git_scope::root(&rt, &project_id, &scope)?;
    let root_str = root.display().to_string();
    let hooks = rt.git.inspect_push_hooks(&root).ok().flatten();
    let approved = hooks.as_ref().and_then(|(d, _)| {
        if rt
            .store
            .is_push_hook_approved(&root_str, d)
            .unwrap_or(false)
        {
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
            serde_json::to_string(
                &json!({ "error": "hooks_need_approval", "digest": digest, "hooks": hooks }),
            )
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
    Query(scope): Query<git_scope::GitScope>,
    Json(req): Json<ApproveHooksReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = git_scope::root(&rt, &project_id, &scope)?;
    rt.store
        .approve_push_hook(&root.display().to_string(), &req.digest, now_ms())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "approved": true })))
}

async fn api_git_commits(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Query(scope): Query<git_scope::GitScope>,
) -> Result<Json<Vec<GitCommitInfo>>, (StatusCode, String)> {
    let root = git_scope::root(&rt, &project_id, &scope)?;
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
    Query(scope): Query<git_scope::GitScope>,
) -> Result<Json<Vec<WorktreeInfo>>, (StatusCode, String)> {
    let root = git_scope::root(&rt, &project_id, &scope)?;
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
    Query(scope): Query<git_scope::GitScope>,
    Query(q): Query<StateQuery>,
) -> Result<Json<Vec<PullRequestSummary>>, (StatusCode, String)> {
    let root = git_scope::root(&rt, &project_id, &scope)?;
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
    Query(scope): Query<git_scope::GitScope>,
    Json(req): Json<CreatePrReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = git_scope::root(&rt, &project_id, &scope)?;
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
    Query(scope): Query<git_scope::GitScope>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = git_scope::root(&rt, &project_id, &scope)?;
    let git = Arc::clone(&rt.git);
    let (detail, extras) = tokio::task::spawn_blocking(move || {
        let d = git.get_pull_request(&root, number);
        let x = git.pull_request_extras(&root, number).unwrap_or_default();
        (d, x)
    })
    .await
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let detail: PullRequestDetail = detail.map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    // `PullRequestDetail` stays as is; labels and reviewers ride along as extra keys.
    let mut v = serde_json::to_value(detail)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    if let Some(obj) = v.as_object_mut() {
        obj.insert("labels".into(), json!(extras.0));
        obj.insert("reviewers".into(), json!(extras.1));
    }
    Ok(Json(v))
}

#[derive(Deserialize)]
struct MergePrReq {
    method: Option<String>,
    /// Tête affichée (headRefOid) : obligatoire, sinon 409 (garde de fusion).
    #[serde(default)]
    expected_head_sha: Option<String>,
}

async fn api_merge_pr(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((project_id, number)): AxumPath<(String, u64)>,
    Json(req): Json<MergePrReq>,
) -> Result<Json<Value>, (StatusCode, String)> {
    // Refus immédiat (409) sans tête attendue, avant même de chercher le projet ou gh.
    fondation_git::forge::merge_expected_head(req.expected_head_sha.as_deref())
        .map_err(activity::forge_err)?;
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))?;
    let method = req.method.unwrap_or_else(|| "squash".into());
    let gh = activity::gh_program()?;
    let head = req.expected_head_sha;
    let merge_root = root.clone();
    let out = tokio::task::spawn_blocking(move || {
        fondation_git::forge::guarded_merge(
            &gh,
            &merge_root,
            number,
            &method,
            false,
            head.as_deref(),
        )
    })
    .await
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    .map_err(activity::forge_err)?;
    // T3 "Auto-settle merged threads": the threads linked to this pull request settle.
    auto_settle::note_pull_request_terminal(&rt, &root, number, true, None);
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

/// Lifecycle of each open terminal (T3 `terminalMenu.ts` `getTerminalStatusLabel`): `starting`,
/// `running` (with `hasRunningSubprocess` while a job owns the PTY), `exited` or `error`.
/// A connection without `terminal:read` nor `terminal:operate` gets 403 (T3 "Terminal access unavailable").
async fn api_terminal_statuses(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<Value>, (StatusCode, String)> {
    use fondation_protocol::AuthScope;
    if !connection_scopes::has(AuthScope::TerminalRead)
        && !connection_scopes::has(AuthScope::TerminalOperate)
    {
        return Err((
            StatusCode::FORBIDDEN,
            "This connection does not have permission to view terminals.".into(),
        ));
    }
    let rows: Vec<Value> = rt
        .pty
        .statuses()
        .into_iter()
        .map(|s| {
            json!({
                "terminalId": s.terminal_id,
                "status": s.status,
                "hasRunningSubprocess": s.has_running_subprocess,
                "exitCode": s.exit_code,
            })
        })
        .collect();
    Ok(Json(json!({ "terminals": rows })))
}

/// 400 for a terminal size past `fondation_pty::MAX_COLS` x `MAX_ROWS` (the PTY layer clamps
/// too, for the WebSocket paths).
fn terminal_size_ok(cols: u16, rows: u16) -> Result<(), (StatusCode, String)> {
    if fondation_pty::size_in_bounds(cols, rows) {
        return Ok(());
    }
    tracing::warn!(cols, rows, "terminal_size_refused");
    Err((
        StatusCode::BAD_REQUEST,
        format!(
            "Terminal size must be at most {} columns and {} rows.",
            fondation_pty::MAX_COLS,
            fondation_pty::MAX_ROWS
        ),
    ))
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
    let (cols, rows) = (req.cols.unwrap_or(100), req.rows.unwrap_or(28));
    terminal_size_ok(cols, rows)?;
    rt.pty
        .open(req.terminal_id.clone(), &cwd, cols, rows)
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
    terminal_size_ok(req.cols, req.rows)?;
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
    let list = rt.providers.list_statuses().await;
    Json(decorate_providers(&rt, list))
}

/// What every provider list carries beyond the registry statuses: custom models saved in
/// Settings > Providers (KV `provider-models.<id>`) and the user's order (KV `provider-order`).
pub(crate) fn decorate_providers(
    rt: &FondationRuntime,
    mut list: Vec<ProviderInstanceStatus>,
) -> Vec<ProviderInstanceStatus> {
    for p in &mut list {
        let key = fondation_providers::custom_models::custom_models_key(&p.instance_id);
        let custom: Vec<String> = rt
            .store
            .get_kv(&key)
            .ok()
            .flatten()
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default();
        if !custom.is_empty() {
            p.models = fondation_providers::custom_models::with_custom_models(
                std::mem::take(&mut p.models),
                &custom,
            );
        }
    }
    provider_order::apply(&rt.store, &mut list);
    list
}

async fn api_upsert_provider(
    State(rt): State<Arc<FondationRuntime>>,
    Json(cfg): Json<ProviderInstanceConfig>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let cfg = provider_accounts::sanitize_config(cfg).map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    let is_new = rt
        .store
        .list_provider_configs()
        .map(|l| !l.iter().any(|c| c.instance_id == cfg.instance_id))
        .unwrap_or(false);
    if is_new {
        // A provider just added goes to the top of the list (and of the model picker).
        let mut shown = rt.providers.list_statuses().await;
        provider_order::apply(&rt.store, &mut shown);
        let current: Vec<String> = shown.into_iter().map(|p| p.instance_id).collect();
        provider_order::put_first(&rt.store, &cfg.instance_id, &current, now_ms());
    }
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

#[derive(Deserialize, Default)]
struct ImportT3Body {
    #[serde(default)]
    dry_run: bool,
}

/// Import of the host's T3 Code settings (`~/.t3/userdata`): dry run (plan) or apply.
async fn api_import_t3_settings(
    State(rt): State<Arc<FondationRuntime>>,
    body: Option<Json<ImportT3Body>>,
) -> Result<Json<t3_import::Plan>, (StatusCode, String)> {
    let dry_run = body.map(|b| b.0.dry_run).unwrap_or(true);
    // Applying writes the KV and the provider instances: the API token, like the guarded writes.
    if !dry_run && let Some(reason) = bots_glue::import_write_refused(&rt) {
        return Err((StatusCode::UNAUTHORIZED, reason.into()));
    }
    let rt2 = rt.clone();
    let plan = tokio::task::spawn_blocking(move || {
        let now = now_ms();
        let plan = t3_import::build_plan(&rt2.store, &t3_import::default_t3_dir(), now);
        if dry_run {
            Ok(plan)
        } else {
            t3_import::apply(&rt2.store, plan, now)
        }
    })
    .await
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
    if !dry_run {
        // Reconciled instances take effect without a restart, as with `/api/providers`.
        for e in plan.entries.iter().filter(|e| {
            e.target == t3_import::Target::Provider && e.status == t3_import::Status::Apply
        }) {
            if let Ok(cfg) = serde_json::from_value::<ProviderInstanceConfig>(e.value.clone()) {
                if cfg.enabled {
                    rt.providers.register_from_config(&cfg)
                } else {
                    rt.providers.remove(&cfg.instance_id)
                }
            }
        }
    }
    Ok(Json(plan))
}

async fn api_import_t3_settings_undo(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<Value>, (StatusCode, String)> {
    if let Some(reason) = bots_glue::import_write_refused(&rt) {
        return Err((StatusCode::UNAUTHORIZED, reason.into()));
    }
    let restored =
        t3_import::undo(&rt.store, now_ms()).map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
    for cfg in rt.store.list_provider_configs().unwrap_or_default() {
        if restored
            .iter()
            .any(|r| r == &format!("provider:{}", cfg.instance_id))
        {
            if cfg.enabled {
                rt.providers.register_from_config(&cfg)
            } else {
                rt.providers.remove(&cfg.instance_id)
            }
        }
    }
    Ok(Json(json!({ "restored": restored })))
}

async fn api_acp_registry() -> Json<Vec<ProviderInstanceConfig>> {
    Json(default_acp_registry())
}

async fn api_list_provider_configs(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<Vec<ProviderInstanceConfig>>, (StatusCode, String)> {
    rt.store
        .list_provider_configs()
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

/// Keys accepted by `/api/kv/{key}`: short, ASCII, no separators that could collide
/// with the reserved `server` settings row.
fn valid_kv_key(key: &str) -> bool {
    !key.is_empty()
        && key.len() <= 64
        && key != "server"
        && key
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-' || c == '.')
}

async fn api_get_kv(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(key): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    if !valid_kv_key(&key) {
        return Err((StatusCode::BAD_REQUEST, "invalid key".into()));
    }
    if let Some(reason) = bots_glue::kv_read_refusal(&rt, &key) {
        return Err((StatusCode::UNAUTHORIZED, reason.into()));
    }
    let stored = rt.store.get_kv(&key);
    // Managed policy: a locked setting reads the policy's value, an unset one its default.
    if let Ok(v) = &stored
        && let Some(managed) = managed_policy::setting_override(&key, v.as_ref())
    {
        return Ok(Json(managed));
    }
    match stored {
        Ok(Some(v)) => Ok(Json(v)),
        Ok(None) => Err((StatusCode::NOT_FOUND, format!("no value for {key}"))),
        Err(e) => Err((StatusCode::INTERNAL_SERVER_ERROR, e.to_string())),
    }
}

async fn api_put_kv(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(key): AxumPath<String>,
    Json(value): Json<Value>,
) -> Result<Json<Value>, (StatusCode, String)> {
    if !valid_kv_key(&key) {
        return Err((StatusCode::BAD_REQUEST, "invalid key".into()));
    }
    if let Some(reason) = self_update::locked_setting_reason(&key) {
        return Err((StatusCode::FORBIDDEN, reason));
    }
    if let Some(reason) = bots_glue::kv_write_refused(&key) {
        return Err((StatusCode::FORBIDDEN, reason));
    }
    if let Some(reason) = bots_glue::kv_token_refusal(&rt, &key) {
        return Err((StatusCode::UNAUTHORIZED, reason.into()));
    }
    rt.store
        .put_kv(&key, &value, now_ms())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(value))
}

async fn api_delete_kv(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(key): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    if !valid_kv_key(&key) {
        return Err((StatusCode::BAD_REQUEST, "invalid key".into()));
    }
    if let Some(reason) = bots_glue::kv_write_refused(&key) {
        return Err((StatusCode::FORBIDDEN, reason));
    }
    if let Some(reason) = bots_glue::kv_token_refusal(&rt, &key) {
        return Err((StatusCode::UNAUTHORIZED, reason.into()));
    }
    rt.store
        .delete_kv(&key)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "deleted": key })))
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
        .map(|v| Json(v.iter().map(McpServerConfig::redacted).collect()))
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

async fn api_upsert_mcp_server(
    State(rt): State<Arc<FondationRuntime>>,
    Json(mut cfg): Json<McpServerConfig>,
) -> Result<Json<Value>, (StatusCode, String)> {
    if let Some(stored) = rt
        .store
        .list_mcp_servers()
        .unwrap_or_default()
        .into_iter()
        .find(|s| s.name == cfg.name)
    {
        cfg.keep_secrets_from(&stored);
    }
    rt.store
        .upsert_mcp_server(&cfg, now_ms())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "saved": cfg.name })))
}

async fn api_delete_mcp_server(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(name): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    mcp_oauth::shared(rt.store.data_dir())
        .sign_out(&name)
        .await
        .ok();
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
    // T3 refuses interval schedules under one minute (no "Every 0 days" task).
    schedule_options::validate_interval(
        &rt.store,
        &task.id,
        task.cron_expr.as_deref(),
        task.interval_secs,
    )
    .map_err(|e| (StatusCode::BAD_REQUEST, e))?;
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
    webhook_deliveries::forget(&rt.store, &id);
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
    let mime = q.mime.unwrap_or_else(|| "application/octet-stream".into());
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
    // Content addressed: the bytes behind a hash never change.
    Ok((
        [
            (header::CONTENT_TYPE, "application/octet-stream"),
            (
                header::CACHE_CONTROL,
                "private, max-age=31536000, immutable",
            ),
        ],
        bytes,
    ))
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

async fn api_shutdown_device(
    AxumPath(device_id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    tokio::task::spawn_blocking(move || devices::shutdown_device(&device_id))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    Ok(Json(json!({ "shutdown": true })))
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

/// Daemon browser tabs. Long polled (`?wait=` + `If-None-Match`, see [`long_poll`]): the Mac
/// app watches it to open the Browser panel when an agent opens a page.
async fn api_list_preview(
    State(rt): State<Arc<FondationRuntime>>,
    headers: axum::http::HeaderMap,
    Query(wait): Query<long_poll::WaitQuery>,
) -> axum::response::Response {
    long_poll::respond(&headers, &wait, || rt.preview_tabs.lock().clone()).await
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
    // A server browser tab closes with its listing.
    preview_browser::close_tab(&rt, &tab_id).await;
    rt.preview_tabs.lock().retain(|t| t.tab_id != tab_id);
    Json(json!({ "closed": true }))
}

// ── Real-Time WebSockets: `/ws` (Binary rmp+zstd) & `/ws-json` (UTF-8 JSON) ──

async fn ws_binary_upgrade(
    ws: WebSocketUpgrade,
    State(rt): State<Arc<FondationRuntime>>,
    Query(q): Query<HashMap<String, String>>,
) -> impl IntoResponse {
    let deltas = stream_deltas::wants_deltas(&q);
    ws.on_upgrade(keep_auth(move |s| handle_ws(s, rt, false, deltas)))
}

async fn ws_json_upgrade(
    ws: WebSocketUpgrade,
    State(rt): State<Arc<FondationRuntime>>,
    Query(q): Query<HashMap<String, String>>,
) -> impl IntoResponse {
    let deltas = stream_deltas::wants_deltas(&q);
    ws.on_upgrade(keep_auth(move |s| handle_ws(s, rt, true, deltas)))
}

/// Next item of a broadcast subscription. A receiver that fell behind gets `Err(missed)` and
/// carries on from the oldest item still buffered, instead of ending: before this, a lagging
/// `/ws` subscriber kept its socket open but never received another event. `None` once every
/// sender is gone.
pub(crate) async fn recv_or_lag<T: Clone>(
    rx: &mut broadcast::Receiver<T>,
) -> Option<Result<T, u64>> {
    match rx.recv().await {
        Ok(v) => Some(Ok(v)),
        Err(broadcast::error::RecvError::Lagged(missed)) => Some(Err(missed)),
        Err(broadcast::error::RecvError::Closed) => None,
    }
}

/// `stream_deltas`: the client asked for `StreamAppend` frames (see `stream_deltas`).
async fn handle_ws(
    socket: WebSocket,
    rt: Arc<FondationRuntime>,
    json_mode: bool,
    stream_deltas: bool,
) {
    let (mut ws_tx, mut ws_rx) = socket.split();
    // Bounded, and a producer never waits on it: a client that stops reading sheds terminal and
    // command output frames, then is cut and resyncs on reconnect (see `ws_outbound`).
    let out_tx = ws_outbound::WsOut::new(json_mode);
    let out_rx = out_tx.clone();
    // Pongs go out at once: with a split socket the automatic pong only leaves with the next
    // outgoing frame, so a client probing a quiet event stream (phone back from the
    // background, Fondation Connect) would wrongly see it as dead.
    let (pong_tx, mut pong_rx) = mpsc::channel::<axum::body::Bytes>(8);

    let mut writer = tokio::spawn(async move {
        let mut ping = tokio::time::interval_at(
            tokio::time::Instant::now() + ws_outbound::WS_PING_EVERY,
            ws_outbound::WS_PING_EVERY,
        );
        loop {
            let msg = tokio::select! {
                f = out_rx.queue().pop() => match f { Some(f) => f, None => break },
                // Lets `next_client_message` tell a silent client from a dead one.
                _ = ping.tick() => Message::Ping(Bytes::new()),
                p = pong_rx.recv() => {
                    if let Some(p) = p
                        && ws_tx.send(Message::Pong(p)).await.is_err()
                    {
                        break;
                    }
                    continue;
                }
            };
            if ws_tx.send(msg).await.is_err() {
                break;
            }
        }
        // Cut by the daemon (overflow, idle): say why, without waiting on a stalled socket.
        if let Some(cut) = out_rx.queue().cut() {
            let _ = tokio::time::timeout(
                ws_outbound::WS_CLOSE_GRACE,
                ws_tx.send(ws_outbound::close_message(cut)),
            )
            .await;
        }
        // A dead socket ends the reader loop too.
        out_rx.queue().close(None);
    });

    // Live DomainEvent push
    let mut ev_rx = rt.events_tx.subscribe();
    let out_ev = out_tx.clone();
    let rt_ev = Arc::clone(&rt);
    // Text of the streaming replies as this connection last sent it (only when asked for).
    let deltas =
        stream_deltas.then(|| Arc::new(Mutex::new(stream_deltas::StreamDeltas::default())));
    let deltas_ev = deltas.clone();
    let ev_task = tokio::spawn(async move {
        while let Some(next) = recv_or_lag(&mut ev_rx).await {
            let payload = match next {
                Ok((seq, event)) => match &deltas_ev {
                    Some(d) => d.lock().frame(seq, event),
                    None => FramePayload::EventDelta { seq, event },
                },
                // Events were skipped: a fresh shell makes the client reload what it shows
                // instead of silently missing them.
                Err(missed) => {
                    warn!(missed, "ws_events_lagged");
                    if let Some(d) = &deltas_ev {
                        d.lock().reset();
                    }
                    match rt_ev.store.get_shell_snapshot(rt_ev.descriptor()) {
                        Ok(snapshot) => FramePayload::Shell { snapshot },
                        // C2: never drop the missed events silently. Closing makes the client
                        // reconnect and load a fresh shell.
                        Err(e) => {
                            warn!(missed, error = %e, "ws_lag_resync_failed_closing");
                            out_ev.queue().close(Some(ws_outbound::CUT_RESYNC));
                            break;
                        }
                    }
                }
            };
            let frame = WireFrame {
                protocol_version: PROTOCOL_VERSION,
                request_id: None,
                payload,
            };
            if out_ev.send(frame).is_err() {
                break;
            }
        }
    });

    // Live PTY DirtyRow push
    let mut pty_rx = rt.pty.subscribe();
    let out_pty = out_tx.clone();
    let pty_task = tokio::spawn(async move {
        while let Some(next) = recv_or_lag(&mut pty_rx).await {
            // A skipped diff only leaves rows stale until the next one: keep streaming.
            let Ok(upd) = next else { continue };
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
        while let Some(next) = recv_or_lag(&mut cmd_rx).await {
            let Ok((command_id, seq, data)) = next else {
                continue;
            };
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
    if json_mode && let Ok(snapshot) = rt.store.get_shell_snapshot(rt.descriptor()) {
        let _ = out_tx.send(WireFrame {
            protocol_version: PROTOCOL_VERSION,
            request_id: None,
            payload: FramePayload::Shell { snapshot },
        });
    }

    let mut last_rx = tokio::time::Instant::now();
    while let Some(msg) = ws_outbound::next_client_message(
        &mut ws_rx,
        &out_tx,
        &mut last_rx,
        ws_outbound::WS_IDLE_TIMEOUT,
    )
    .await
    {
        let decoded = match msg {
            Message::Binary(bin) => WireFrame::decode(&bin).map_err(|e| e.to_string()),
            Message::Text(txt) => {
                serde_json::from_str::<WireFrame>(&txt).map_err(|e| e.to_string())
            }
            Message::Close(_) => break,
            Message::Ping(p) => {
                let _ = pong_tx.try_send(p);
                continue;
            }
            _ => continue,
        };
        match decoded {
            Ok(frame) => {
                let req_id = frame.request_id;
                match connection_scopes::gate_frame(frame.payload) {
                    FramePayload::TerminalOpen {
                        terminal_id,
                        cwd,
                        cols,
                        rows,
                    } => {
                        // Sizes past the bounds are clamped by the PTY layer.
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
                        // Clamped to `fondation_pty::MAX_COLS` x `MAX_ROWS` by the PTY layer.
                        let _ = rt.pty.resize(&terminal_id, cols, rows);
                    }
                    FramePayload::TerminalClose { terminal_id } => {
                        rt.pty.close(&terminal_id);
                    }
                    FramePayload::StreamResync { item_id } => {
                        if let Some(d) = &deltas {
                            d.lock().resync(&item_id);
                        }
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
                        let resp = crate::wire_frames::handle_single_frame(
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
    // The writer sends the close reason when the client was cut; a stalled socket is dropped.
    out_tx.queue().close(None);
    if tokio::time::timeout(ws_outbound::WS_CLOSE_GRACE * 2, &mut writer)
        .await
        .is_err()
    {
        writer.abort();
    }
}

/// First prune this long after the start, then every [`HISTORY_PRUNE_EVERY`].
const HISTORY_PRUNE_DELAY: Duration = Duration::from_secs(120);
const HISTORY_PRUNE_EVERY: Duration = Duration::from_secs(6 * 3600);

/// Event log, receipt and outbox retention (audit C4), on the blocking pool: each batch holds
/// the store for a moment only, so chats keep committing.
fn spawn_history_pruner(rt: Arc<FondationRuntime>) {
    tokio::spawn(async move {
        if rt
            .until_shutdown(tokio::time::sleep(HISTORY_PRUNE_DELAY))
            .await
            .is_none()
        {
            return;
        }
        let mut every = tokio::time::interval(HISTORY_PRUNE_EVERY);
        loop {
            if rt.until_shutdown(every.tick()).await.is_none() {
                break;
            }
            let store = Arc::clone(&rt.store);
            let started = Instant::now();
            match tokio::task::spawn_blocking(move || store.prune_history(now_ms())).await {
                Ok(Ok(r)) => info!(
                    events = r.events,
                    receipts = r.receipts,
                    outbox = r.outbox,
                    duration_ms = started.elapsed().as_millis() as u64,
                    "store_history_pruned"
                ),
                Ok(Err(e)) => warn!(error = %e, "store_history_prune_failed"),
                Err(e) => warn!(error = %e, "store_history_prune_panicked"),
            }
        }
    });
}

pub async fn serve_http(rt: Arc<FondationRuntime>, addr: SocketAddr) -> std::io::Result<()> {
    // The router installs the bots runtime: tasks aimed at a bot can run from the first tick.
    let app = build_router(Arc::clone(&rt));
    rt.spawn_background_scheduler();
    spawn_history_pruner(Arc::clone(&rt));
    schedule_options::spawn_time_scheduler(Arc::clone(&rt));
    cloud_relay::spawn(Arc::clone(&rt));
    mobile_push::spawn(Arc::clone(&rt));
    // PR watches set by agents (`watch_pull_request`) resume at boot, not at the next PR tool call.
    mcp_tools_prs::watch::ensure_poller(&rt);
    // TCP_NODELAY: small writes (a video frame's last segment, a touch, a pong) leave at once
    // instead of waiting for the previous segment's ACK.
    let listener = axum::serve::ListenerExt::tap_io(
        tokio::net::TcpListener::bind(addr).await?,
        |tcp: &mut tokio::net::TcpStream| {
            let _ = tcp.set_nodelay(true);
        },
    );
    info!("fondationd listening on http://{addr}");
    // Peer addresses let the managed policy tell this machine's clients from remote ones.
    let app = app.into_make_service_with_connect_info::<SocketAddr>();
    axum::serve(listener, app).await.map_err(|e| {
        error!("server error: {e}");
        e
    })
}

/// Passive Tailscale IP detection (100.64.0.0/10 CGNAT) via OS `getifaddrs`: ZERO subprocesses (fixes T3 #53901).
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

/// What `dispatch` does about the thread title once a command is committed
/// (`thread_titles.rs`): ask a model after the first message, or remember a manual rename.
enum TitleHook {
    None,
    FirstMessage(String, String),
    UserRenamed(String),
}

impl TitleHook {
    fn of(state: &fondation_orchestrator::OrchestratorState, envelope: &CommandEnvelope) -> Self {
        match &envelope.command {
            OrchestrationCommand::SendTurn {
                thread_id, text, ..
            }
            | OrchestrationCommand::QueueTurn {
                thread_id, text, ..
            } if !text.trim().is_empty()
                && state
                    .threads
                    .get(thread_id)
                    .is_some_and(|t| thread_titles::is_generic_title(&t.title)) =>
            {
                TitleHook::FirstMessage(thread_id.clone(), text.clone())
            }
            OrchestrationCommand::UpdateThread {
                thread_id,
                title: Some(_),
                ..
            } if !envelope
                .idempotency_key
                .starts_with(thread_titles::AUTO_KEY_PREFIX)
                && !envelope
                    .idempotency_key
                    .starts_with(thread_titles::REGEN_KEY_PREFIX) =>
            {
                TitleHook::UserRenamed(thread_id.clone())
            }
            _ => TitleHook::None,
        }
    }
}

/// Capability announcing one-time scheduled tasks (T3 `capabilities.oneTimeSchedules`).
pub const ONE_TIME_SCHEDULES_CAPABILITY: &str = "oneTimeSchedules";

/// Optional features announced in the environment descriptor (T3 `environment.capabilities`).
/// Test configuration only: `FONDATION_TEST_DROP_CAPABILITIES` (comma list) hides some of them, so a
/// client can show the states of an older environment without an old build.
pub fn environment_capabilities() -> Vec<String> {
    #[allow(unused_mut)]
    let mut caps: Vec<String> = vec![
        triage::TRIAGE_CAPABILITY.into(),
        ONE_TIME_SCHEDULES_CAPABILITY.into(),
    ];
    #[cfg(any(debug_assertions, feature = "test-faults"))]
    if let Ok(drop) = std::env::var("FONDATION_TEST_DROP_CAPABILITIES") {
        caps.retain(|c| !drop.split(',').any(|d| d.trim() == c));
    }
    caps
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_mcp::McpRuntimeBridge;
    use fondation_providers::ReplayAdapter;

    #[tokio::test]
    async fn lagging_ws_subscriber_resyncs_instead_of_going_silent() {
        let (tx, mut rx) = broadcast::channel::<u32>(2);
        for i in 0..5 {
            tx.send(i).unwrap();
        }
        // Three items were overwritten: the receiver is told, then keeps streaming.
        assert_eq!(recv_or_lag(&mut rx).await, Some(Err(3)));
        assert_eq!(recv_or_lag(&mut rx).await, Some(Ok(3)));
        assert_eq!(recv_or_lag(&mut rx).await, Some(Ok(4)));
        tx.send(5).unwrap();
        assert_eq!(recv_or_lag(&mut rx).await, Some(Ok(5)));
        drop(tx);
        assert_eq!(recv_or_lag(&mut rx).await, None);
    }

    #[test]
    fn command_output_hub_tells_lost_output_from_silence() {
        let hub = CommandOutputHub::new();
        assert!(!hub.contains("cmd_1"));
        hub.push("cmd_1", b"hello");
        assert!(hub.contains("cmd_1"));
        assert!(hub.kept_since_ms() > 0 && hub.kept_since_ms() <= now_ms());
    }

    #[tokio::test]
    async fn terminal_statuses_route_lists_open_shells() {
        use tower::ServiceExt;
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let rt = FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0);
        rt.pty
            .open("term_status_route".into(), ".", 40, 10)
            .unwrap();
        let req = axum::http::Request::builder()
            .uri("/api/terminals/status")
            .body(axum::body::Body::empty())
            .unwrap();
        let resp = build_router(Arc::clone(&rt)).oneshot(req).await.unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let b = axum::body::to_bytes(resp.into_body(), 1 << 16)
            .await
            .unwrap();
        let v: Value = serde_json::from_slice(&b).unwrap();
        let row = &v["terminals"][0];
        assert_eq!(row["terminalId"], "term_status_route");
        assert!(matches!(
            row["status"].as_str(),
            Some("starting" | "running")
        ));
        assert_eq!(row["hasRunningSubprocess"], false);
        rt.pty.close("term_status_route");
    }

    #[tokio::test]
    async fn terminal_routes_refuse_oversized_terminals() {
        use tower::ServiceExt;
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let rt = FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0);
        let post = |uri: &str, body: Value| {
            axum::http::Request::builder()
                .method("POST")
                .uri(uri)
                .header("content-type", "application/json")
                .body(axum::body::Body::from(body.to_string()))
                .unwrap()
        };
        let app = build_router(Arc::clone(&rt));
        let open = json!({ "terminal_id": "term_big", "cols": 65535, "rows": 65535 });
        let resp = app
            .clone()
            .oneshot(post("/api/terminals", open))
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
        assert!(rt.pty.snapshot("term_big").is_err(), "no terminal opened");
        rt.pty.open("term_resize".into(), ".", 40, 10).unwrap();
        let big = json!({ "cols": 2000, "rows": 24 });
        let resp = app
            .clone()
            .oneshot(post("/api/terminals/term_resize/resize", big))
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
        let snap = rt.pty.snapshot("term_resize").unwrap();
        assert_eq!((snap.cols, snap.rows), (40, 10));
        let ok = json!({ "cols": 120, "rows": 40 });
        let resp = app
            .oneshot(post("/api/terminals/term_resize/resize", ok))
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let snap = rt.pty.snapshot("term_resize").unwrap();
        assert_eq!((snap.cols, snap.rows), (120, 40));
        rt.pty.close("term_resize");
    }

    #[tokio::test]
    async fn legacy_merge_route_refuses_without_expected_head() {
        use tower::ServiceExt;
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let rt = FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0);
        for body in [
            r#"{"method":"squash"}"#,
            r#"{"method":"squash","expected_head_sha":"not-a-sha"}"#,
        ] {
            let req = axum::http::Request::builder()
                .method("POST")
                .uri("/api/projects/prj_x/prs/7/merge")
                .header("content-type", "application/json")
                .body(axum::body::Body::from(body))
                .unwrap();
            let resp = build_router(Arc::clone(&rt)).oneshot(req).await.unwrap();
            assert_eq!(resp.status(), StatusCode::CONFLICT);
            let b = axum::body::to_bytes(resp.into_body(), 1 << 16)
                .await
                .unwrap();
            assert_eq!(
                String::from_utf8_lossy(&b),
                fondation_git::forge::MERGE_HEAD_CHANGED
            );
        }
    }

    #[tokio::test]
    async fn mcp_bridge_and_binary_frames_see_the_same_shell() {
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(dir.path()).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let reg = Arc::new(ProviderRegistry::default());
        reg.register(Arc::new(ReplayAdapter::new("replay")));
        let rt = FondationRuntime::new(id, store, assets, reg, 0);

        // Exercise MCP bridge directly
        let bridge = RuntimeMcpBridge {
            rt: Arc::clone(&rt),
        };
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
                json!({ "project_id": pid, "title": "Frame check", "prompt": "Hello /todo" }),
            )
            .await
            .unwrap();
        assert!(launched["thread_id"].as_str().unwrap().starts_with("thr_"));

        let resp = crate::wire_frames::handle_single_frame(
            &rt,
            WireFrame {
                protocol_version: PROTOCOL_VERSION,
                request_id: Some(7),
                payload: FramePayload::GetShell,
            },
        )
        .await;
        assert_eq!(resp.request_id, Some(7));
        match resp.payload {
            FramePayload::Shell { snapshot } => {
                assert_eq!(snapshot.projects.len(), 1);
                assert_eq!(snapshot.active_threads.len(), 1);
            }
            other => panic!("unexpected frame: {other:?}"),
        }
    }
}
