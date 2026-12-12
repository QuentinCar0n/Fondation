use serde::{Deserialize, Serialize};
use thiserror::Error;

pub const PROTOCOL_VERSION: u16 = 1;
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
    pub fn clamp_runtime_mode(&self, requested: RuntimeMode, max_ceiling: Option<RuntimeMode>) -> RuntimeMode {
        let capped = match max_ceiling {
            Some(max) if requested > max => max,
            _ => requested,
        };
        if self.supported_runtime_modes.contains(&capped) {
            capped
        } else {
            // Honest capability invariant: never emulate an unsupported permission mode.
            RuntimeMode::Supervised
        }
    }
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
    pub runtime_mode: RuntimeMode,
    pub interaction_mode: InteractionMode,
    pub run_state: RunState,
    pub settled_at_ms: Option<i64>,
    pub snoozed_until_ms: Option<i64>,
    pub last_seq: u64,
    pub pending_approvals: u32,
    pub diff_added: u32,
    pub diff_removed: u32,
    pub updated_at_ms: i64,
}

// ── Exhaustive RunState Machine (Eliminates T3 Steer/Compaction/Limit Races) ──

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

// ── All 24 Timeline TurnItem Kinds (1-to-1 with T3 Code) ──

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
    TriggerCompaction {
        thread_id: String,
        fork_session_id: String,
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
    ThreadUpserted(ThreadSummary),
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
pub struct SearchHit {
    pub thread_id: String,
    pub thread_title: String,
    pub ordinal: u64,
    pub snippet: String,
    pub score_millis: u32,
}

// ── Binary Wire Protocol (postcard + zstd) ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WireFrame {
    pub protocol_version: u16,
    pub request_id: Option<u64>,
    pub payload: FramePayload,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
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
    Dispatch(CommandEnvelope),
    Receipt(CommandReceipt),
    GetShell,
    Shell(ShellSnapshot),
    GetThreadPage {
        thread_id: String,
        before_ordinal: Option<u64>,
        limit: u32,
    },
    ThreadPage(TimelinePage),
    GetDiff {
        thread_id: String,
    },
    Diff(Vec<DiffFile>),
    Search {
        query: String,
        limit: u32,
    },
    SearchResults(Vec<SearchHit>),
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
    TerminalGridDiff {
        terminal_id: String,
        cols: u16,
        rows: u16,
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
    Ping(u64),
    Pong(u64),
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
                // Bounded 16 MiB decode ceiling protects server & mobile clients from zip bombs.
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
    fn roundtrip_small_and_compressed_frames() {
        let small = WireFrame {
            protocol_version: PROTOCOL_VERSION,
            request_id: Some(7),
            payload: FramePayload::Ping(42),
        };
        let enc = small.encode().unwrap();
        assert_eq!(enc[0], 0x00);
        assert_eq!(WireFrame::decode(&enc).unwrap(), small);

        let large = WireFrame {
            protocol_version: PROTOCOL_VERSION,
            request_id: Some(8),
            payload: FramePayload::Search {
                query: "fondation ".repeat(200),
                limit: 20,
            },
        };
        let enc_big = large.encode().unwrap();
        assert_eq!(enc_big[0], FLAG_ZSTD);
        assert!(enc_big.len() < 120, "zstd should compress repetitive payload");
        assert_eq!(WireFrame::decode(&enc_big).unwrap(), large);
    }

    #[test]
    fn honest_capability_never_emulates_unsupported_mode() {
        let caps = ProviderCapabilities {
            supported_runtime_modes: vec![RuntimeMode::Supervised, RuntimeMode::FullAccess],
            ..Default::default()
        };
        assert_eq!(caps.clamp_runtime_mode(RuntimeMode::Auto, None), RuntimeMode::Supervised);
        assert_eq!(
            caps.clamp_runtime_mode(RuntimeMode::FullAccess, Some(RuntimeMode::AutoAcceptEdits)),
            RuntimeMode::Supervised
        );
        assert_eq!(caps.clamp_runtime_mode(RuntimeMode::FullAccess, None), RuntimeMode::FullAccess);
    }
}
