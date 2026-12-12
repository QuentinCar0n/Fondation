use serde::{Deserialize, Serialize};
use thiserror::Error;

pub const PROTOCOL_VERSION: u16 = 2;
const ZSTD_THRESHOLD_BYTES: usize = 512;
const FLAG_ZSTD: u8 = 0x01;

#[derive(Debug, Error)]
pub enum WireError {
    #[error("empty wire frame")]
    EmptyFrame,
    #[error("unsupported wire flags: {0:#x}")]
    UnsupportedFlags(u8),
    #[error("msgpack encode error: {0}")]
    Encode(#[from] rmp_serde::encode::Error),
    #[error("msgpack decode error: {0}")]
    Decode(#[from] rmp_serde::decode::Error),
    #[error("zstd compression error: {0}")]
    Zstd(#[from] std::io::Error),
}

// ── 18 Granular Authorization Scopes (1-to-1 with T3 Code) ──

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum AuthScope {
    OrchestrationRead,
    OrchestrationOperate,
    SettingsWrite,
    ProvidersManage,
    EnvironmentMaintain,
    PreviewOperate,
    DiagnosticsRead,
    TerminalRead,
    TerminalOperate,
    SourceControlWrite,
    FilesystemRead,
    FilesystemWrite,
    ReviewWrite,
    AccessRead,
    AccessWrite,
    RelayRead,
    RelayWrite,
    RelayConfigure,
}

impl AuthScope {
    pub const ALL: &'static [AuthScope] = &[
        Self::OrchestrationRead,
        Self::OrchestrationOperate,
        Self::SettingsWrite,
        Self::ProvidersManage,
        Self::EnvironmentMaintain,
        Self::PreviewOperate,
        Self::DiagnosticsRead,
        Self::TerminalRead,
        Self::TerminalOperate,
        Self::SourceControlWrite,
        Self::FilesystemRead,
        Self::FilesystemWrite,
        Self::ReviewWrite,
        Self::AccessRead,
        Self::AccessWrite,
        Self::RelayRead,
        Self::RelayWrite,
        Self::RelayConfigure,
    ];

    pub fn as_str(&self) -> &'static str {
        match self {
            Self::OrchestrationRead => "orchestration:read",
            Self::OrchestrationOperate => "orchestration:operate",
            Self::SettingsWrite => "settings:write",
            Self::ProvidersManage => "providers:manage",
            Self::EnvironmentMaintain => "environment:maintain",
            Self::PreviewOperate => "preview:operate",
            Self::DiagnosticsRead => "diagnostics:read",
            Self::TerminalRead => "terminal:read",
            Self::TerminalOperate => "terminal:operate",
            Self::SourceControlWrite => "source-control:write",
            Self::FilesystemRead => "filesystem:read",
            Self::FilesystemWrite => "filesystem:write",
            Self::ReviewWrite => "review:write",
            Self::AccessRead => "access:read",
            Self::AccessWrite => "access:write",
            Self::RelayRead => "relay:read",
            Self::RelayWrite => "relay:write",
            Self::RelayConfigure => "relay:configure",
        }
    }
}

// ── Permissions & Interaction Modes ──

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum RuntimeMode {
    Supervised,
    AutoAcceptEdits,
    #[default]
    Auto,
    FullAccess,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum InteractionMode {
    #[default]
    Default,
    Plan,
}

// ── 12 Provider Capability Families ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct ProviderCapabilities {
    pub can_resume_session: bool,
    pub can_fork_natively: bool,
    pub can_steer_mid_turn: bool,
    pub can_stream_reasoning: bool,
    pub can_inject_mcp: bool,
    pub supported_runtime_modes: Vec<RuntimeMode>,
    pub has_native_plan_mode: bool,
    pub supports_subagents: bool,
    pub supports_background_compaction: bool,
    pub can_rollback_conversation: bool,
    pub reports_usage_limits: bool,
    pub provider_enforced_policy: bool,
}

impl ProviderCapabilities {
    pub fn clamp_runtime_mode(
        &self,
        requested: RuntimeMode,
        max_ceiling: Option<RuntimeMode>,
    ) -> RuntimeMode {
        let capped = match max_ceiling {
            Some(max) if requested > max => max,
            _ => requested,
        };
        if self.supported_runtime_modes.contains(&capped) {
            capped
        } else {
            RuntimeMode::Supervised
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelDescriptor {
    pub id: String,
    pub label: String,
    pub context_window: u32,
    pub supports_reasoning: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderInstanceConfig {
    pub instance_id: String,
    pub label: String,
    pub driver_kind: String, // "claude" | "codex" | "acp" | "replay"
    pub binary_path: Option<String>,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub default_model: Option<String>,
    #[serde(default)]
    pub enabled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderInstanceStatus {
    pub instance_id: String,
    pub label: String,
    pub driver_kind: String,
    pub available: bool,
    pub version: Option<String>,
    pub default_model: Option<String>,
    pub models: Vec<ModelDescriptor>,
    pub capabilities: ProviderCapabilities,
}

// ── Settings & Policies ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ServerSettings {
    #[serde(default = "default_true")]
    pub keep_awake_while_working: bool,
    #[serde(default = "default_true")]
    pub stream_reasoning: bool,
    #[serde(default = "default_true")]
    pub auto_capture_checkpoints: bool,
    #[serde(default)]
    pub require_device_approval: bool,
    #[serde(default = "default_worktree_days")]
    pub worktree_cleanup_after_days: u32,
    #[serde(default = "default_editor")]
    pub preferred_editor: String,
    #[serde(default)]
    pub max_runtime_mode_ceiling: Option<RuntimeMode>,
    #[serde(default = "default_theme")]
    pub theme: String, // "system" | "dark" | "light"
    #[serde(default = "default_true")]
    pub translucent_sidebar: bool,
    #[serde(default = "default_provider")]
    pub default_provider_instance_id: String,
    #[serde(default)]
    pub default_runtime_mode: RuntimeMode,
    #[serde(default)]
    pub enable_quic_transport: bool,
    #[serde(default = "default_quic_port")]
    pub quic_port: u16,
}

fn default_true() -> bool {
    true
}
fn default_worktree_days() -> u32 {
    14
}
fn default_editor() -> String {
    "cursor".into()
}
fn default_theme() -> String {
    "system".into()
}
fn default_provider() -> String {
    "claude-default".into()
}
fn default_quic_port() -> u16 {
    7434
}

impl Default for ServerSettings {
    fn default() -> Self {
        Self {
            keep_awake_while_working: true,
            stream_reasoning: true,
            auto_capture_checkpoints: true,
            require_device_approval: false,
            worktree_cleanup_after_days: 14,
            preferred_editor: "cursor".into(),
            max_runtime_mode_ceiling: None,
            theme: "system".into(),
            translucent_sidebar: true,
            default_provider_instance_id: "claude-default".into(),
            default_runtime_mode: RuntimeMode::Auto,
            enable_quic_transport: true,
            quic_port: 7434,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct McpServerConfig {
    pub name: String,
    pub transport: String, // "stdio" | "http"
    pub command_or_url: String,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub env: std::collections::BTreeMap<String, String>,
    #[serde(default = "default_true")]
    pub enabled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScheduledTask {
    pub id: String,
    pub project_id: String,
    pub title: String,
    pub prompt: String,
    pub provider_instance_id: String,
    pub runtime_mode: RuntimeMode,
    /// Interval in seconds (e.g. 300 = every 5 min) or 0 for manual/webhook-only.
    pub interval_secs: u64,
    pub cron_expr: Option<String>,
    pub enabled: bool,
    pub webhook_token: String,
    pub last_run_at_ms: Option<i64>,
    pub last_thread_id: Option<String>,
    pub run_count: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkflowDefinition {
    pub id: String,
    pub name: String,
    pub description: String,
    pub steps: Vec<WorkflowStepDef>,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkflowStepDef {
    pub id: String,
    pub title: String,
    pub prompt: String,
    pub provider_instance_id: Option<String>,
    pub parallel: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PeerLink {
    pub environment_id: String,
    pub name: String,
    pub endpoint: String,
    pub host_pubkey_b64: String,
    pub status: String, // "connected" | "paired" | "offline"
    pub linked_at_ms: i64,
}

// ── Domain Entities ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EnvironmentDescriptor {
    pub environment_id: String,
    pub name: String,
    pub hostname: String,
    pub os: String,
    pub arch: String,
    pub always_on: bool,
    pub protocol_version: u16,
    pub daemon_version: String,
    pub idle_rss_kb: u64,
    pub routes: Vec<String>,
    #[serde(default)]
    pub tailscale_ip: Option<String>,
    #[serde(default)]
    pub quic_port: Option<u16>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Project {
    pub id: String,
    pub name: String,
    pub monogram: String,
    pub root_path: String,
    pub default_branch: Option<String>,
    pub default_runtime_mode: RuntimeMode,
    pub default_provider_instance_id: String,
    pub default_model_id: Option<String>,
    #[serde(default)]
    pub setup_script: Option<String>,
    #[serde(default)]
    pub auto_pull: bool,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ThreadSummary {
    pub id: String,
    pub project_id: String,
    pub parent_thread_id: Option<String>,
    pub link_origin: Option<String>,
    pub title: String,
    pub branch: Option<String>,
    pub worktree_path: Option<String>,
    pub provider_instance_id: String,
    pub model_id: Option<String>,
    #[serde(default)]
    pub provider_session_id: Option<String>,
    pub runtime_mode: RuntimeMode,
    pub interaction_mode: InteractionMode,
    pub run_state: RunState,
    pub settled_at_ms: Option<i64>,
    pub snoozed_until_ms: Option<i64>,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default)]
    pub group_name: Option<String>,
    #[serde(default)]
    pub is_side_chat: bool,
    #[serde(default)]
    pub queued_turns: u32,
    pub last_seq: u64,
    pub pending_approvals: u32,
    pub diff_added: u32,
    pub diff_removed: u32,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QueuedTurn {
    pub run_id: String,
    pub text: String,
    pub attachments: Vec<AssetRef>,
    pub queued_at_ms: i64,
}

// ── Exhaustive RunState Machine ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum RunState {
    #[default]
    Idle,
    Starting {
        run_id: String,
        phase: String,
        turn_started: bool,
        cancel_requested: bool,
        started_at_ms: i64,
    },
    Running {
        run_id: String,
        started_at_ms: i64,
        pending_steers: Vec<SteerEntry>,
    },
    AwaitingInput {
        run_id: String,
        request_id: String,
        started_at_ms: i64,
        queued_steers: Vec<SteerEntry>,
    },
    Compacting {
        run_id: String,
        fork_session_id: String,
        started_at_ms: i64,
    },
    PausedUsageLimit {
        run_id: String,
        reset_at_ms: i64,
        auto_resume: bool,
        snoozed: bool,
        delivered_steers: Vec<String>,
    },
    AwaitingCheckpoint {
        run_id: String,
        started_at_ms: i64,
        provider_completed_at_ms: i64,
        queued_commands: Vec<String>,
    },
    Completed {
        run_id: String,
        duration_ms: u64,
    },
    Cancelled {
        run_id: String,
    },
    Failed {
        run_id: String,
        code: String,
        message: String,
        pre_turn_checkpoint_id: Option<String>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SteerEntry {
    pub steer_id: String,
    pub text: String,
    pub created_at_ms: i64,
    pub delivered_at_ms: Option<i64>,
}

// ── All 28 Timeline TurnItem Kinds (1-to-1 with T3 Code + HtmlVisual) ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnItem {
    pub id: String,
    pub thread_id: String,
    pub run_id: String,
    pub ordinal: u64,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    pub kind: TurnItemKind,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum TurnItemKind {
    UserMessage {
        text: String,
        attachments: Vec<AssetRef>,
        is_steer: bool,
    },
    AssistantMessage {
        text: String,
        streaming: bool,
    },
    Reasoning {
        text: String,
        duration_ms: Option<u64>,
        collapsed: bool,
    },
    ProposedPlan {
        title: String,
        markdown: String,
        approved: Option<bool>,
    },
    TodoList {
        items: Vec<TodoEntry>,
    },
    CommandExecution {
        command_id: String,
        command: String,
        cwd: Option<String>,
        exit_code: Option<i32>,
        duration_ms: Option<u64>,
    },
    FileChange {
        path: String,
        added: u32,
        removed: u32,
        status: String,
    },
    FileSearch {
        query: String,
        matches: u32,
    },
    WebSearch {
        query: String,
        results: u32,
    },
    DynamicTool {
        name: String,
        summary: String,
        status: String,
    },
    Subagent {
        subagent_id: String,
        role: String,
        child_thread_id: Option<String>,
        status: String,
    },
    ApprovalRequest {
        request_id: String,
        title: String,
        command: Option<String>,
        hook_digest: Option<String>,
        subagent_name: Option<String>,
        decision: Option<ApprovalDecision>,
    },
    UserInputRequest {
        request_id: String,
        prompt: String,
        options: Vec<String>,
        answer: Option<String>,
    },
    SecretRequest {
        request_id: String,
        label: String,
        delivery: String,
        answered: bool,
    },
    LinkRequest {
        request_id: String,
        hint: String,
        approved: Option<bool>,
    },
    HandoffRequest {
        request_id: String,
        target_env_id: String,
        status: String,
    },
    FeedbackRequest {
        request_id: String,
        prompt: String,
        response: Option<String>,
    },
    Checkpoint {
        checkpoint_id: String,
        git_ref: String,
        added: u32,
        removed: u32,
    },
    Compaction {
        tokens_before: u64,
        tokens_after: u64,
        background_fork: bool,
    },
    Handoff {
        from_provider: String,
        to_provider: String,
        summary: String,
    },
    Fork {
        source_thread_id: String,
        source_ordinal: u64,
    },
    ThreadCreated {
        initial_branch: Option<String>,
    },
    RunInterruptRequest {
        reason: String,
    },
    RunInterruptResult {
        settled: bool,
    },
    SystemNotice {
        level: String,
        message: String,
    },
    Notification {
        title: String,
        body: String,
    },
    Error {
        code: String,
        message: String,
    },
    HtmlVisual {
        title: String,
        html: String,
        height_px: u32,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TodoEntry {
    pub title: String,
    pub status: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ApprovalDecision {
    ApproveOnce,
    ApproveSession,
    Deny { feedback: Option<String> },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AssetRef {
    pub hash_blake3: String,
    pub filename: String,
    pub mime: String,
    pub size_bytes: u64,
}

// ── Orchestration Commands, Events & Outbox Effects ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CommandEnvelope {
    pub idempotency_key: String,
    pub command: OrchestrationCommand,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum OrchestrationCommand {
    CreateProject {
        project_id: String,
        name: String,
        root_path: String,
    },
    UpdateProject {
        project_id: String,
        name: Option<String>,
        default_branch: Option<String>,
        default_provider_instance_id: Option<String>,
        default_runtime_mode: Option<RuntimeMode>,
        setup_script: Option<String>,
        auto_pull: Option<bool>,
    },
    DeleteProject {
        project_id: String,
    },
    CreateThread {
        thread_id: String,
        project_id: String,
        title: String,
        provider_instance_id: String,
        model_id: Option<String>,
        runtime_mode: RuntimeMode,
        interaction_mode: InteractionMode,
        use_worktree: bool,
        base_branch: Option<String>,
        #[serde(default)]
        parent_thread_id: Option<String>,
        #[serde(default)]
        link_origin: Option<String>,
        #[serde(default)]
        is_side_chat: bool,
    },
    UpdateThread {
        thread_id: String,
        title: Option<String>,
        provider_instance_id: Option<String>,
        model_id: Option<String>,
        runtime_mode: Option<RuntimeMode>,
        interaction_mode: Option<InteractionMode>,
        pinned: Option<bool>,
        group_name: Option<String>,
    },
    DeleteThread {
        thread_id: String,
    },
    ForkThread {
        new_thread_id: String,
        source_thread_id: String,
        up_to_ordinal: Option<u64>,
        title: Option<String>,
    },
    SnoozeThread {
        thread_id: String,
        snoozed_until_ms: Option<i64>,
    },
    SendTurn {
        thread_id: String,
        run_id: String,
        text: String,
        attachments: Vec<AssetRef>,
        model_id: Option<String>,
        provider_instance_id: Option<String>,
        runtime_mode: Option<RuntimeMode>,
        interaction_mode: Option<InteractionMode>,
    },
    QueueTurn {
        thread_id: String,
        run_id: String,
        text: String,
        attachments: Vec<AssetRef>,
    },
    SteerRun {
        thread_id: String,
        steer_id: String,
        text: String,
        decline_pending_request: bool,
    },
    CancelRun {
        thread_id: String,
        reason: String,
    },
    RespondApproval {
        thread_id: String,
        request_id: String,
        decision: ApprovalDecision,
    },
    RespondUserInput {
        thread_id: String,
        request_id: String,
        answer: String,
    },
    RespondSecret {
        thread_id: String,
        request_id: String,
        /// Actual secret is delivered out-of-band / via temp file; never persisted in event log.
        delivered_via: String,
    },
    RespondFeedback {
        thread_id: String,
        request_id: String,
        response: String,
    },
    ApprovePlan {
        thread_id: String,
        item_id: String,
        approved: bool,
        feedback: Option<String>,
    },
    TriggerCompaction {
        thread_id: String,
        fork_session_id: String,
    },
    CompactionCompleted {
        thread_id: String,
        tokens_before: u64,
        tokens_after: u64,
        background_fork: bool,
    },
    SettleThread {
        thread_id: String,
        settled: bool,
    },
    RollbackCheckpoint {
        thread_id: String,
        checkpoint_id: String,
        provider_can_rollback: bool,
    },
    DelegateSubagent {
        parent_thread_id: String,
        child_thread_id: String,
        role: String,
        prompt: String,
        provider_instance_id: String,
        model_id: Option<String>,
        use_worktree: bool,
    },
    WorktreeBound {
        thread_id: String,
        branch: String,
        worktree_path: String,
    },
    ProviderSessionBound {
        thread_id: String,
        session_id: String,
    },
    // Internal feedback commands from EffectWorker:
    ProviderTurnStarted {
        thread_id: String,
        run_id: String,
    },
    ProviderSteerDelivered {
        thread_id: String,
        steer_id: String,
    },
    ProviderItemUpserted {
        item: TurnItem,
    },
    ProviderRequestOpened {
        thread_id: String,
        run_id: String,
        item: TurnItem,
    },
    ProviderTurnCompleted {
        thread_id: String,
        run_id: String,
    },
    ProviderUsageLimited {
        thread_id: String,
        run_id: String,
        reset_at_ms: i64,
        auto_resume: bool,
    },
    ProviderTurnFailed {
        thread_id: String,
        run_id: String,
        code: String,
        message: String,
    },
    CheckpointCaptured {
        thread_id: String,
        run_id: String,
        checkpoint_id: String,
        git_ref: String,
        added: u32,
        removed: u32,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum DomainEvent {
    ProjectUpserted(Project),
    ProjectDeleted {
        project_id: String,
    },
    ThreadUpserted(ThreadSummary),
    ThreadDeleted {
        thread_id: String,
    },
    TurnItemUpserted(TurnItem),
    ContextHandoffCreated {
        thread_id: String,
        from_provider: String,
        to_provider: String,
        summary: String,
    },
    CheckpointRollbackCommitted {
        thread_id: String,
        checkpoint_id: String,
    },
    TurnQueued {
        thread_id: String,
        queued: QueuedTurn,
    },
    TurnQueuePopped {
        thread_id: String,
        run_id: String,
    },
    SettingsUpdated(ServerSettings),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum OutboxEffect {
    EnsureWorktree {
        thread_id: String,
        project_root: String,
        base_branch: Option<String>,
    },
    StartProviderTurn {
        thread_id: String,
        run_id: String,
        provider_instance_id: String,
        model_id: Option<String>,
        provider_session_id: Option<String>,
        runtime_mode: RuntimeMode,
        interaction_mode: InteractionMode,
        text: String,
        attachments: Vec<AssetRef>,
        handoff_context: Option<String>,
    },
    DeliverSteer {
        thread_id: String,
        run_id: String,
        steer_id: String,
        text: String,
    },
    CancelProviderTurn {
        thread_id: String,
        run_id: String,
    },
    ResolveProviderRequest {
        thread_id: String,
        request_id: String,
        approved: bool,
        text: Option<String>,
    },
    CaptureCheckpoint {
        thread_id: String,
        run_id: String,
    },
    RestoreCheckpoint {
        thread_id: String,
        checkpoint_id: String,
    },
    RunCompaction {
        thread_id: String,
        fork_session_id: String,
    },
    DrainTurnQueue {
        thread_id: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CommandReceipt {
    pub idempotency_key: String,
    pub committed_seq: u64,
    pub thread_id: Option<String>,
}

// ── Bounded Timeline Pagination with Gaps ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TimelinePage {
    pub thread: ThreadSummary,
    pub items: Vec<TurnItem>,
    pub has_earlier: bool,
    pub gap_before_ordinal: Option<u64>,
    pub total_items: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShellSnapshot {
    pub environment: EnvironmentDescriptor,
    pub projects: Vec<Project>,
    pub active_threads: Vec<ThreadSummary>,
    pub settled_count: u64,
    pub cursor_seq: u64,
}

// ── Filesystem, Git, PR, Issue, Device, Preview, Diagnostics DTOs ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileEntry {
    pub name: String,
    pub path: String,
    pub is_dir: bool,
    pub size_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileContent {
    pub path: String,
    pub content: String,
    pub size_bytes: u64,
    pub is_binary: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContentSearchMatch {
    pub path: String,
    pub line_number: u32,
    pub line_text: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GitStatusInfo {
    pub is_repo: bool,
    pub branch: Option<String>,
    pub dirty_files: usize,
    pub ahead: u32,
    pub behind: u32,
    pub push_hooks: Option<PushHookInfo>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PushHookInfo {
    pub digest: String,
    pub hooks: Vec<String>,
    pub approved: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GitBranchRef {
    pub name: String,
    pub is_current: bool,
    pub is_remote: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GitCommitInfo {
    pub sha: String,
    pub short_sha: String,
    pub message: String,
    pub author: String,
    pub relative_time: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorktreeInfo {
    pub path: String,
    pub branch: Option<String>,
    pub head_sha: String,
    pub is_main: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PullRequestSummary {
    pub number: u64,
    pub title: String,
    pub state: String,
    pub author: String,
    pub head_ref: String,
    pub base_ref: String,
    pub url: String,
    pub is_draft: bool,
    pub review_decision: Option<String>,
    pub additions: u32,
    pub deletions: u32,
    pub updated_at: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PrCheckRun {
    pub name: String,
    pub status: String,
    pub conclusion: Option<String>,
    pub details_url: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PrComment {
    pub author: String,
    pub body: String,
    pub created_at: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PullRequestDetail {
    pub summary: PullRequestSummary,
    pub body: String,
    pub checks: Vec<PrCheckRun>,
    pub comments: Vec<PrComment>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct IssueSummary {
    pub number: u64,
    pub title: String,
    pub state: String,
    pub author: String,
    pub labels: Vec<String>,
    pub url: String,
    pub updated_at: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceInfo {
    pub id: String,
    pub name: String,
    pub platform: String, // "ios" | "android"
    pub runtime: String,
    pub state: String, // "Booted" | "Shutdown"
    pub is_available: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PreviewTabInfo {
    pub tab_id: String,
    pub url: String,
    pub title: String,
    pub width: u32,
    pub height: u32,
    pub appearance: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReviewComment {
    pub id: String,
    pub thread_id: String,
    pub file_path: String,
    pub line: Option<u32>,
    pub body: String,
    pub resolved: bool,
    pub created_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiagnosticsReport {
    pub environment_id: String,
    pub rss_kb: u64,
    pub db_size_bytes: u64,
    pub total_events: u64,
    pub total_threads: u64,
    pub active_threads: u64,
    pub settled_threads: u64,
    pub open_terminals: usize,
    pub active_schedules: usize,
    pub uptime_secs: u64,
}

// ── Diff & Terminal Grid Types ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiffFile {
    pub path: String,
    pub status: String,
    pub added: u32,
    pub removed: u32,
    pub hunks: Vec<DiffHunk>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiffHunk {
    pub header: String,
    pub lines: Vec<DiffLine>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiffLine {
    pub kind: DiffLineKind,
    pub old_line: Option<u32>,
    pub new_line: Option<u32>,
    pub content: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DiffLineKind {
    Context,
    Add,
    Del,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DirtyRow {
    pub row: u16,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalSnapshot {
    pub terminal_id: String,
    pub cols: u16,
    pub rows: u16,
    pub cursor_row: u16,
    pub cursor_col: u16,
    pub lines: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SearchHit {
    pub thread_id: String,
    pub thread_title: String,
    pub ordinal: u64,
    pub snippet: String,
    pub score_millis: u32,
}

// ── Binary & JSON Wire Protocol (rmp-serde + zstd / JSON) ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WireFrame {
    pub protocol_version: u16,
    pub request_id: Option<u64>,
    pub payload: FramePayload,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "frame", rename_all = "snake_case")]
pub enum FramePayload {
    Hello {
        client_name: String,
        protocol_version: u16,
        resume_seq: Option<u64>,
    },
    Welcome {
        environment: EnvironmentDescriptor,
        granted_scopes: Vec<AuthScope>,
    },
    Dispatch {
        envelope: CommandEnvelope,
    },
    Receipt {
        receipt: CommandReceipt,
    },
    GetShell,
    Shell {
        snapshot: ShellSnapshot,
    },
    GetThreadPage {
        thread_id: String,
        before_ordinal: Option<u64>,
        limit: u32,
    },
    ThreadPage {
        page: TimelinePage,
    },
    GetDiff {
        thread_id: String,
    },
    Diff {
        files: Vec<DiffFile>,
    },
    Search {
        query: String,
        limit: u32,
    },
    SearchResults {
        hits: Vec<SearchHit>,
    },
    SubscribeCommandOutput {
        command_id: String,
    },
    CommandOutputChunk {
        command_id: String,
        seq: u64,
        data: Vec<u8>,
    },
    TerminalOpen {
        terminal_id: String,
        cwd: String,
        cols: u16,
        rows: u16,
    },
    TerminalInput {
        terminal_id: String,
        data: Vec<u8>,
    },
    TerminalResize {
        terminal_id: String,
        cols: u16,
        rows: u16,
    },
    TerminalClose {
        terminal_id: String,
    },
    GetTerminalSnapshot {
        terminal_id: String,
    },
    TerminalSnapshotData {
        snapshot: TerminalSnapshot,
    },
    TerminalGridDiff {
        terminal_id: String,
        cols: u16,
        rows: u16,
        cursor_row: u16,
        cursor_col: u16,
        dirty_rows: Vec<DirtyRow>,
    },
    EventDelta {
        seq: u64,
        event: DomainEvent,
    },
    Error {
        code: String,
        message: String,
    },
    Ping {
        nonce: u64,
    },
    Pong {
        nonce: u64,
    },
}

impl WireFrame {
    pub fn encode(&self) -> Result<Vec<u8>, WireError> {
        let raw = rmp_serde::to_vec_named(self)?;
        if raw.len() > ZSTD_THRESHOLD_BYTES {
            let compressed = zstd::bulk::compress(&raw, 1)?;
            let mut out = Vec::with_capacity(1 + compressed.len());
            out.push(FLAG_ZSTD);
            out.extend_from_slice(&compressed);
            Ok(out)
        } else {
            let mut out = Vec::with_capacity(1 + raw.len());
            out.push(0x00);
            out.extend_from_slice(&raw);
            Ok(out)
        }
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, WireError> {
        let (&flags, body) = bytes.split_first().ok_or(WireError::EmptyFrame)?;
        match flags {
            0x00 => Ok(rmp_serde::from_slice(body)?),
            FLAG_ZSTD => {
                let raw = zstd::bulk::decompress(body, 16 * 1024 * 1024)?;
                Ok(rmp_serde::from_slice(&raw)?)
            }
            other => Err(WireError::UnsupportedFlags(other)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wire_frame_roundtrip_and_compression() {
        let frame = WireFrame {
            protocol_version: PROTOCOL_VERSION,
            request_id: Some(42),
            payload: FramePayload::SearchResults {
                hits: (0..25)
                    .map(|i| SearchHit {
                        thread_id: format!("thr_{i}"),
                        thread_title: "Refactor QUIC reconnect".into(),
                        ordinal: i,
                        snippet: "Verified 0-RTT connection migration across Wi-Fi and 5G".into(),
                        score_millis: 980,
                    })
                    .collect(),
            },
        };
        let encoded = frame.encode().expect("encode");
        assert_eq!(encoded[0], FLAG_ZSTD);
        let decoded = WireFrame::decode(&encoded).expect("decode");
        assert_eq!(frame, decoded);
    }

    #[test]
    fn capability_clamp_never_emulates_unsupported_mode() {
        let caps = ProviderCapabilities {
            supported_runtime_modes: vec![RuntimeMode::Supervised, RuntimeMode::Auto],
            ..Default::default()
        };
        assert_eq!(
            caps.clamp_runtime_mode(RuntimeMode::FullAccess, None),
            RuntimeMode::Supervised
        );
        assert_eq!(
            caps.clamp_runtime_mode(RuntimeMode::Auto, Some(RuntimeMode::AutoAcceptEdits)),
            RuntimeMode::Supervised
        );
        assert_eq!(
            caps.clamp_runtime_mode(RuntimeMode::Auto, Some(RuntimeMode::FullAccess)),
            RuntimeMode::Auto
        );
    }
}
