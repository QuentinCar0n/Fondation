use std::collections::HashMap;

use fondation_protocol::{
    ApprovalDecision, DomainEvent, InteractionMode, OrchestrationCommand, OutboxEffect, Project,
    QueuedTurn, RunState, RuntimeMode, SteerEntry, ThreadSummary, TurnItem, TurnItemKind,
};
use thiserror::Error;

/// `QueuedSender::attribution` of a `SendTurn` that retries the last failed turn: the turn runs
/// with the text of the user message already in the timeline and adds no new user message, so a
/// "Retry" never duplicates the message (sent by `POST /api/threads/{id}/retry-turn`).
pub const RETRY_ATTRIBUTION: &str = "retry";

#[derive(Debug, Error, PartialEq, Eq)]
pub enum OrchestratorError {
    #[error("project not found: {0}")]
    ProjectNotFound(String),
    #[error("thread not found: {0}")]
    ThreadNotFound(String),
    #[error("thread is busy (state={0}); use steer or queue instead")]
    ThreadBusy(&'static str),
    #[error("cannot steer thread in state {0}")]
    CannotSteer(&'static str),
    #[error("no pending request {0} on thread")]
    PendingRequestNotFound(String),
    #[error("provider cannot rollback conversation; refusing workspace revert")]
    RollbackUnsupportedByProvider,
    #[error("empty message text without attachments")]
    EmptyTurn,
    #[error("plan item not found: {0}")]
    PlanItemNotFound(String),
    #[error("invalid ordinal {0}: the timeline can only be truncated from ordinal 2")]
    InvalidOrdinal(u64),
    #[error("unknown thread list section {0}")]
    InvalidSection(String),
    #[error("auto-settle rejected: {0}")]
    AutoSettleRejected(&'static str),
    /// [wave19] An answer carries more files than T3's PROVIDER_SEND_TURN_MAX_ATTACHMENTS.
    #[error("Too many attachments.")]
    TooManyAttachments,
    /// T3 `buildPendingUserInputAnswers` returned null: an answer is missing or invalid.
    #[error("invalid answer: {0}")]
    InvalidAnswer(String),
    /// T3 archive of a running thread: the client must interrupt it first.
    #[error("This thread is working. Interrupt it first, then try again.")]
    ThreadWorking,
    /// A bot's home thread lives as long as its bot: settle and archive are refused.
    #[error("A bot's home thread cannot be settled or archived. Delete the bot instead.")]
    BotHomeThread,
    /// Delete of a bot's home thread (or of its project) while the bot still uses it.
    #[error("A bot's home thread cannot be deleted. Delete the bot instead.")]
    BotHomeThreadDelete,
    /// Move to another project, a worktree or another folder: the bot runs in its own folder.
    #[error("A bot's home thread cannot be moved.")]
    BotHomeThreadMove,
    /// A bot's project holds only what the bot made: no thread moves into it.
    #[error("A thread cannot be moved into a bot's project.")]
    MoveIntoBotProject,
    /// An archived home thread means its bot was deleted: it stays archived.
    #[error("This thread belonged to a deleted bot and cannot be unarchived. Delete it instead.")]
    DeletedBotHomeThread,
    /// A `prj_bot_` project, a thread in one, or a `bot:` thread, made by anyone but the bot.
    #[error("Bot projects are reserved for their bot.")]
    BotProjectReserved,
    /// `SendTurn` with the run id of the thread's current or last run.
    #[error("run {0} already ran on this thread")]
    RunIdReused(String),
}

/// Whether a thread's run is in progress (archive refuses it, T3 "Interrupt it first").
pub fn thread_is_working(state: &RunState) -> bool {
    matches!(
        state,
        RunState::Starting { .. }
            | RunState::Running { .. }
            | RunState::AwaitingInput { .. }
            | RunState::Compacting { .. }
            | RunState::AwaitingCheckpoint { .. }
    )
}

/// Answer recorded when the user dismisses a question (T3 "Dismiss without answering").
pub use fondation_protocol::USER_INPUT_DISMISSED;

/// T3 "Inactive days" default (`DEFAULT_SIDEBAR_AUTO_SETTLE_AFTER_DAYS`, contracts settings.ts).
pub const DEFAULT_AUTO_SETTLE_AFTER_DAYS: i64 = 7;
/// T3 `MIN_SIDEBAR_AUTO_SETTLE_AFTER_DAYS` / `MAX_SIDEBAR_AUTO_SETTLE_AFTER_DAYS`.
pub const MIN_AUTO_SETTLE_AFTER_DAYS: i64 = 1;
pub const MAX_AUTO_SETTLE_AFTER_DAYS: i64 = 90;
pub const DAY_MS: i64 = 86_400_000;

/// A bot's home thread: `link_origin` `bot:<id>`, the only mark the bot sets on it. Forks and
/// subagent threads also live in `prj_bot_<id>` but carry `fork` / `delegate`: they are ordinary
/// threads. A home thread is never settled or archived by a client: deleting the bot is the only
/// path that archives it (`ArchiveBotHomeThread`).
pub fn is_bot_home_thread(thread: &ThreadSummary) -> bool {
    thread
        .link_origin
        .as_deref()
        .is_some_and(|o| o.starts_with("bot:"))
}

/// Project of a bot (`prj_bot_<id>`): it holds the bot's home thread, and its folder is the bot's.
pub fn is_bot_project(project_id: &str) -> bool {
    project_id.starts_with("prj_bot_")
}

/// Default project of a run that names none (scheduled task, workflows labs, remote agent, MCP
/// launch): the first one that is not a bot's, which is reserved for its bot.
pub fn default_project<'a>(projects: impl IntoIterator<Item = &'a Project>) -> Option<&'a Project> {
    projects.into_iter().find(|p| !is_bot_project(&p.id))
}

/// Whether the auto-settle ticker may settle `thread` at `now_ms` after `after_ms` of inactivity.
/// `Err` names the first rule that keeps the thread out. Pure: the caller passes the clock.
pub fn auto_settle_eligibility(
    thread: &ThreadSummary,
    after_ms: i64,
    now_ms: i64,
) -> Result<(), &'static str> {
    if thread.settled_at_ms.is_some() {
        return Err("already settled");
    }
    if thread.auto_settle_disabled_at_ms.is_some() {
        return Err("auto-settle set to Never");
    }
    if thread.user_unsettled_at_ms.is_some() {
        return Err("un-settled by the user since the last activity");
    }
    if thread.archived_at_ms.is_some() {
        return Err("archived");
    }
    if is_bot_home_thread(thread) {
        return Err("bot home thread");
    }
    if thread.is_side_chat || thread.parent_thread_id.is_some() {
        return Err("not a listed top-level thread");
    }
    if thread.pinned {
        return Err("pinned");
    }
    if thread.snoozed_until_ms.is_some_and(|until| until > now_ms) {
        return Err("snoozed");
    }
    if thread.pending_approvals > 0 {
        return Err("pending approval");
    }
    if thread.queued_turns > 0 {
        return Err("queued turns");
    }
    match thread.run_state {
        RunState::Idle
        | RunState::Completed { .. }
        | RunState::Cancelled { .. }
        | RunState::Failed { .. } => {}
        _ => return Err("turn in progress"),
    }
    if now_ms.saturating_sub(thread.updated_at_ms) < after_ms {
        return Err("recently active");
    }
    Ok(())
}

/// T3 `resolveAutoSettlementAt` / `pullRequestSettles`: whether a thread whose linked pull request
/// merged (with "Auto-settle merged threads" on) or closed may settle now. Same rules as T3
/// `isAutoSettlementCandidate`: no inactivity delay, and a snooze does not hold it back (T3 checks
/// the pull request before `isSnoozed`).
pub fn merge_settle_eligibility(thread: &ThreadSummary, now_ms: i64) -> Result<(), &'static str> {
    let mut probe = thread.clone();
    probe.snoozed_until_ms = None;
    auto_settle_eligibility(&probe, 0, now_ms)
}

/// Whether a rejection is temporary: the thread may still settle for the same merge later.
pub fn merge_settle_retryable(reason: &str) -> bool {
    matches!(
        reason,
        "turn in progress" | "pending approval" | "queued turns" | "thread changed since the scan"
    )
}

/// The run a thread is on or last finished, if any.
pub fn current_run_id(state: &RunState) -> Option<&str> {
    match state {
        RunState::Idle => None,
        RunState::Starting { run_id, .. }
        | RunState::Running { run_id, .. }
        | RunState::AwaitingInput { run_id, .. }
        | RunState::Compacting { run_id, .. }
        | RunState::PausedUsageLimit { run_id, .. }
        | RunState::AwaitingCheckpoint { run_id, .. }
        | RunState::Completed { run_id, .. }
        | RunState::Cancelled { run_id }
        | RunState::Failed { run_id, .. } => Some(run_id),
    }
}

/// Whether a provider's terminal report (`ProviderTurnCompleted`, or `ProviderTurnFailed` when
/// `failure`) must be ignored instead of overwriting the thread's run state.
///
/// Two cases are stale: the report names a run that is no longer the thread's current run (a
/// stopped process that exits after the user started a new turn), and a failure report for a run
/// the user stopped (the CLI exits by signal after Stop: the thread stays Cancelled instead of
/// showing an error). A completion after Stop still goes through, so the stopped turn's files
/// are checkpointed. A second failure report for a run that already failed (the turn watchdog
/// failed it, then the stopped CLI reports its exit) is stale too: one failure row per run. So is
/// a failure after the provider completed the run (`AwaitingCheckpoint` or `Completed`): the CLI
/// exiting badly after its last answer adds no error row to a finished turn.
pub fn is_stale_terminal_report(state: &RunState, run_id: &str, failure: bool) -> bool {
    match current_run_id(state) {
        Some(current) if current != run_id => true,
        _ => {
            failure
                && matches!(state,
                    RunState::Cancelled { run_id: r }
                        | RunState::Failed { run_id: r, .. }
                        | RunState::AwaitingCheckpoint { run_id: r, .. }
                        | RunState::Completed { run_id: r, .. }
                        if r == run_id)
        }
    }
}

/// Pure in-memory read view passed to `decide()`. Zero I/O, zero async, zero wall-clock reads.
#[derive(Debug, Clone, Default)]
pub struct OrchestratorState {
    pub projects: HashMap<String, Project>,
    pub threads: HashMap<String, ThreadSummary>,
    pub next_ordinal: HashMap<String, u64>,
    pub last_checkpoint_id: HashMap<String, String>,
    pub open_requests: HashMap<String, TurnItem>,
    pub plan_items: HashMap<String, TurnItem>,
    pub queued_turns: HashMap<String, Vec<QueuedTurn>>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Decision {
    pub events: Vec<DomainEvent>,
    pub effects: Vec<OutboxEffect>,
    pub affected_thread_id: Option<String>,
}

impl Decision {
    fn new(thread_id: Option<String>) -> Self {
        Self {
            events: Vec::new(),
            effects: Vec::new(),
            affected_thread_id: thread_id,
        }
    }
}

/// A turn works on the thread: a new message waits in the queue, drained when the turn ends.
fn is_busy_for_queue(state: &RunState) -> bool {
    matches!(
        state,
        RunState::Starting { .. }
            | RunState::Running { .. }
            | RunState::AwaitingInput { .. }
            | RunState::Compacting { .. }
            | RunState::AwaitingCheckpoint { .. }
    )
}

fn monogram_for(name: &str) -> String {
    let parts: Vec<&str> = name
        .split(|c: char| !c.is_alphanumeric())
        .filter(|s| !s.is_empty())
        .collect();
    match parts.as_slice() {
        [] => "FU".into(),
        [one] => one.chars().take(2).collect::<String>().to_uppercase(),
        [a, b, ..] => format!(
            "{}{}",
            a.chars().next().unwrap_or('F'),
            b.chars().next().unwrap_or('U')
        )
        .to_uppercase(),
    }
}

/// The one guard of a bot's home thread, run by `decide` before any command. A client command
/// that would remove the home thread, re-home it or change where it runs is refused:
/// - `SettleThread { settled: true }`, `ArchiveThread { archived: true }`: `BotHomeThread`;
/// - `DeleteThread` while not archived, `DeleteProject` of a project holding one that is not
///   archived: `BotHomeThreadDelete` (a deleted bot leaves it archived, so it can go then);
/// - `UpdateThread` to another project, `WorktreeBound`, `UpdateProject` with a new folder of a
///   `prj_bot_` project: `BotHomeThreadMove`;
/// - `ArchiveThread { archived: false }` of an archived home thread (its bot was deleted):
///   `DeletedBotHomeThread`;
/// - for any thread, `UpdateThread` into a `prj_bot_` project: `MoveIntoBotProject`.
///
/// Everything else stays allowed: rename, pin, snooze, model, effort, runtime mode (clamped per
/// turn by the bot), fork, unsettle, unarchive. Bot deletion archives with `ArchiveBotHomeThread`,
/// which no client can send.
pub fn guard_bot_home_thread(
    state: &OrchestratorState,
    cmd: &OrchestrationCommand,
) -> Result<(), OrchestratorError> {
    let home = |thread_id: &str| {
        state
            .threads
            .get(thread_id)
            .filter(|t| is_bot_home_thread(t))
    };
    match cmd {
        OrchestrationCommand::SettleThread {
            thread_id,
            settled: true,
        }
        | OrchestrationCommand::ArchiveThread {
            thread_id,
            archived: true,
        } if home(thread_id).is_some() => Err(OrchestratorError::BotHomeThread),
        OrchestrationCommand::ArchiveThread {
            thread_id,
            archived: false,
        } if home(thread_id).is_some_and(|t| t.archived_at_ms.is_some()) => {
            Err(OrchestratorError::DeletedBotHomeThread)
        }
        OrchestrationCommand::DeleteThread { thread_id }
            if home(thread_id).is_some_and(|t| t.archived_at_ms.is_none()) =>
        {
            Err(OrchestratorError::BotHomeThreadDelete)
        }
        OrchestrationCommand::DeleteProject { project_id }
            if state.threads.values().any(|t| {
                &t.project_id == project_id && is_bot_home_thread(t) && t.archived_at_ms.is_none()
            }) =>
        {
            Err(OrchestratorError::BotHomeThreadDelete)
        }
        OrchestrationCommand::UpdateThread {
            thread_id,
            project_id: Some(to),
            ..
        } if home(thread_id).is_some_and(|t| &t.project_id != to) => {
            Err(OrchestratorError::BotHomeThreadMove)
        }
        OrchestrationCommand::UpdateThread {
            thread_id,
            project_id: Some(to),
            ..
        } if is_bot_project(to)
            && state
                .threads
                .get(thread_id)
                .is_some_and(|t| &t.project_id != to) =>
        {
            Err(OrchestratorError::MoveIntoBotProject)
        }
        OrchestrationCommand::WorktreeBound { thread_id, .. } if home(thread_id).is_some() => {
            Err(OrchestratorError::BotHomeThreadMove)
        }
        OrchestrationCommand::UpdateProject {
            project_id,
            root_path: Some(root),
            ..
        } if is_bot_project(project_id)
            && !root.trim().is_empty()
            && state
                .projects
                .get(project_id)
                .is_some_and(|p| &p.root_path != root) =>
        {
            Err(OrchestratorError::BotHomeThreadMove)
        }
        _ => Ok(()),
    }
}

/// `ArchiveThread` (`force: false`) and `ArchiveBotHomeThread` (`force: true`, set only from that
/// internal arm). A client archive of a working thread is refused: interrupt it first.
///
/// `force` is bot deletion: the bot's turn was cancelled first and may still be winding down, so
/// the working check is skipped. It archives the home thread and every other thread of its
/// `prj_bot_<id>` project (forks, subagents), so the project can be deleted afterwards. A client
/// cannot reach `force`: a home thread is guarded (`guard_bot_home_thread`) and
/// `ArchiveBotHomeThread` is never deserialized.
fn archive_thread(
    state: &OrchestratorState,
    thread_id: String,
    archived: bool,
    force: bool,
    now_ms: i64,
) -> Result<Decision, OrchestratorError> {
    let thread = state
        .threads
        .get(&thread_id)
        .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
    if archived && !force && thread_is_working(&thread.run_state) {
        return Err(OrchestratorError::ThreadWorking);
    }
    let mut targets = vec![thread];
    if force && is_bot_project(&thread.project_id) {
        let mut others: Vec<&ThreadSummary> = state
            .threads
            .values()
            .filter(|t| t.id != thread_id && t.project_id == thread.project_id)
            .collect();
        others.sort_by(|a, b| a.id.cmp(&b.id));
        targets.extend(others);
    }
    let mut d = Decision::new(Some(thread_id.clone()));
    for t in targets {
        // Archiving again keeps the first date (T3 keeps `archivedAt`).
        let archived_at_ms = if archived {
            t.archived_at_ms.or(Some(now_ms))
        } else {
            None
        };
        // Bot deletion leaves already archived threads of the project as they are.
        if force && t.id != thread_id && t.archived_at_ms == archived_at_ms {
            continue;
        }
        let mut t = t.clone();
        t.archived_at_ms = archived_at_ms;
        t.updated_at_ms = now_ms;
        d.events.push(DomainEvent::ThreadUpserted(t));
    }
    Ok(d)
}

/// Pure decision function: `OrchestratorState + Command + Timestamp -> Result<Decision>`.
/// Every client command comes here: bot projects are reserved (`guard_bot_project_reserved`).
pub fn decide(
    state: &OrchestratorState,
    cmd: OrchestrationCommand,
    now_ms: i64,
) -> Result<Decision, OrchestratorError> {
    guard_bot_project_reserved(state, &cmd)?;
    decide_unreserved(state, cmd, now_ms)
}

/// `decide` for the bots runtime only (`FondationRuntime::dispatch_bot_runtime`): it creates the
/// bot project and home thread, which the reservation refuses to everyone else. The home-thread
/// guard still applies.
pub fn decide_for_bot_runtime(
    state: &OrchestratorState,
    cmd: OrchestrationCommand,
    now_ms: i64,
) -> Result<Decision, OrchestratorError> {
    decide_unreserved(state, cmd, now_ms)
}

/// A `prj_bot_` project and a `bot:` home thread are made by the bots runtime only. Refused to
/// clients (`BotProjectReserved`):
/// - `CreateProject` of a `prj_bot_` id;
/// - `CreateThread` with a `bot:` link, anywhere;
/// - `CreateThread` in a `prj_bot_` project without a parent thread of that same project that is
///   not archived.
///
/// A child of a thread already in the bot's project stays allowed: a side chat, or a thread the
/// provider creates during a bot turn (`created_by_tool`, workflow members). Like forks and
/// subagents, it is an ordinary thread that can be archived and deleted.
pub fn guard_bot_project_reserved(
    state: &OrchestratorState,
    cmd: &OrchestrationCommand,
) -> Result<(), OrchestratorError> {
    let reserved = match cmd {
        OrchestrationCommand::CreateProject { project_id, .. } => is_bot_project(project_id),
        OrchestrationCommand::CreateThread {
            project_id,
            link_origin,
            parent_thread_id,
            ..
        } => {
            let bot_link = link_origin
                .as_deref()
                .is_some_and(|o| o.starts_with("bot:"));
            // A live parent only: once the bot is deleted its threads are archived, and nothing
            // new attaches to them (R7-m1).
            let child_of_project = parent_thread_id
                .as_deref()
                .and_then(|p| state.threads.get(p))
                .is_some_and(|parent| {
                    &parent.project_id == project_id && parent.archived_at_ms.is_none()
                });
            bot_link || (is_bot_project(project_id) && !child_of_project)
        }
        _ => false,
    };
    if reserved {
        return Err(OrchestratorError::BotProjectReserved);
    }
    Ok(())
}

fn decide_unreserved(
    state: &OrchestratorState,
    cmd: OrchestrationCommand,
    now_ms: i64,
) -> Result<Decision, OrchestratorError> {
    let mut d = decide_inner(state, cmd, now_ms)?;
    // Nothing waits any more: the list badge ("Approval" / "Input") goes away with the count.
    for e in &mut d.events {
        if let DomainEvent::ThreadUpserted(t) = e
            && t.pending_approvals == 0
        {
            t.pending_request_kind = None;
        }
    }
    Ok(d)
}

fn decide_inner(
    state: &OrchestratorState,
    cmd: OrchestrationCommand,
    now_ms: i64,
) -> Result<Decision, OrchestratorError> {
    guard_bot_home_thread(state, &cmd)?;
    match cmd {
        OrchestrationCommand::CreateProject {
            project_id,
            name,
            root_path,
        } => {
            let project = Project {
                id: project_id,
                monogram: monogram_for(&name),
                name,
                root_path,
                default_branch: Some("main".into()),
                default_runtime_mode: RuntimeMode::Auto,
                default_provider_instance_id: "claude-default".into(),
                default_model_id: None,
                setup_script: None,
                auto_pull: false,
                updated_at_ms: now_ms,
            };
            let mut d = Decision::new(None);
            d.events.push(DomainEvent::ProjectUpserted(project));
            Ok(d)
        }

        OrchestrationCommand::UpdateProject {
            project_id,
            name,
            default_branch,
            default_provider_instance_id,
            default_runtime_mode,
            setup_script,
            auto_pull,
            root_path,
        } => {
            let mut project = state
                .projects
                .get(&project_id)
                .cloned()
                .ok_or(OrchestratorError::ProjectNotFound(project_id))?;
            if let Some(n) = name {
                project.monogram = monogram_for(&n);
                project.name = n;
            }
            if let Some(b) = default_branch {
                project.default_branch = Some(b);
            }
            if let Some(p) = default_provider_instance_id {
                project.default_provider_instance_id = p;
            }
            if let Some(rm) = default_runtime_mode {
                project.default_runtime_mode = rm;
            }
            if let Some(ss) = setup_script {
                project.setup_script = if ss.is_empty() { None } else { Some(ss) };
            }
            if let Some(ap) = auto_pull {
                project.auto_pull = ap;
            }
            if let Some(rp) = root_path.filter(|p| !p.trim().is_empty()) {
                project.root_path = rp;
            }
            project.updated_at_ms = now_ms;
            let mut d = Decision::new(None);
            d.events.push(DomainEvent::ProjectUpserted(project));
            Ok(d)
        }

        OrchestrationCommand::DeleteProject { project_id } => {
            if !state.projects.contains_key(&project_id) {
                return Err(OrchestratorError::ProjectNotFound(project_id));
            }
            let mut d = Decision::new(None);
            d.events.push(DomainEvent::ProjectDeleted { project_id });
            Ok(d)
        }

        OrchestrationCommand::CreateThread {
            thread_id,
            project_id,
            title,
            provider_instance_id,
            model_id,
            runtime_mode,
            interaction_mode,
            use_worktree,
            base_branch,
            parent_thread_id,
            link_origin,
            is_side_chat,
        } => {
            let project = state
                .projects
                .get(&project_id)
                .ok_or_else(|| OrchestratorError::ProjectNotFound(project_id.clone()))?;

            let summary = ThreadSummary {
                id: thread_id.clone(),
                project_id: project.id.clone(),
                parent_thread_id,
                link_origin,
                title,
                // An empty base branch means "no branch" (chat outside a repository or on a
                // detached HEAD, see fondation-remote thread_branch).
                branch: match base_branch.as_deref() {
                    Some("") => None,
                    Some(b) => Some(b.to_string()),
                    None => project.default_branch.clone(),
                },
                worktree_path: None,
                provider_instance_id,
                model_id,
                provider_session_id: None,
                runtime_mode,
                interaction_mode,
                run_state: RunState::Idle,
                settled_at_ms: None,
                snoozed_until_ms: None,
                pinned: false,
                group_name: None,
                is_side_chat,
                queued_turns: 0,
                pin_order: None,
                active_order: None,
                auto_settle_disabled_at_ms: None,
                user_unsettled_at_ms: None,
                archived_at_ms: None,
                last_seq: 0,
                pending_approvals: 0,
                pending_request_kind: None,
                diff_added: 0,
                diff_removed: 0,
                updated_at_ms: now_ms,
            };

            let created_item = TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: thread_id.clone(),
                run_id: "init".into(),
                ordinal: 1,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::ThreadCreated {
                    initial_branch: summary.branch.clone(),
                },
            };

            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadUpserted(summary));
            d.events.push(DomainEvent::TurnItemUpserted(created_item));
            if use_worktree {
                d.effects.push(OutboxEffect::EnsureWorktree {
                    thread_id,
                    project_root: project.root_path.clone(),
                    base_branch,
                });
            }
            Ok(d)
        }

        OrchestrationCommand::UpdateThread {
            thread_id,
            title,
            provider_instance_id,
            model_id,
            runtime_mode,
            interaction_mode,
            pinned,
            group_name,
            project_id,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            if let Some(t) = title {
                thread.title = t;
            }
            let mut d = Decision::new(Some(thread_id.clone()));
            let previous_model = thread.model_id.clone();
            if let Some(m) = model_id {
                thread.model_id = if m.is_empty() || m == "Default" {
                    None
                } else {
                    Some(m)
                };
            }
            if let Some(p) = provider_instance_id
                && p != thread.provider_instance_id
            {
                // The running session belongs to the old provider: switch between turns only.
                if is_busy_for_queue(&thread.run_state) {
                    return Err(OrchestratorError::ThreadBusy("running"));
                }
                // Same invariant as a switch from `send_turn`: an explicit handoff, shown inline,
                // and a fresh session (the old session id belongs to the old provider or account,
                // so resuming it there fails or hangs). The next turn gets the conversation.
                let from = std::mem::replace(&mut thread.provider_instance_id, p.clone());
                let summary = format!(
                    "Portable context handoff from {from} to {p} on thread '{}'",
                    thread.title
                );
                d.events.push(DomainEvent::ContextHandoffCreated {
                    thread_id: thread_id.clone(),
                    from_provider: from.clone(),
                    to_provider: p.clone(),
                    summary: summary.clone(),
                });
                d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: thread_id.clone(),
                    run_id: format!("handoff_{now_ms}"),
                    ordinal: *state.next_ordinal.get(&thread_id).unwrap_or(&2),
                    created_at_ms: now_ms,
                    updated_at_ms: now_ms,
                    kind: TurnItemKind::Handoff {
                        from_provider: from,
                        to_provider: p,
                        summary,
                        from_model: previous_model,
                        to_model: thread.model_id.clone(),
                    },
                }));
                thread.provider_session_id = None;
            }
            if let Some(rm) = runtime_mode {
                thread.runtime_mode = rm;
            }
            if let Some(im) = interaction_mode {
                thread.interaction_mode = im;
            }
            if let Some(pin) = pinned {
                thread.pinned = pin;
            }
            if let Some(grp) = group_name {
                thread.group_name = if grp.is_empty() { None } else { Some(grp) };
            }
            if let Some(pid) = project_id {
                if !state.projects.contains_key(&pid) {
                    return Err(OrchestratorError::ProjectNotFound(pid));
                }
                thread.project_id = pid;
            }
            thread.updated_at_ms = now_ms;
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::DeleteThread { thread_id } => {
            let Some(thread) = state.threads.get(&thread_id) else {
                return Err(OrchestratorError::ThreadNotFound(thread_id));
            };
            // Like archive: a working thread is refused, or its agent would keep editing files
            // with no thread left to stop it from.
            if thread_is_working(&thread.run_state) {
                return Err(OrchestratorError::ThreadWorking);
            }
            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadDeleted { thread_id });
            Ok(d)
        }

        OrchestrationCommand::ForkThread {
            new_thread_id,
            source_thread_id,
            up_to_ordinal,
            title,
        } => {
            let source = state
                .threads
                .get(&source_thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(source_thread_id.clone()))?;
            let src_ord = up_to_ordinal.unwrap_or_else(|| {
                state
                    .next_ordinal
                    .get(&source_thread_id)
                    .copied()
                    .unwrap_or(1)
                    .saturating_sub(1)
            });

            let forked = ThreadSummary {
                id: new_thread_id.clone(),
                project_id: source.project_id.clone(),
                parent_thread_id: Some(source_thread_id.clone()),
                link_origin: Some("fork".into()),
                title: title.unwrap_or_else(|| format!("{} (fork)", source.title)),
                branch: source.branch.clone(),
                worktree_path: source.worktree_path.clone(),
                provider_instance_id: source.provider_instance_id.clone(),
                model_id: source.model_id.clone(),
                provider_session_id: None,
                runtime_mode: source.runtime_mode,
                interaction_mode: source.interaction_mode,
                run_state: RunState::Idle,
                settled_at_ms: None,
                snoozed_until_ms: None,
                pinned: false,
                group_name: source.group_name.clone(),
                is_side_chat: false,
                queued_turns: 0,
                pin_order: None,
                active_order: None,
                auto_settle_disabled_at_ms: None,
                user_unsettled_at_ms: None,
                archived_at_ms: None,
                last_seq: 0,
                pending_approvals: 0,
                pending_request_kind: None,
                diff_added: source.diff_added,
                diff_removed: source.diff_removed,
                updated_at_ms: now_ms,
            };

            let fork_item = TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: new_thread_id.clone(),
                run_id: "fork".into(),
                ordinal: 1,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::Fork {
                    source_thread_id: source_thread_id.clone(),
                    source_ordinal: src_ord,
                    target_thread_id: None,
                },
            };
            // T3 : le thread source garde une ligne "Conversation fork" avec "Open fork".
            let source_item = TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: source_thread_id.clone(),
                run_id: "fork".into(),
                ordinal: *state.next_ordinal.get(&source_thread_id).unwrap_or(&2),
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::Fork {
                    source_thread_id,
                    source_ordinal: src_ord,
                    target_thread_id: Some(new_thread_id.clone()),
                },
            };

            let mut d = Decision::new(Some(new_thread_id));
            d.events.push(DomainEvent::ThreadUpserted(forked));
            d.events.push(DomainEvent::TurnItemUpserted(fork_item));
            d.events.push(DomainEvent::TurnItemUpserted(source_item));
            Ok(d)
        }

        OrchestrationCommand::TruncateThread {
            thread_id,
            from_ordinal,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            // Ordinal 1 porte ThreadCreated / Fork : il reste toujours.
            if from_ordinal < 2 {
                return Err(OrchestratorError::InvalidOrdinal(from_ordinal));
            }
            match &thread.run_state {
                RunState::Idle
                | RunState::Completed { .. }
                | RunState::Cancelled { .. }
                | RunState::Failed { .. }
                | RunState::PausedUsageLimit { .. } => {}
                RunState::Starting { .. } => return Err(OrchestratorError::ThreadBusy("starting")),
                RunState::Running { .. } => return Err(OrchestratorError::ThreadBusy("running")),
                RunState::AwaitingInput { .. } => {
                    return Err(OrchestratorError::ThreadBusy("awaiting_input"));
                }
                RunState::Compacting { .. } => {
                    return Err(OrchestratorError::ThreadBusy("compacting"));
                }
                RunState::AwaitingCheckpoint { .. } => {
                    return Err(OrchestratorError::ThreadBusy("awaiting_checkpoint"));
                }
            }
            // Comme ForkThread / changement de provider : la session native contient les tours
            // supprimés, on l'oublie. Le prochain tour repart d'une session neuve.
            thread.provider_session_id = None;
            thread.run_state = RunState::Idle;
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadTruncated {
                thread_id,
                from_ordinal,
            });
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::SnoozeThread {
            thread_id,
            snoozed_until_ms,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            thread.snoozed_until_ms = snoozed_until_ms;
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::WorktreeBound {
            thread_id,
            branch,
            worktree_path,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            thread.branch = Some(branch);
            thread.worktree_path = Some(worktree_path);
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::ProviderSessionBound {
            thread_id,
            session_id,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            thread.provider_session_id = Some(session_id);
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::SendTurn {
            model_options,
            sender,
            thread_id,
            run_id,
            text,
            attachments,
            model_id,
            provider_instance_id,
            runtime_mode,
            interaction_mode,
        } => {
            if text.trim().is_empty() && attachments.is_empty() {
                return Err(OrchestratorError::EmptyTurn);
            }
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            // A run id already used on this thread (a send-now racing the queue drain): a second
            // run under it would have its events swallowed by the first run's receipts.
            if current_run_id(&thread.run_state) == Some(run_id.as_str()) {
                return Err(OrchestratorError::RunIdReused(run_id));
            }

            // A message sent to another provider while a turn works cannot be steered into the
            // running session: it waits in the queue with its provider and starts on it, with the
            // context handoff, once the current turn ends. Without this the switch was lost.
            let switches_provider = provider_instance_id
                .as_ref()
                .is_some_and(|p| *p != thread.provider_instance_id);
            if switches_provider && is_busy_for_queue(&thread.run_state) {
                thread.queued_turns += 1;
                thread.updated_at_ms = now_ms;
                let mut d = Decision::new(Some(thread_id.clone()));
                d.events.push(DomainEvent::TurnQueued {
                    thread_id,
                    queued: QueuedTurn {
                        run_id,
                        text,
                        attachments,
                        queued_at_ms: now_ms,
                        sender,
                        provider_instance_id,
                        model_id: model_id.filter(|m| m != "Default" && !m.is_empty()),
                    },
                    front: false,
                });
                d.events.push(DomainEvent::ThreadUpserted(thread));
                return Ok(d);
            }

            match &thread.run_state {
                RunState::Idle
                | RunState::Completed { .. }
                | RunState::Cancelled { .. }
                | RunState::Failed { .. }
                | RunState::PausedUsageLimit { .. } => {}
                RunState::Starting { .. } => return Err(OrchestratorError::ThreadBusy("starting")),
                RunState::Running { .. } => return Err(OrchestratorError::ThreadBusy("running")),
                RunState::AwaitingInput { .. } => {
                    return Err(OrchestratorError::ThreadBusy("awaiting_input"));
                }
                RunState::Compacting { .. } => {
                    return Err(OrchestratorError::ThreadBusy("compacting"));
                }
                RunState::AwaitingCheckpoint { .. } => {
                    return Err(OrchestratorError::ThreadBusy("awaiting_checkpoint"));
                }
            }

            let mut d = Decision::new(Some(thread_id.clone()));
            let mut ordinal = *state.next_ordinal.get(&thread_id).unwrap_or(&2);

            // Auto-title thread on first user message if it has a generic title.
            if (thread.title == "Nouveau thread" || thread.title == "New thread")
                && !text.trim().is_empty()
            {
                let clean: String = text
                    .trim()
                    .lines()
                    .next()
                    .unwrap_or("")
                    .chars()
                    .take(56)
                    .collect();
                if !clean.is_empty() {
                    thread.title = clean;
                }
            }

            // T3 #54104 invariant: switching provider ALWAYS produces an explicit ContextHandoff.
            let mut handoff_context = None;
            // Model of this turn and the one before it (T3 handoff endpoints and `modelSwitch`).
            let previous_model = thread.model_id.clone();
            let next_model = model_id
                .clone()
                .filter(|m| m != "Default" && !m.is_empty())
                .or_else(|| previous_model.clone());
            let mut model_switch = None;
            if provider_instance_id
                .as_ref()
                .is_none_or(|p| *p == thread.provider_instance_id)
                && previous_model.is_some()
                && next_model != previous_model
                && state.next_ordinal.contains_key(&thread_id)
            {
                // T3 `modelSwitch`: same instance, other model. Shown under the user message.
                model_switch = Some(TurnItemKind::Handoff {
                    from_provider: thread.provider_instance_id.clone(),
                    to_provider: thread.provider_instance_id.clone(),
                    summary: String::new(),
                    from_model: previous_model.clone(),
                    to_model: next_model.clone(),
                });
            }
            if let Some(new_prov) = provider_instance_id
                && new_prov != thread.provider_instance_id
            {
                let from = thread.provider_instance_id.clone();
                let summary = format!(
                    "Portable context handoff from {from} to {new_prov} on thread '{}'",
                    thread.title
                );
                d.events.push(DomainEvent::ContextHandoffCreated {
                    thread_id: thread_id.clone(),
                    from_provider: from.clone(),
                    to_provider: new_prov.clone(),
                    summary: summary.clone(),
                });
                d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: thread_id.clone(),
                    run_id: run_id.clone(),
                    ordinal,
                    created_at_ms: now_ms,
                    updated_at_ms: now_ms,
                    kind: TurnItemKind::Handoff {
                        from_provider: from,
                        to_provider: new_prov.clone(),
                        summary: summary.clone(),
                        from_model: previous_model.clone(),
                        to_model: next_model.clone(),
                    },
                }));
                ordinal += 1;
                handoff_context = Some(summary);
                thread.provider_instance_id = new_prov;
                thread.provider_session_id = None;
            }

            if let Some(m) = model_id
                && m != "Default"
                && !m.is_empty()
            {
                thread.model_id = Some(m);
            }
            if let Some(rm) = runtime_mode {
                thread.runtime_mode = rm;
            }
            if let Some(im) = interaction_mode {
                thread.interaction_mode = im;
            }
            // Active work automatically un-settles & unsnoozes a thread (T3 #53965).
            thread.settled_at_ms = None;
            // Real activity clears a manual "keep active" pin (T3 settledOverride "active").
            thread.user_unsettled_at_ms = None;
            thread.snoozed_until_ms = None;
            thread.run_state = RunState::Starting {
                run_id: run_id.clone(),
                phase: "launching".into(),
                turn_started: false,
                cancel_requested: false,
                started_at_ms: now_ms,
            };
            thread.updated_at_ms = now_ms;

            // "Retry" of a failed turn runs the message already in the timeline again: no second
            // copy of it (see `RETRY_ATTRIBUTION`).
            let is_retry = sender
                .as_ref()
                .is_some_and(|s| s.attribution == RETRY_ATTRIBUTION);
            d.events.push(DomainEvent::ThreadUpserted(thread.clone()));
            if !is_retry {
                d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: thread_id.clone(),
                    run_id: run_id.clone(),
                    ordinal,
                    created_at_ms: now_ms,
                    updated_at_ms: now_ms,
                    kind: TurnItemKind::UserMessage {
                        text: text.clone(),
                        attachments: attachments.clone(),
                        is_steer: false,
                        sender,
                    },
                }));
                ordinal += 1;
            }
            if let Some(kind) = model_switch {
                d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: thread_id.clone(),
                    run_id: run_id.clone(),
                    ordinal,
                    created_at_ms: now_ms,
                    updated_at_ms: now_ms,
                    kind,
                }));
            }
            d.effects.push(OutboxEffect::StartProviderTurn {
                model_options,
                thread_id,
                run_id,
                provider_instance_id: thread.provider_instance_id,
                model_id: thread.model_id,
                provider_session_id: thread.provider_session_id,
                runtime_mode: thread.runtime_mode,
                interaction_mode: thread.interaction_mode,
                text,
                attachments,
                handoff_context,
            });
            Ok(d)
        }

        OrchestrationCommand::QueueTurn {
            thread_id,
            run_id,
            text,
            attachments,
            sender,
        } => {
            if text.trim().is_empty() && attachments.is_empty() {
                return Err(OrchestratorError::EmptyTurn);
            }
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;

            // If thread is idle/settled/finished, execute immediately via SendTurn logic.
            let is_idle = matches!(
                thread.run_state,
                RunState::Idle
                    | RunState::Completed { .. }
                    | RunState::Cancelled { .. }
                    | RunState::Failed { .. }
            );
            if is_idle {
                return decide(
                    state,
                    OrchestrationCommand::SendTurn {
                        sender,
                        model_options: None,
                        thread_id,
                        run_id,
                        text,
                        attachments,
                        model_id: None,
                        provider_instance_id: None,
                        runtime_mode: None,
                        interaction_mode: None,
                    },
                    now_ms,
                );
            }

            thread.queued_turns += 1;
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::TurnQueued {
                thread_id,
                queued: QueuedTurn {
                    run_id,
                    text,
                    attachments,
                    queued_at_ms: now_ms,
                    sender,
                    provider_instance_id: None,
                    model_id: None,
                },
                front: false,
            });
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::SteerRun {
            thread_id,
            steer_id,
            text,
            decline_pending_request,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let ordinal = *state.next_ordinal.get(&thread_id).unwrap_or(&2);
            let mut d = Decision::new(Some(thread_id.clone()));

            let entry = SteerEntry {
                steer_id: steer_id.clone(),
                text: text.clone(),
                created_at_ms: now_ms,
                delivered_at_ms: None,
            };

            match &mut thread.run_state {
                RunState::Running {
                    run_id,
                    pending_steers,
                    ..
                } => {
                    let rid = run_id.clone();
                    pending_steers.push(entry);
                    d.effects.push(OutboxEffect::DeliverSteer {
                        thread_id: thread_id.clone(),
                        run_id: rid.clone(),
                        steer_id,
                        text: text.clone(),
                    });
                    d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                        thread_id: thread_id.clone(),
                        run_id: rid,
                        ordinal,
                        created_at_ms: now_ms,
                        updated_at_ms: now_ms,
                        kind: TurnItemKind::UserMessage {
                            text,
                            attachments: vec![],
                            is_steer: true,
                            sender: None,
                        },
                    }));
                }
                RunState::AwaitingInput {
                    run_id,
                    request_id,
                    queued_steers,
                    ..
                } => {
                    let rid = run_id.clone();
                    let req = request_id.clone();
                    if decline_pending_request {
                        // Steers queued earlier go out now; another open request of the run
                        // keeps it waiting.
                        after_request_answered(state, &mut thread, &req, &rid, &mut d);
                        // T3 approval feedback: the message declines the request, so the card shows
                        // it as denied with this text, as a Decline from the card would.
                        if let Some(mut req_item) = state.open_requests.get(&req).cloned() {
                            let changed = match &mut req_item.kind {
                                TurnItemKind::ApprovalRequest { decision: dec, .. } => {
                                    *dec = Some(ApprovalDecision::Deny {
                                        feedback: Some(text.clone()),
                                    });
                                    true
                                }
                                // A question answered by a message: the card closes with it.
                                TurnItemKind::UserInputRequest { answer, .. }
                                    if answer.is_none() =>
                                {
                                    *answer = Some(text.clone());
                                    true
                                }
                                _ => false,
                            };
                            if changed {
                                req_item.updated_at_ms = now_ms;
                                d.events.push(DomainEvent::TurnItemUpserted(req_item));
                            }
                        }
                        d.effects.push(OutboxEffect::ResolveProviderRequest {
                            thread_id: thread_id.clone(),
                            request_id: req,
                            approved: false,
                            text: Some(text.clone()),
                            answers: Default::default(),
                        });
                    } else {
                        queued_steers.push(entry);
                    }
                    d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                        thread_id: thread_id.clone(),
                        run_id: rid,
                        ordinal,
                        created_at_ms: now_ms,
                        updated_at_ms: now_ms,
                        kind: TurnItemKind::UserMessage {
                            text,
                            attachments: vec![],
                            is_steer: true,
                            sender: None,
                        },
                    }));
                }
                _ => return Err(OrchestratorError::CannotSteer("not_running")),
            }

            thread.updated_at_ms = now_ms;
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::CancelRun { thread_id, reason } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let ordinal = *state.next_ordinal.get(&thread_id).unwrap_or(&2);
            let mut d = Decision::new(Some(thread_id.clone()));

            let run_id = match &mut thread.run_state {
                // The provider has not confirmed the turn yet: it may never do so (a CLI stuck
                // at launch). The run ends now; a `ProviderTurnStarted` that still comes for it
                // cancels the late process (see that arm).
                RunState::Starting { run_id, .. } => {
                    let rid = run_id.clone();
                    thread.pending_approvals = 0;
                    thread.run_state = RunState::Cancelled {
                        run_id: rid.clone(),
                    };
                    d.effects.push(OutboxEffect::CancelProviderTurn {
                        thread_id: thread_id.clone(),
                        run_id: rid.clone(),
                    });
                    rid
                }
                // The provider finished; only the checkpoint capture is left, and it may hang.
                // A `CheckpointCaptured` that still comes records the checkpoint (see that arm).
                RunState::AwaitingCheckpoint { run_id, .. } => {
                    let rid = run_id.clone();
                    thread.pending_approvals = 0;
                    thread.run_state = RunState::Cancelled {
                        run_id: rid.clone(),
                    };
                    rid
                }
                RunState::Running { run_id, .. }
                | RunState::AwaitingInput { run_id, .. }
                | RunState::Compacting { run_id, .. } => {
                    let rid = run_id.clone();
                    thread.pending_approvals = 0;
                    thread.run_state = RunState::Cancelled {
                        run_id: rid.clone(),
                    };
                    d.effects.push(OutboxEffect::CancelProviderTurn {
                        thread_id: thread_id.clone(),
                        run_id: rid.clone(),
                    });
                    rid
                }
                // No provider process is left: the run just ends, and no auto-resume (a bot's
                // or the usage-limit ticker's) picks it up again.
                RunState::PausedUsageLimit { run_id, .. } => {
                    let rid = run_id.clone();
                    thread.pending_approvals = 0;
                    thread.run_state = RunState::Cancelled {
                        run_id: rid.clone(),
                    };
                    rid
                }
                _ => return Ok(d),
            };

            thread.updated_at_ms = now_ms;
            d.events.push(DomainEvent::ThreadUpserted(thread));
            close_run_requests(state, &thread_id, &run_id, now_ms, &mut d);
            d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id,
                run_id,
                ordinal,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::RunInterruptRequest { reason },
            }));
            Ok(d)
        }

        OrchestrationCommand::ProviderTurnStarted { thread_id, run_id } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let mut d = Decision::new(Some(thread_id.clone()));

            // The process of a run stopped before it confirmed its start: stop it now.
            if matches!(&thread.run_state, RunState::Cancelled { run_id: r } if *r == run_id) {
                d.effects
                    .push(OutboxEffect::CancelProviderTurn { thread_id, run_id });
                return Ok(d);
            }
            if let RunState::Starting {
                run_id: ref current,
                cancel_requested,
                started_at_ms,
                ..
            } = thread.run_state
                && *current == run_id
            {
                // `cancel_requested`: a Stop recorded by an older daemon, before Stop ended a
                // starting run at once.
                if cancel_requested {
                    thread.run_state = RunState::Cancelled {
                        run_id: run_id.clone(),
                    };
                    d.effects
                        .push(OutboxEffect::CancelProviderTurn { thread_id, run_id });
                } else {
                    thread.run_state = RunState::Running {
                        run_id,
                        started_at_ms,
                        pending_steers: vec![],
                    };
                }
                thread.updated_at_ms = now_ms;
                d.events.push(DomainEvent::ThreadUpserted(thread));
            }
            Ok(d)
        }

        OrchestrationCommand::ProviderSteerDelivered {
            thread_id,
            steer_id,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let mut d = Decision::new(Some(thread_id));
            if let RunState::Running { pending_steers, .. } = &mut thread.run_state {
                for s in pending_steers.iter_mut() {
                    if s.steer_id == steer_id {
                        s.delivered_at_ms = Some(now_ms);
                    }
                }
                thread.updated_at_ms = now_ms;
                d.events.push(DomainEvent::ThreadUpserted(thread));
            }
            Ok(d)
        }

        OrchestrationCommand::SteerUndelivered {
            thread_id,
            steer_id,
            text,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let mut d = Decision::new(Some(thread_id.clone()));
            let steers = match &mut thread.run_state {
                RunState::Running { pending_steers, .. } => Some(pending_steers),
                RunState::AwaitingInput { queued_steers, .. } => Some(queued_steers),
                _ => None,
            };
            let mut steer_text = text;
            if let Some(steers) = steers
                && let Some(pos) = steers.iter().position(|s| s.steer_id == steer_id)
            {
                if steers[pos].delivered_at_ms.is_some() {
                    return Ok(d);
                }
                steer_text = steers.remove(pos).text;
            }
            if steer_text.trim().is_empty() {
                return Ok(d);
            }
            let run_id = format!("run_{}", uuid::Uuid::now_v7().simple());
            thread.queued_turns += 1;
            thread.updated_at_ms = now_ms;
            let idle = matches!(
                thread.run_state,
                RunState::Idle
                    | RunState::Completed { .. }
                    | RunState::Cancelled { .. }
                    | RunState::Failed { .. }
            );
            d.events.push(DomainEvent::TurnQueued {
                thread_id: thread_id.clone(),
                queued: QueuedTurn {
                    run_id,
                    text: steer_text,
                    attachments: vec![],
                    queued_at_ms: now_ms,
                    // The steer already shows in the timeline: the turn adds no second copy.
                    sender: Some(fondation_protocol::QueuedSender {
                        attribution: RETRY_ATTRIBUTION.into(),
                        label: None,
                        thread_id: None,
                        task_id: None,
                    }),
                    provider_instance_id: None,
                    model_id: None,
                },
                front: true,
            });
            d.events.push(DomainEvent::ThreadUpserted(thread));
            // Nothing runs: the queue drains now instead of waiting for a turn end.
            if idle {
                d.effects.push(OutboxEffect::DrainTurnQueue { thread_id });
            }
            Ok(d)
        }

        OrchestrationCommand::ProviderItemUpserted { item } => {
            let mut d = Decision::new(Some(item.thread_id.clone()));
            // A process that outlived its Stop (or its failure) keeps streaming for a moment:
            // rows that would show the run still working are dropped, rows that close what was
            // cut (final text, exit code, stopped tool) stay.
            let stale = state.threads.get(&item.thread_id).is_some_and(|t| {
                !item.run_id.is_empty()
                    && matches!(&t.run_state,
                        RunState::Cancelled { run_id } | RunState::Failed { run_id, .. }
                            if *run_id == item.run_id)
                    && shows_live_work(&item.kind)
            });
            if !stale {
                d.events.push(DomainEvent::TurnItemUpserted(item));
            }
            Ok(d)
        }

        OrchestrationCommand::ProviderRequestOpened {
            thread_id,
            run_id,
            item,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let req_id = request_id_of(&item.kind)
                .map(str::to_string)
                .unwrap_or_else(|| item.id.clone());
            let mut d = Decision::new(Some(thread_id.clone()));
            if !is_live_run(&thread.run_state, &run_id) {
                if run_id != STANDALONE_REQUEST_RUN_ID {
                    // A request of a stopped, failed or replaced run: it would reopen
                    // `AwaitingInput` over the new run. The asking side is told no.
                    d.effects.push(OutboxEffect::ResolveProviderRequest {
                        thread_id,
                        request_id: req_id,
                        approved: false,
                        text: None,
                        answers: Default::default(),
                    });
                    return Ok(d);
                }
                // A card asked outside any turn: shown and counted, the run state stays.
                thread.pending_approvals += 1;
                thread.pending_request_kind = Some(request_kind_name(&item.kind).into());
                thread.updated_at_ms = now_ms;
                d.events.push(DomainEvent::ThreadUpserted(thread));
                d.events.push(DomainEvent::TurnItemUpserted(item));
                return Ok(d);
            }
            thread.pending_approvals += 1;
            thread.run_state = match std::mem::take(&mut thread.run_state) {
                // A second request while the run already waits: the run keeps waiting on the
                // first one and keeps the steers queued meanwhile.
                waiting @ RunState::AwaitingInput { .. } => waiting,
                other => {
                    let started = match other {
                        RunState::Running { started_at_ms, .. }
                        | RunState::Starting { started_at_ms, .. } => started_at_ms,
                        _ => now_ms,
                    };
                    thread.pending_request_kind = Some(request_kind_name(&item.kind).into());
                    // Steers sent while running already have their `DeliverSteer` in flight.
                    RunState::AwaitingInput {
                        run_id,
                        request_id: req_id,
                        started_at_ms: started,
                        queued_steers: vec![],
                    }
                }
            };
            thread.updated_at_ms = now_ms;

            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.events.push(DomainEvent::TurnItemUpserted(item));
            Ok(d)
        }

        OrchestrationCommand::RespondApproval {
            thread_id,
            request_id,
            decision,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let mut d = Decision::new(Some(thread_id.clone()));

            let (approved, feedback) = match &decision {
                ApprovalDecision::ApproveOnce => (true, None),
                // Adapters that can remember a tool for the session read this marker.
                ApprovalDecision::ApproveSession => (
                    true,
                    Some(fondation_protocol::APPROVE_SESSION_TEXT.to_string()),
                ),
                ApprovalDecision::Deny { feedback } => (false, feedback.clone()),
            };

            let mut req_item = open_request(state, &thread_id, &request_id)?.clone();
            let TurnItemKind::ApprovalRequest {
                decision: ref mut dec,
                ..
            } = req_item.kind
            else {
                return Err(OrchestratorError::PendingRequestNotFound(request_id));
            };
            *dec = Some(decision);
            req_item.updated_at_ms = now_ms;
            after_request_answered(state, &mut thread, &request_id, &req_item.run_id, &mut d);
            d.events.push(DomainEvent::TurnItemUpserted(req_item));

            thread.updated_at_ms = now_ms;
            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.effects.push(OutboxEffect::ResolveProviderRequest {
                thread_id,
                request_id,
                approved,
                text: feedback,
                answers: Default::default(),
            });
            Ok(d)
        }

        OrchestrationCommand::DismissUserInput {
            thread_id,
            request_id,
        } => {
            // T3 "Dismiss without answering": only a dismissible request closes without answers.
            let dismissible = matches!(
                state.open_requests.get(&request_id).map(|i| &i.kind),
                Some(TurnItemKind::UserInputRequest {
                    dismissible: true,
                    ..
                })
            );
            if !state.open_requests.contains_key(&request_id) {
                return Err(OrchestratorError::PendingRequestNotFound(request_id));
            }
            if !dismissible {
                return Err(OrchestratorError::InvalidAnswer(
                    "this question cannot be dismissed".into(),
                ));
            }
            decide(
                state,
                OrchestrationCommand::RespondUserInput {
                    thread_id,
                    request_id,
                    answer: USER_INPUT_DISMISSED.into(),
                    attachments: vec![],
                    answers: Default::default(),
                },
                now_ms,
            )
        }

        OrchestrationCommand::RespondUserInput {
            thread_id,
            request_id,
            answer,
            attachments,
            answers,
        } => {
            // [wave19] T3 UserInputAttachments: at most PROVIDER_SEND_TURN_MAX_ATTACHMENTS files.
            if attachments.len() > fondation_protocol::USER_INPUT_MAX_ATTACHMENTS {
                return Err(OrchestratorError::TooManyAttachments);
            }
            // A question already answered, dismissed or closed with its turn takes no answer.
            if !matches!(
                open_request(state, &thread_id, &request_id)?.kind,
                TurnItemKind::UserInputRequest { answer: None, .. }
            ) {
                return Err(OrchestratorError::PendingRequestNotFound(request_id));
            }
            // T3 `answers`: a request with several questions is answered by question id, checked
            // like `buildPendingUserInputAnswers`; the agent reads one block per question.
            let questions = match state.open_requests.get(&request_id).map(|i| &i.kind) {
                Some(TurnItemKind::UserInputRequest { questions, .. }) => questions.clone(),
                _ => vec![],
            };
            let answer = if questions.is_empty() || answer == USER_INPUT_DISMISSED {
                answer
            } else {
                fondation_protocol::validate_user_input_answers(&questions, &answers)
                    .map_err(|e| OrchestratorError::InvalidAnswer(e.to_string()))?;
                fondation_protocol::format_user_input_answers(&questions, &answers)
            };
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let mut d = Decision::new(Some(thread_id.clone()));

            let mut req_item = open_request(state, &thread_id, &request_id)?.clone();
            if let TurnItemKind::UserInputRequest {
                answer: ref mut ans,
                ref mut answer_attachments,
                answers: ref mut kept_answers,
                ..
            } = req_item.kind
            {
                *ans = Some(answer.clone());
                *answer_attachments = attachments.clone();
                *kept_answers = answers.clone();
            }
            req_item.updated_at_ms = now_ms;
            after_request_answered(state, &mut thread, &request_id, &req_item.run_id, &mut d);
            d.events.push(DomainEvent::TurnItemUpserted(req_item));

            thread.updated_at_ms = now_ms;
            d.events.push(DomainEvent::ThreadUpserted(thread));
            // Adapters that hand the provider structured answers (Claude `AskUserQuestion`)
            // read them by question id; `text` stays the formatted answer for the others.
            let provider_answers = answers;
            // [wave19] The agent reads the attached files' names with the answer.
            let text = if attachments.is_empty() {
                answer
            } else {
                let names: Vec<String> = attachments
                    .iter()
                    .map(|a| {
                        format!(
                            "- {} ({}, {} bytes, asset {})",
                            a.filename, a.mime, a.size_bytes, a.hash_blake3
                        )
                    })
                    .collect();
                format!("{answer}\n\nAttached files:\n{}", names.join("\n"))
            };
            d.effects.push(OutboxEffect::ResolveProviderRequest {
                thread_id,
                request_id,
                approved: true,
                text: Some(text),
                answers: provider_answers,
            });
            Ok(d)
        }

        OrchestrationCommand::RespondSecret {
            thread_id,
            request_id,
            delivered_via,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let mut d = Decision::new(Some(thread_id.clone()));
            let mut req_item = open_request(state, &thread_id, &request_id)?.clone();
            let TurnItemKind::SecretRequest {
                answered: ref mut ans,
                ..
            } = req_item.kind
            else {
                return Err(OrchestratorError::PendingRequestNotFound(request_id));
            };
            *ans = true;
            req_item.updated_at_ms = now_ms;
            after_request_answered(state, &mut thread, &request_id, &req_item.run_id, &mut d);
            d.events.push(DomainEvent::TurnItemUpserted(req_item));
            thread.updated_at_ms = now_ms;
            d.events.push(DomainEvent::ThreadUpserted(thread));
            // "declined" (T3 Decline) : la demande est refusée, sans valeur.
            let approved = delivered_via != "declined";
            d.effects.push(OutboxEffect::ResolveProviderRequest {
                thread_id,
                request_id,
                approved,
                text: approved.then_some(delivered_via),
                answers: Default::default(),
            });
            Ok(d)
        }

        OrchestrationCommand::RespondFeedback {
            thread_id,
            request_id,
            response,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let mut d = Decision::new(Some(thread_id.clone()));
            let mut req_item = open_request(state, &thread_id, &request_id)?.clone();
            let TurnItemKind::FeedbackRequest {
                response: ref mut resp,
                ..
            } = req_item.kind
            else {
                return Err(OrchestratorError::PendingRequestNotFound(request_id));
            };
            *resp = Some(response.clone());
            req_item.updated_at_ms = now_ms;
            after_request_answered(state, &mut thread, &request_id, &req_item.run_id, &mut d);
            d.events.push(DomainEvent::TurnItemUpserted(req_item));
            thread.updated_at_ms = now_ms;
            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.effects.push(OutboxEffect::ResolveProviderRequest {
                thread_id,
                request_id,
                approved: true,
                text: Some(response),
                answers: Default::default(),
            });
            Ok(d)
        }

        OrchestrationCommand::ApprovePlan {
            thread_id,
            item_id,
            approved,
            feedback,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let mut plan_item = state
                .plan_items
                .get(&item_id)
                .cloned()
                .ok_or(OrchestratorError::PlanItemNotFound(item_id))?;

            if let TurnItemKind::ProposedPlan {
                approved: ref mut app,
                ..
            } = plan_item.kind
            {
                *app = Some(approved);
                plan_item.updated_at_ms = now_ms;
            }
            if approved {
                thread.interaction_mode = InteractionMode::Default;
            }
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::TurnItemUpserted(plan_item));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            if let Some(fb) = feedback
                && !fb.trim().is_empty()
            {
                let ordinal = *state.next_ordinal.get(&thread_id).unwrap_or(&2);
                d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id,
                    run_id: "plan_feedback".into(),
                    ordinal,
                    created_at_ms: now_ms,
                    updated_at_ms: now_ms,
                    kind: TurnItemKind::SystemNotice {
                        level: "info".into(),
                        message: format!(
                            "Plan {}: {fb}",
                            if approved { "approved" } else { "rejected" }
                        ),
                    },
                }));
            }
            Ok(d)
        }

        OrchestrationCommand::TriggerCompaction {
            thread_id,
            fork_session_id,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            // A compaction over a live turn would let a second CLI start on the same session.
            if let Some(busy) = revert_busy_reason(&thread.run_state) {
                return Err(OrchestratorError::ThreadBusy(busy));
            }
            let run_id = format!("cmp_{}", uuid::Uuid::now_v7().simple());
            let resume_state = std::mem::take(&mut thread.run_state);
            thread.run_state = RunState::Compacting {
                run_id,
                fork_session_id: fork_session_id.clone(),
                started_at_ms: now_ms,
                resume_state: Some(Box::new(resume_state)),
            };
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.effects.push(OutboxEffect::RunCompaction {
                thread_id,
                fork_session_id,
            });
            Ok(d)
        }

        OrchestrationCommand::CompactionCompleted {
            thread_id,
            tokens_before,
            tokens_after,
            background_fork,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let Some(resume) = end_compaction(&thread.run_state) else {
                // Late report: the compaction was stopped, failed or never started.
                return Ok(Decision::new(Some(thread_id)));
            };
            let ordinal = *state.next_ordinal.get(&thread_id).unwrap_or(&2);
            thread.run_state = resume;
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id,
                run_id: "compaction".into(),
                ordinal,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::Compaction {
                    tokens_before,
                    tokens_after,
                    background_fork,
                },
            }));
            Ok(d)
        }

        OrchestrationCommand::CompactionFailed { thread_id, message } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let Some(resume) = end_compaction(&thread.run_state) else {
                return Ok(Decision::new(Some(thread_id)));
            };
            let ordinal = *state.next_ordinal.get(&thread_id).unwrap_or(&2);
            thread.run_state = resume;
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id,
                run_id: "compaction".into(),
                ordinal,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::SystemNotice {
                    level: "warning".into(),
                    message: if message.trim().is_empty() {
                        "Context compaction failed.".into()
                    } else {
                        format!("Context compaction failed: {message}")
                    },
                },
            }));
            Ok(d)
        }

        OrchestrationCommand::DelegateSubagent {
            parent_thread_id,
            child_thread_id,
            role,
            prompt,
            provider_instance_id,
            model_id,
            use_worktree,
        } => {
            let parent = state
                .threads
                .get(&parent_thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(parent_thread_id.clone()))?;
            let project = state
                .projects
                .get(&parent.project_id)
                .ok_or_else(|| OrchestratorError::ProjectNotFound(parent.project_id.clone()))?;
            let parent_ord = *state.next_ordinal.get(&parent_thread_id).unwrap_or(&2);
            let run_id = format!("run_{}", uuid::Uuid::now_v7().simple());

            let child = ThreadSummary {
                id: child_thread_id.clone(),
                project_id: parent.project_id.clone(),
                parent_thread_id: Some(parent_thread_id.clone()),
                link_origin: Some("delegate".into()),
                title: format!("[{role}] {}", prompt.chars().take(42).collect::<String>()),
                branch: parent.branch.clone(),
                worktree_path: if use_worktree {
                    None
                } else {
                    parent.worktree_path.clone()
                },
                provider_instance_id: provider_instance_id.clone(),
                model_id: model_id.clone(),
                provider_session_id: None,
                runtime_mode: parent.runtime_mode,
                interaction_mode: InteractionMode::Default,
                run_state: RunState::Starting {
                    run_id: run_id.clone(),
                    phase: "launching".into(),
                    turn_started: false,
                    cancel_requested: false,
                    started_at_ms: now_ms,
                },
                settled_at_ms: None,
                snoozed_until_ms: None,
                pinned: false,
                group_name: Some("subagents".into()),
                is_side_chat: false,
                queued_turns: 0,
                pin_order: None,
                active_order: None,
                auto_settle_disabled_at_ms: None,
                user_unsettled_at_ms: None,
                archived_at_ms: None,
                last_seq: 0,
                pending_approvals: 0,
                pending_request_kind: None,
                diff_added: 0,
                diff_removed: 0,
                updated_at_ms: now_ms,
            };

            // [threads-B] The card belongs to the parent's active turn (T3 groups a turn's subagents and
            // shows "N agents" on its fold); a parent at rest gets the child's run id.
            let card_run_id = match &parent.run_state {
                RunState::Starting { run_id, .. }
                | RunState::Running { run_id, .. }
                | RunState::AwaitingInput { run_id, .. }
                | RunState::Compacting { run_id, .. }
                | RunState::AwaitingCheckpoint { run_id, .. } => run_id.clone(),
                _ => run_id.clone(),
            };
            let subagent_card = TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: parent_thread_id.clone(),
                run_id: card_run_id,
                ordinal: parent_ord,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::Subagent {
                    subagent_id: child_thread_id.clone(),
                    role,
                    child_thread_id: Some(child_thread_id.clone()),
                    status: "running".into(),
                },
            };

            let child_user = TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: child_thread_id.clone(),
                run_id: run_id.clone(),
                ordinal: 1,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::UserMessage {
                    text: prompt.clone(),
                    attachments: vec![],
                    is_steer: false,
                    sender: None,
                },
            };

            let mut d = Decision::new(Some(child_thread_id.clone()));
            d.events.push(DomainEvent::ThreadUpserted(child));
            d.events.push(DomainEvent::TurnItemUpserted(subagent_card));
            d.events.push(DomainEvent::TurnItemUpserted(child_user));
            if use_worktree {
                d.effects.push(OutboxEffect::EnsureWorktree {
                    thread_id: child_thread_id.clone(),
                    project_root: project.root_path.clone(),
                    base_branch: parent.branch,
                });
            }
            d.effects.push(OutboxEffect::StartProviderTurn {
                model_options: None,
                thread_id: child_thread_id,
                run_id,
                provider_instance_id,
                model_id,
                provider_session_id: None,
                runtime_mode: parent.runtime_mode,
                interaction_mode: InteractionMode::Default,
                text: prompt,
                attachments: vec![],
                handoff_context: None,
            });
            Ok(d)
        }

        OrchestrationCommand::ProviderTurnCompleted { thread_id, run_id } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            if is_stale_terminal_report(&thread.run_state, &run_id, false) {
                return Ok(Decision::new(Some(thread_id)));
            }
            let started = match thread.run_state {
                RunState::Running { started_at_ms, .. }
                | RunState::Starting { started_at_ms, .. }
                | RunState::AwaitingInput { started_at_ms, .. }
                // A completion replayed after a restart keeps the turn's real start.
                | RunState::AwaitingCheckpoint { started_at_ms, .. } => started_at_ms,
                _ => now_ms,
            };
            thread.pending_approvals = 0;
            thread.run_state = RunState::AwaitingCheckpoint {
                run_id: run_id.clone(),
                started_at_ms: started,
                provider_completed_at_ms: now_ms,
                queued_commands: vec![],
            };
            thread.updated_at_ms = now_ms;

            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            // A request the provider never got an answer to cannot be answered any more.
            close_run_requests(state, &thread_id, &run_id, now_ms, &mut d);
            d.effects
                .push(OutboxEffect::CaptureCheckpoint { thread_id, run_id });
            Ok(d)
        }

        OrchestrationCommand::CheckpointCaptured {
            thread_id,
            run_id,
            checkpoint_id,
            git_ref,
            added,
            removed,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let ordinal = *state.next_ordinal.get(&thread_id).unwrap_or(&2);
            let duration_ms = match &thread.run_state {
                RunState::AwaitingCheckpoint {
                    run_id: r,
                    started_at_ms,
                    provider_completed_at_ms,
                    ..
                } if *r == run_id => (provider_completed_at_ms - started_at_ms).max(0) as u64,
                // Stopped while the capture ran: the checkpoint is still recorded (the turn's
                // files changed) and the run stays stopped.
                RunState::Cancelled { run_id: r } if *r == run_id => 0,
                // A capture of a run that is not waiting for it (a replaced run, a duplicate).
                _ => return Ok(Decision::new(Some(thread_id))),
            };
            let stopped = matches!(thread.run_state, RunState::Cancelled { .. });
            thread.diff_added = added;
            thread.diff_removed = removed;
            if !stopped {
                thread.run_state = RunState::Completed {
                    run_id: run_id.clone(),
                    duration_ms,
                };
            }
            thread.updated_at_ms = now_ms;
            let has_queued = thread.queued_turns > 0
                || state
                    .queued_turns
                    .get(&thread_id)
                    .map(|q| !q.is_empty())
                    .unwrap_or(false);

            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: thread_id.clone(),
                run_id,
                ordinal,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::Checkpoint {
                    checkpoint_id,
                    git_ref,
                    added,
                    removed,
                },
            }));
            if has_queued && !stopped {
                d.effects.push(OutboxEffect::DrainTurnQueue { thread_id });
            }
            Ok(d)
        }

        OrchestrationCommand::ProviderUsageLimited {
            thread_id,
            run_id,
            reset_at_ms,
            auto_resume,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            // Only the live run, or the same run already paused (auto-resume changed), pauses.
            let same_pause = matches!(&thread.run_state,
                RunState::PausedUsageLimit { run_id: r, .. } if *r == run_id);
            if !same_pause && !is_live_run(&thread.run_state, &run_id) {
                return Ok(Decision::new(Some(thread_id)));
            }
            let delivered = match &thread.run_state {
                RunState::Running { pending_steers, .. } => pending_steers
                    .iter()
                    .filter(|s| s.delivered_at_ms.is_some())
                    .map(|s| s.steer_id.clone())
                    .collect(),
                // Re-dispatched to change auto-resume: keep what the first pause recorded.
                RunState::PausedUsageLimit {
                    run_id: prev,
                    delivered_steers,
                    ..
                } if *prev == run_id => delivered_steers.clone(),
                _ => vec![],
            };
            // First pause of this run: a work-log row (T3 usage_limit failure, "Usage limit reached").
            let first_pause = !matches!(&thread.run_state, RunState::PausedUsageLimit { run_id: prev, .. } if *prev == run_id);
            let limit_item = first_pause.then(|| TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: thread_id.clone(),
                run_id: run_id.clone(),
                ordinal: *state.next_ordinal.get(&thread_id).unwrap_or(&2),
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::Error {
                    code: "usage_limit".into(),
                    message: "Usage limit reached".into(),
                    reset_at_ms: (reset_at_ms > 0).then_some(reset_at_ms),
                    verification_url: None,
                    detail: None,
                    provider_instance_id: Some(thread.provider_instance_id.clone()),
                },
            });
            thread.run_state = RunState::PausedUsageLimit {
                run_id,
                reset_at_ms,
                auto_resume,
                snoozed: false,
                delivered_steers: delivered,
            };
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            if let Some(item) = limit_item {
                d.events.push(DomainEvent::TurnItemUpserted(item));
            }
            Ok(d)
        }

        OrchestrationCommand::ProviderTurnFailed {
            thread_id,
            run_id,
            code,
            message,
            detail,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            if is_stale_terminal_report(&thread.run_state, &run_id, true) {
                return Ok(Decision::new(Some(thread_id)));
            }
            let ordinal = *state.next_ordinal.get(&thread_id).unwrap_or(&2);
            let pre_turn_cp = state.last_checkpoint_id.get(&thread_id).cloned();
            thread.pending_approvals = 0;
            let provider_instance_id = Some(thread.provider_instance_id.clone());
            thread.run_state = RunState::Failed {
                run_id: run_id.clone(),
                code: code.clone(),
                message: message.clone(),
                pre_turn_checkpoint_id: pre_turn_cp,
            };
            thread.updated_at_ms = now_ms;

            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            close_run_requests(state, &thread_id, &run_id, now_ms, &mut d);
            d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id,
                run_id,
                ordinal,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::Error {
                    verification_url: (code == "provider_verification")
                        .then(|| {
                            message
                                .split_whitespace()
                                .find(|w| w.starts_with("https://"))
                                .map(String::from)
                        })
                        .flatten(),
                    code,
                    message,
                    reset_at_ms: None,
                    detail,
                    provider_instance_id,
                },
            }));
            Ok(d)
        }

        OrchestrationCommand::ReorderThreads {
            section,
            thread_ids,
        } => {
            if section != "pinned" && section != "active" {
                return Err(OrchestratorError::InvalidSection(section));
            }
            let mut d = Decision::new(None);
            for (rank, id) in thread_ids.iter().enumerate() {
                let mut thread = state
                    .threads
                    .get(id)
                    .cloned()
                    .ok_or_else(|| OrchestratorError::ThreadNotFound(id.clone()))?;
                let rank = Some(rank as i64);
                if section == "pinned" {
                    thread.pin_order = rank;
                } else {
                    thread.active_order = rank;
                }
                d.events.push(DomainEvent::ThreadUpserted(thread));
            }
            Ok(d)
        }

        OrchestrationCommand::SetThreadAutoSettle {
            thread_id,
            disabled,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            thread.auto_settle_disabled_at_ms = if disabled { Some(now_ms) } else { None };
            let mut d = Decision::new(Some(thread_id));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::SettleThread { thread_id, settled } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            thread.settled_at_ms = if settled { Some(now_ms) } else { None };
            // T3 `thread.unsettle` reason "user" pins the thread active against auto-settle.
            thread.user_unsettled_at_ms = if settled { None } else { Some(now_ms) };
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::ArchiveThread {
            thread_id,
            archived,
        } => archive_thread(state, thread_id, archived, false, now_ms),

        OrchestrationCommand::ArchiveBotHomeThread { thread_id } => {
            archive_thread(state, thread_id, true, true, now_ms)
        }

        OrchestrationCommand::AutoSettleThread {
            thread_id,
            snapshot_at_ms,
            snapshot_updated_at_ms,
            after_ms,
            merged_at_ms,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            // T3: "Rejects changes since snapshotAt or any explicit settled override".
            if thread.updated_at_ms != snapshot_updated_at_ms {
                return Err(OrchestratorError::AutoSettleRejected(
                    "thread changed since the scan",
                ));
            }
            // Unchanged since the scan, so the scan's verdict at `snapshot_at_ms` still holds.
            match merged_at_ms {
                Some(_) => merge_settle_eligibility(&thread, snapshot_at_ms),
                None => auto_settle_eligibility(&thread, after_ms, snapshot_at_ms),
            }
            .map_err(OrchestratorError::AutoSettleRejected)?;
            // Same event as a manual settle, so every client moves the row to Settled live.
            thread.settled_at_ms = Some(now_ms);
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::RollbackCheckpoint {
            thread_id,
            checkpoint_id,
            provider_can_rollback,
        } => {
            let Some(thread) = state.threads.get(&thread_id) else {
                return Err(OrchestratorError::ThreadNotFound(thread_id));
            };
            if !provider_can_rollback {
                return Err(OrchestratorError::RollbackUnsupportedByProvider);
            }
            // Restoring files under a running agent would mix both states (T3 refuses too).
            if let Some(busy) = revert_busy_reason(&thread.run_state) {
                return Err(OrchestratorError::ThreadBusy(busy));
            }
            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::CheckpointRollbackCommitted {
                thread_id: thread_id.clone(),
                checkpoint_id: checkpoint_id.clone(),
            });
            d.effects.push(OutboxEffect::RestoreCheckpoint {
                thread_id,
                checkpoint_id,
            });
            Ok(d)
        }

        OrchestrationCommand::CheckpointRestored {
            thread_id,
            checkpoint_id: _,
            truncate_from,
            added,
            removed,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            if let Some(busy) = revert_busy_reason(&thread.run_state) {
                return Err(OrchestratorError::ThreadBusy(busy));
            }
            let mut d = Decision::new(Some(thread_id.clone()));
            if let Some(from_ordinal) = truncate_from {
                // Ordinal 1 carries ThreadCreated / Fork: it always stays.
                if from_ordinal < 2 {
                    return Err(OrchestratorError::InvalidOrdinal(from_ordinal));
                }
                d.events.push(DomainEvent::ThreadTruncated {
                    thread_id: thread_id.clone(),
                    from_ordinal,
                });
            }
            // The native session holds the reverted turns: the next turn starts a fresh one.
            thread.provider_session_id = None;
            thread.diff_added = added;
            thread.diff_removed = removed;
            thread.updated_at_ms = now_ms;
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::WorktreeRelocated { from_path, to_path } => {
            let from = from_path.trim_end_matches('/');
            let to = to_path.trim_end_matches('/');
            // An empty path would match every worktree: nothing moves.
            if from.is_empty() || to.is_empty() {
                return Ok(Decision::new(None));
            }
            let mut moved: Vec<ThreadSummary> = state
                .threads
                .values()
                .filter_map(|t| {
                    let wt = t.worktree_path.as_deref()?;
                    let rest = wt.strip_prefix(from)?;
                    if !(rest.is_empty() || rest.starts_with('/')) {
                        return None;
                    }
                    let mut t = t.clone();
                    t.worktree_path = Some(format!("{to}{rest}"));
                    t.provider_session_id = None;
                    t.updated_at_ms = now_ms;
                    Some(t)
                })
                .collect();
            moved.sort_by(|a, b| a.id.cmp(&b.id));
            let mut d = Decision::new(moved.first().map(|t| t.id.clone()));
            d.events
                .extend(moved.into_iter().map(DomainEvent::ThreadUpserted));
            Ok(d)
        }
    }
}

/// `run_id` of a request opened outside any turn (an MCP `secret_request` while no run goes):
/// the card stands alone and never changes the thread's run state.
pub const STANDALONE_REQUEST_RUN_ID: &str = "secret";

/// Whether provider feedback about `run_id` may still change the thread: the run is the thread's
/// current one and its provider process is live (`Starting`, `Running`, `AwaitingInput`). A
/// report about a stopped, failed, finished or replaced run is stale.
pub fn is_live_run(state: &RunState, run_id: &str) -> bool {
    match state {
        RunState::Starting { run_id: r, .. }
        | RunState::Running { run_id: r, .. }
        | RunState::AwaitingInput { run_id: r, .. } => r == run_id,
        _ => false,
    }
}

/// `request_id` of a request card (approval, question, secret, feedback, link, handoff).
fn request_id_of(kind: &TurnItemKind) -> Option<&str> {
    match kind {
        TurnItemKind::ApprovalRequest { request_id, .. }
        | TurnItemKind::UserInputRequest { request_id, .. }
        | TurnItemKind::SecretRequest { request_id, .. }
        | TurnItemKind::FeedbackRequest { request_id, .. }
        | TurnItemKind::LinkRequest { request_id, .. }
        | TurnItemKind::HandoffRequest { request_id, .. } => Some(request_id),
        _ => None,
    }
}

/// `ThreadSummary::pending_request_kind` of a request card.
fn request_kind_name(kind: &TurnItemKind) -> &'static str {
    match kind {
        TurnItemKind::UserInputRequest { .. } => "user_input",
        TurnItemKind::SecretRequest { .. } => "secret",
        TurnItemKind::FeedbackRequest { .. } => "feedback",
        TurnItemKind::LinkRequest { .. } => "link",
        TurnItemKind::HandoffRequest { .. } => "handoff",
        _ => "approval",
    }
}

/// Open request cards of run `run_id` on `thread_id`, oldest first.
fn open_run_requests<'a>(
    state: &'a OrchestratorState,
    thread_id: &str,
    run_id: &str,
) -> Vec<&'a TurnItem> {
    let mut out: Vec<&TurnItem> = state
        .open_requests
        .values()
        .filter(|i| i.thread_id == thread_id && i.run_id == run_id)
        .collect();
    out.sort_by(|a, b| (a.ordinal, &a.id).cmp(&(b.ordinal, &b.id)));
    out
}

/// The open request `request_id` of `thread_id`, or `PendingRequestNotFound` when it is unknown,
/// already answered, closed with its run, or belongs to another thread. An answer to it would
/// show success and reach nothing (and lower the pending count twice).
fn open_request<'a>(
    state: &'a OrchestratorState,
    thread_id: &str,
    request_id: &str,
) -> Result<&'a TurnItem, OrchestratorError> {
    state
        .open_requests
        .get(request_id)
        .filter(|i| i.thread_id == thread_id)
        .ok_or_else(|| OrchestratorError::PendingRequestNotFound(request_id.to_string()))
}

/// `item` closed because its run ended before an answer, in the state each card shows as ended:
/// an approval is denied with `stopped` (as bot cards closed by a stop), a question gets
/// [`fondation_protocol::USER_INPUT_CLOSED`], a secret `cancelled` ("Request ended"), a feedback
/// `decline` ("Not sent"). `None` for anything that is not an open request card.
fn closed_request(item: &TurnItem, now_ms: i64) -> Option<TurnItem> {
    let mut item = item.clone();
    match &mut item.kind {
        TurnItemKind::ApprovalRequest { decision, .. } if decision.is_none() => {
            *decision = Some(ApprovalDecision::Deny {
                feedback: Some("stopped".into()),
            });
        }
        TurnItemKind::UserInputRequest { answer, .. } if answer.is_none() => {
            *answer = Some(fondation_protocol::USER_INPUT_CLOSED.into());
        }
        TurnItemKind::SecretRequest {
            answered, status, ..
        } if !*answered => {
            *answered = true;
            *status = "cancelled".into();
        }
        TurnItemKind::FeedbackRequest { response, .. } if response.is_none() => {
            *response = Some("decline".into());
        }
        _ => return None,
    }
    item.updated_at_ms = now_ms;
    Some(item)
}

/// Closes every open request card of run `run_id` on `thread_id` (the run was stopped, failed or
/// finished): each card shows it ended and the asking side (adapter, bot card) is told no.
fn close_run_requests(
    state: &OrchestratorState,
    thread_id: &str,
    run_id: &str,
    now_ms: i64,
    d: &mut Decision,
) {
    for item in open_run_requests(state, thread_id, run_id) {
        let Some(closed) = closed_request(item, now_ms) else {
            continue;
        };
        if let Some(request_id) = request_id_of(&closed.kind) {
            d.effects.push(OutboxEffect::ResolveProviderRequest {
                thread_id: thread_id.to_string(),
                request_id: request_id.to_string(),
                approved: false,
                text: None,
                answers: Default::default(),
            });
        }
        d.events.push(DomainEvent::TurnItemUpserted(closed));
    }
}

/// Thread state once request `answered` (of run `answered_run`) got its answer. The pending count
/// drops by one. While another request of the same run is still open the run keeps waiting on it
/// (two parallel approvals: answering one leaves the other in charge). Otherwise the run goes on
/// and every steer queued while it waited is delivered now.
fn after_request_answered(
    state: &OrchestratorState,
    thread: &mut ThreadSummary,
    answered: &str,
    answered_run: &str,
    d: &mut Decision,
) {
    thread.pending_approvals = thread.pending_approvals.saturating_sub(1);
    let RunState::AwaitingInput {
        run_id,
        request_id,
        started_at_ms,
        queued_steers,
    } = &thread.run_state
    else {
        return;
    };
    // A standalone card answered while a run waits on its own request: the run keeps waiting.
    if answered_run != run_id {
        return;
    }
    let others: Vec<&TurnItem> = open_run_requests(state, &thread.id, run_id)
        .into_iter()
        .filter(|i| request_id_of(&i.kind) != Some(answered))
        .collect();
    if thread.pending_approvals > 0 && !others.is_empty() {
        let next = others
            .iter()
            .find(|i| request_id_of(&i.kind) == Some(request_id.as_str()))
            .unwrap_or(&others[0]);
        let next_id = request_id_of(&next.kind).unwrap_or_default().to_string();
        thread.pending_request_kind = Some(request_kind_name(&next.kind).into());
        thread.run_state = RunState::AwaitingInput {
            run_id: run_id.clone(),
            request_id: next_id,
            started_at_ms: *started_at_ms,
            queued_steers: queued_steers.clone(),
        };
        return;
    }
    // A secret asked outside any turn by an older daemon (rows written before standalone
    // cards): the thread goes back to idle.
    if run_id == STANDALONE_REQUEST_RUN_ID && queued_steers.is_empty() {
        thread.run_state = RunState::Idle;
        return;
    }
    for q in queued_steers {
        d.effects.push(OutboxEffect::DeliverSteer {
            thread_id: thread.id.clone(),
            run_id: run_id.clone(),
            steer_id: q.steer_id.clone(),
            text: q.text.clone(),
        });
    }
    thread.run_state = RunState::Running {
        run_id: run_id.clone(),
        started_at_ms: *started_at_ms,
        pending_steers: queued_steers.clone(),
    };
}

/// Whether a provider item of a stopped or failed run would show that run still working (a reply
/// still streaming, a command without exit code, a tool or subagent still running). Such rows
/// from a process that outlived its Stop are dropped; rows that close what was cut stay.
fn shows_live_work(kind: &TurnItemKind) -> bool {
    match kind {
        TurnItemKind::AssistantMessage { streaming, .. } => *streaming,
        TurnItemKind::Reasoning { duration_ms, .. } => duration_ms.is_none(),
        TurnItemKind::CommandExecution { exit_code, .. } => exit_code.is_none(),
        TurnItemKind::DynamicTool { status, .. } | TurnItemKind::Subagent { status, .. } => {
            matches!(status.as_str(), "running" | "pending" | "in_progress")
        }
        TurnItemKind::ApprovalRequest { decision, .. } => decision.is_none(),
        TurnItemKind::UserInputRequest { answer, .. } => answer.is_none(),
        TurnItemKind::SecretRequest { answered, .. } => !*answered,
        TurnItemKind::FeedbackRequest { response, .. } => response.is_none(),
        _ => false,
    }
}

/// State a thread returns to when its compaction ends, or `None` when it is not compacting (a
/// late or duplicate report, ignored). Rows written before `resume_state` existed go to `Idle`.
fn end_compaction(state: &RunState) -> Option<RunState> {
    match state {
        RunState::Compacting { resume_state, .. } => {
            Some(resume_state.as_deref().cloned().unwrap_or(RunState::Idle))
        }
        _ => None,
    }
}

/// Why a checkpoint revert must wait, or `None` when the thread is at rest.
fn revert_busy_reason(state: &RunState) -> Option<&'static str> {
    match state {
        RunState::Starting { .. } => Some("starting"),
        RunState::Running { .. } => Some("running"),
        RunState::AwaitingInput { .. } => Some("awaiting_input"),
        RunState::Compacting { .. } => Some("compacting"),
        RunState::AwaitingCheckpoint { .. } => Some("awaiting_checkpoint"),
        RunState::Idle
        | RunState::Completed { .. }
        | RunState::Cancelled { .. }
        | RunState::Failed { .. }
        | RunState::PausedUsageLimit { .. } => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_protocol::InteractionMode;

    fn apply(state: &mut OrchestratorState, d: &Decision) {
        for ev in &d.events {
            match ev {
                DomainEvent::ProjectUpserted(p) => {
                    state.projects.insert(p.id.clone(), p.clone());
                }
                DomainEvent::ProjectDeleted { project_id } => {
                    state.projects.remove(project_id);
                }
                DomainEvent::ThreadUpserted(t) => {
                    state.threads.insert(t.id.clone(), t.clone());
                }
                DomainEvent::ThreadDeleted { thread_id } => {
                    state.threads.remove(thread_id);
                }
                DomainEvent::TurnItemUpserted(i) => {
                    let e = state.next_ordinal.entry(i.thread_id.clone()).or_insert(1);
                    if i.ordinal >= *e {
                        *e = i.ordinal + 1;
                    }
                    match &i.kind {
                        // Like `FondationStore::load_orchestrator_state`: open cards only.
                        TurnItemKind::ApprovalRequest {
                            request_id,
                            decision: None,
                            ..
                        }
                        | TurnItemKind::UserInputRequest {
                            request_id,
                            answer: None,
                            ..
                        }
                        | TurnItemKind::SecretRequest {
                            request_id,
                            answered: false,
                            ..
                        }
                        | TurnItemKind::FeedbackRequest {
                            request_id,
                            response: None,
                            ..
                        } => {
                            state.open_requests.insert(request_id.clone(), i.clone());
                        }
                        TurnItemKind::ApprovalRequest { request_id, .. }
                        | TurnItemKind::UserInputRequest { request_id, .. }
                        | TurnItemKind::SecretRequest { request_id, .. }
                        | TurnItemKind::FeedbackRequest { request_id, .. } => {
                            state.open_requests.remove(request_id);
                        }
                        TurnItemKind::ProposedPlan { .. } => {
                            state.plan_items.insert(i.id.clone(), i.clone());
                        }
                        TurnItemKind::Checkpoint { checkpoint_id, .. } => {
                            state
                                .last_checkpoint_id
                                .insert(i.thread_id.clone(), checkpoint_id.clone());
                        }
                        _ => {}
                    }
                }
                DomainEvent::TurnQueued {
                    thread_id,
                    queued,
                    front,
                } => {
                    let q = state.queued_turns.entry(thread_id.clone()).or_default();
                    if *front {
                        q.insert(0, queued.clone());
                    } else {
                        q.push(queued.clone());
                    }
                }
                _ => {}
            }
        }
    }

    fn base_state() -> OrchestratorState {
        let mut s = OrchestratorState::default();
        let d = decide(
            &s,
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "Fondation Ultra".into(),
                root_path: "/tmp/fu".into(),
            },
            1000,
        )
        .unwrap();
        apply(&mut s, &d);
        let d2 = decide(
            &s,
            OrchestrationCommand::CreateThread {
                thread_id: "t1".into(),
                project_id: "p1".into(),
                title: "Build core".into(),
                provider_instance_id: "claude-default".into(),
                model_id: Some("claude-sonnet-4-6".into()),
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
            1001,
        )
        .unwrap();
        apply(&mut s, &d2);
        s
    }

    #[test]
    fn create_thread_records_given_branch_and_empty_means_none() {
        let s = base_state();
        let create = |id: &str, base: Option<&str>| {
            let d = decide(
                &s,
                OrchestrationCommand::CreateThread {
                    thread_id: id.into(),
                    project_id: "p1".into(),
                    title: "t".into(),
                    provider_instance_id: "claude-default".into(),
                    model_id: None,
                    runtime_mode: RuntimeMode::Auto,
                    interaction_mode: InteractionMode::Default,
                    use_worktree: false,
                    base_branch: base.map(str::to_string),
                    parent_thread_id: None,
                    link_origin: None,
                    is_side_chat: false,
                },
                2000,
            )
            .unwrap();
            d.events
                .iter()
                .find_map(|e| match e {
                    DomainEvent::ThreadUpserted(t) => Some(t.branch.clone()),
                    _ => None,
                })
                .unwrap()
        };
        assert_eq!(create("a", Some("master")), Some("master".into()));
        assert_eq!(create("b", Some("")), None);
        assert_eq!(create("c", None), Some("main".into()));
    }

    #[test]
    fn reorder_threads_ranks_a_section_and_auto_settle_opt_out_round_trips() {
        let mut s = base_state();
        let mut t2 = s.threads["t1"].clone();
        t2.id = "t2".into();
        s.threads.insert("t2".into(), t2);
        let d = decide(
            &s,
            OrchestrationCommand::ReorderThreads {
                section: "active".into(),
                thread_ids: vec!["t2".into(), "t1".into()],
            },
            3000,
        )
        .unwrap();
        apply(&mut s, &d);
        assert_eq!(s.threads["t2"].active_order, Some(0));
        assert_eq!(s.threads["t1"].active_order, Some(1));
        assert_eq!(s.threads["t1"].pin_order, None);
        assert!(
            decide(
                &s,
                OrchestrationCommand::ReorderThreads {
                    section: "settled".into(),
                    thread_ids: vec![]
                },
                3001
            )
            .is_err()
        );
        let d = decide(
            &s,
            OrchestrationCommand::SetThreadAutoSettle {
                thread_id: "t1".into(),
                disabled: true,
            },
            3002,
        )
        .unwrap();
        apply(&mut s, &d);
        assert_eq!(s.threads["t1"].auto_settle_disabled_at_ms, Some(3002));
        let d = decide(
            &s,
            OrchestrationCommand::SetThreadAutoSettle {
                thread_id: "t1".into(),
                disabled: false,
            },
            3003,
        )
        .unwrap();
        apply(&mut s, &d);
        assert_eq!(s.threads["t1"].auto_settle_disabled_at_ms, None);
    }

    fn auto_settle(
        s: &OrchestratorState,
        tid: &str,
        after_ms: i64,
        now_ms: i64,
    ) -> Result<Decision, OrchestratorError> {
        let snapshot_updated_at_ms = s.threads[tid].updated_at_ms;
        decide(
            s,
            OrchestrationCommand::AutoSettleThread {
                thread_id: tid.into(),
                snapshot_at_ms: now_ms,
                snapshot_updated_at_ms,
                after_ms,
                merged_at_ms: None,
            },
            now_ms,
        )
    }

    #[test]
    fn auto_settle_settles_an_inactive_thread_with_the_manual_settle_event() {
        let mut s = base_state();
        let updated = s.threads["t1"].updated_at_ms;
        let after = DEFAULT_AUTO_SETTLE_AFTER_DAYS * DAY_MS;
        // One millisecond short of the delay: still active.
        assert_eq!(
            auto_settle(&s, "t1", after, updated + after - 1),
            Err(OrchestratorError::AutoSettleRejected("recently active"))
        );
        let now = updated + after;
        let d = auto_settle(&s, "t1", after, now).unwrap();
        assert!(
            matches!(d.events.as_slice(), [DomainEvent::ThreadUpserted(t)] if t.settled_at_ms == Some(now))
        );
        apply(&mut s, &d);
        assert_eq!(s.threads["t1"].settled_at_ms, Some(now));
        assert_eq!(
            auto_settle(&s, "t1", after, now + 1),
            Err(OrchestratorError::AutoSettleRejected("already settled"))
        );
    }

    #[test]
    fn auto_settle_never_settles_a_thread_set_to_never() {
        let mut s = base_state();
        let d = decide(
            &s,
            OrchestrationCommand::SetThreadAutoSettle {
                thread_id: "t1".into(),
                disabled: true,
            },
            1002,
        )
        .unwrap();
        apply(&mut s, &d);
        assert_eq!(
            auto_settle(&s, "t1", DAY_MS, 1001 + 365 * DAY_MS),
            Err(OrchestratorError::AutoSettleRejected(
                "auto-settle set to Never"
            ))
        );
    }

    /// A bot's home thread is never settled, however long the bot stays idle: deleting the bot
    /// is the only path that archives it. It is recognized by its `bot:` link only: a fork in
    /// `prj_bot_` is an ordinary thread.
    #[test]
    fn auto_settle_never_settles_a_bot_home_thread() {
        let s = base_state();
        let updated = s.threads["t1"].updated_at_ms;
        let eight_days = updated + 8 * DAY_MS;
        let after = DEFAULT_AUTO_SETTLE_AFTER_DAYS * DAY_MS;
        assert!(
            auto_settle(&s, "t1", after, eight_days).is_ok(),
            "plain thread settles"
        );
        let home = |link: Option<&str>, project: &str| {
            let mut s = s.clone();
            let t = s.threads.get_mut("t1").unwrap();
            t.link_origin = link.map(str::to_string);
            t.project_id = project.into();
            s
        };
        let fork = home(Some("fork"), "prj_bot_a");
        assert!(!is_bot_home_thread(&fork.threads["t1"]));
        assert!(
            auto_settle(&fork, "t1", after, eight_days).is_ok(),
            "fork settles"
        );
        for state in [
            home(Some("bot:bot_a"), "prj_bot_a"),
            home(Some("bot:bot_a"), "prj_other"),
        ] {
            assert!(is_bot_home_thread(&state.threads["t1"]));
            assert_eq!(
                auto_settle(&state, "t1", after, eight_days),
                Err(OrchestratorError::AutoSettleRejected("bot home thread"))
            );
        }
    }

    /// Every caller (`/api/dispatch`, MCP `t3_thread_organize`, the CLI) goes through `decide`:
    /// settle and archive of a bot's home thread are refused there. Unsettle and unarchive stay
    /// open, and bot deletion archives through `ArchiveBotHomeThread`.
    #[test]
    fn settle_and_archive_refuse_a_bot_home_thread() {
        let mut s = base_state();
        let t = s.threads.get_mut("t1").unwrap();
        t.link_origin = Some("bot:bot_a".into());
        t.project_id = "prj_bot_a".into();
        let settle = |settled| OrchestrationCommand::SettleThread {
            thread_id: "t1".into(),
            settled,
        };
        let archive = |archived| OrchestrationCommand::ArchiveThread {
            thread_id: "t1".into(),
            archived,
        };
        let refused = Some(OrchestratorError::BotHomeThread);
        assert_eq!(decide(&s, settle(true), 2000).err(), refused);
        assert_eq!(decide(&s, archive(true), 2000).err(), refused);
        assert_eq!(
            OrchestratorError::BotHomeThread.to_string(),
            "A bot's home thread cannot be settled or archived. Delete the bot instead."
        );

        // A home thread settled before the guard: unsettle still works.
        let mut t = s.threads["t1"].clone();
        t.settled_at_ms = Some(1500);
        s.threads.insert("t1".into(), t);
        let d = decide(&s, settle(false), 2100).unwrap();
        apply(&mut s, &d);
        assert_eq!(s.threads["t1"].settled_at_ms, None);

        let d = decide(
            &s,
            OrchestrationCommand::ArchiveBotHomeThread {
                thread_id: "t1".into(),
            },
            3000,
        )
        .unwrap();
        apply(&mut s, &d);
        assert_eq!(s.threads["t1"].archived_at_ms, Some(3000));
        // Its bot is gone: unarchive is refused (R4-m1).
        assert_eq!(
            decide(&s, archive(false), 4000).err(),
            Some(OrchestratorError::DeletedBotHomeThread)
        );
    }

    /// `base_state` plus a bot project `prj_bot_a` and its home thread `home`.
    fn home_state() -> OrchestratorState {
        let mut s = base_state();
        for cmd in [
            OrchestrationCommand::CreateProject {
                project_id: "prj_bot_a".into(),
                name: "Scout".into(),
                root_path: "/tmp/bots/a/work".into(),
            },
            OrchestrationCommand::CreateThread {
                thread_id: "home".into(),
                project_id: "prj_bot_a".into(),
                title: "Scout".into(),
                provider_instance_id: "claude-default".into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: Some("bot:bot_a".into()),
                is_side_chat: false,
            },
        ] {
            let d = decide_for_bot_runtime(&s, cmd, 1500).unwrap();
            apply(&mut s, &d);
        }
        s
    }

    /// "Move to project…": `UpdateThread` with only `project_id`.
    fn move_thread(thread_id: &str, project_id: &str) -> OrchestrationCommand {
        OrchestrationCommand::UpdateThread {
            thread_id: thread_id.into(),
            title: None,
            provider_instance_id: None,
            model_id: None,
            runtime_mode: None,
            interaction_mode: None,
            pinned: None,
            group_name: None,
            project_id: Some(project_id.into()),
        }
    }

    fn archive_home(s: &mut OrchestratorState) {
        let cmd = OrchestrationCommand::ArchiveBotHomeThread {
            thread_id: "home".into(),
        };
        let d = decide(s, cmd, 2500).unwrap();
        apply(s, &d);
    }

    fn fork_home(s: &mut OrchestratorState, new_id: &str) {
        let cmd = OrchestrationCommand::ForkThread {
            new_thread_id: new_id.into(),
            source_thread_id: "home".into(),
            up_to_ordinal: None,
            title: None,
        };
        let d = decide(s, cmd, 1600).unwrap();
        apply(s, &d);
    }

    #[test]
    fn a_fork_in_a_bot_project_can_be_archived_and_deleted() {
        let mut s = home_state();
        fork_home(&mut s, "f1");
        assert_eq!(s.threads["f1"].project_id, "prj_bot_a");
        assert!(!is_bot_home_thread(&s.threads["f1"]));
        let archive = OrchestrationCommand::ArchiveThread {
            thread_id: "f1".into(),
            archived: true,
        };
        let d = decide(&s, archive, 2000).unwrap();
        apply(&mut s, &d);
        assert_eq!(s.threads["f1"].archived_at_ms, Some(2000));
        let delete = OrchestrationCommand::DeleteThread {
            thread_id: "f1".into(),
        };
        assert!(decide(&s, delete, 2100).is_ok());
    }

    #[test]
    fn a_move_into_a_bot_project_is_refused() {
        let mut s = home_state();
        fork_home(&mut s, "f1");
        assert_eq!(
            decide(&s, move_thread("t1", "prj_bot_a"), 2000).err(),
            Some(OrchestratorError::MoveIntoBotProject)
        );
        assert_eq!(
            OrchestratorError::MoveIntoBotProject.to_string(),
            "A thread cannot be moved into a bot's project."
        );
        // A fork may leave the bot's project, and stay where it is.
        assert!(decide(&s, move_thread("f1", "prj_bot_a"), 2000).is_ok());
        assert!(decide(&s, move_thread("f1", "p1"), 2000).is_ok());
    }

    #[test]
    fn deleting_the_bot_archives_its_whole_project() {
        let mut s = home_state();
        fork_home(&mut s, "f1");
        // The cancelled turn of the home thread may still be winding down.
        let send = OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "home".into(),
            run_id: "r1".into(),
            text: "go".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        };
        let d = decide(&s, send, 1700).unwrap();
        apply(&mut s, &d);
        assert!(thread_is_working(&s.threads["home"].run_state));
        let delete_project = OrchestrationCommand::DeleteProject {
            project_id: "prj_bot_a".into(),
        };
        assert_eq!(
            decide(&s, delete_project.clone(), 1800).err(),
            Some(OrchestratorError::BotHomeThreadDelete)
        );
        archive_home(&mut s);
        assert_eq!(s.threads["home"].archived_at_ms, Some(2500));
        assert_eq!(s.threads["f1"].archived_at_ms, Some(2500));
        assert_eq!(
            s.threads["t1"].archived_at_ms, None,
            "other projects untouched"
        );
        assert!(decide(&s, delete_project, 3000).is_ok());
    }

    /// "Retry" (`RETRY_ATTRIBUTION` sender): the turn starts with the text, no user message.
    #[test]
    fn retry_send_turn_adds_no_user_message() {
        let s = base_state();
        use fondation_protocol::QueuedSender;
        let send = |run: &str, sender: Option<QueuedSender>| OrchestrationCommand::SendTurn {
            sender,
            model_options: None,
            thread_id: "t1".into(),
            run_id: run.into(),
            text: "Look at my steps".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        };
        let users = |d: &Decision| {
            d.events
                .iter()
                .filter(|e| {
                    matches!(
                        e,
                        DomainEvent::TurnItemUpserted(TurnItem {
                            kind: TurnItemKind::UserMessage { .. },
                            ..
                        })
                    )
                })
                .count()
        };
        let plain = decide(&s, send("r1", None), 2000).unwrap();
        assert_eq!(users(&plain), 1);
        let retry = QueuedSender {
            attribution: RETRY_ATTRIBUTION.into(),
            label: None,
            thread_id: None,
            task_id: None,
        };
        let d = decide(&s, send("r2", Some(retry)), 2000).unwrap();
        assert_eq!(users(&d), 0);
        assert!(d.effects.iter().any(|e| matches!(
            e,
            OutboxEffect::StartProviderTurn { run_id, text, .. }
                if run_id == "r2" && text == "Look at my steps"
        )));
    }

    fn start_turn(s: &mut OrchestratorState, thread_id: &str, at: i64) {
        let send = OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: thread_id.into(),
            run_id: format!("r_{thread_id}"),
            text: "go".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        };
        let d = decide(s, send, at).unwrap();
        apply(s, &d);
        assert!(thread_is_working(&s.threads[thread_id].run_state));
    }

    /// R3-m1: deleting a bot cancels its turn first, and the cancel is asynchronous. The archive
    /// of bot deletion (`force`) does not wait for it; a client archive still does.
    #[test]
    fn deleting_a_bot_mid_turn_archives_its_threads() {
        let mut s = home_state();
        fork_home(&mut s, "f1");
        start_turn(&mut s, "home", 1700);
        start_turn(&mut s, "f1", 1710);
        let archive_fork = OrchestrationCommand::ArchiveThread {
            thread_id: "f1".into(),
            archived: true,
        };
        assert_eq!(
            decide(&s, archive_fork, 1800).err(),
            Some(OrchestratorError::ThreadWorking),
            "a client archive still waits for the turn"
        );
        archive_home(&mut s);
        assert_eq!(s.threads["home"].archived_at_ms, Some(2500));
        assert_eq!(s.threads["f1"].archived_at_ms, Some(2500));
        assert_eq!(s.threads["t1"].archived_at_ms, None);
    }

    #[test]
    fn unarchive_of_a_deleted_bots_home_thread_is_refused() {
        let mut s = home_state();
        archive_home(&mut s);
        let unarchive = |id: &str| OrchestrationCommand::ArchiveThread {
            thread_id: id.into(),
            archived: false,
        };
        assert_eq!(
            decide(&s, unarchive("home"), 3000).err(),
            Some(OrchestratorError::DeletedBotHomeThread)
        );
        assert_eq!(
            OrchestratorError::DeletedBotHomeThread.to_string(),
            "This thread belonged to a deleted bot and cannot be unarchived. Delete it instead."
        );
        // A live bot's home thread is not archived: unarchive is a no-op there.
        assert!(decide(&home_state(), unarchive("home"), 3000).is_ok());
    }

    /// Only the bots runtime makes a bot project or a `bot:` thread; `decide` (every client)
    /// refuses each shape, `decide_for_bot_runtime` accepts them. A fork stays allowed.
    #[test]
    fn bot_projects_are_reserved_for_the_bots_runtime() {
        let mut s = home_state();
        let thread =
            |id: &str, project: &str, link: Option<&str>| OrchestrationCommand::CreateThread {
                thread_id: id.into(),
                project_id: project.into(),
                title: "Mine".into(),
                provider_instance_id: "claude-default".into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: link.map(str::to_string),
                is_side_chat: false,
            };
        let project = OrchestrationCommand::CreateProject {
            project_id: "prj_bot_b".into(),
            name: "Mine".into(),
            root_path: "/tmp/mine".into(),
        };
        let refused = Some(OrchestratorError::BotProjectReserved);
        assert_eq!(decide(&s, project.clone(), 2000).err(), refused);
        let in_bot_project = thread("x1", "prj_bot_a", None);
        assert_eq!(decide(&s, in_bot_project.clone(), 2000).err(), refused);
        let bot_link = thread("x2", "p1", Some("bot:bot_a"));
        assert_eq!(decide(&s, bot_link.clone(), 2000).err(), refused);
        assert_eq!(
            OrchestratorError::BotProjectReserved.to_string(),
            "Bot projects are reserved for their bot."
        );
        assert!(decide(&s, thread("x3", "p1", Some("fork")), 2000).is_ok());
        for cmd in [project, in_bot_project, bot_link] {
            assert!(decide_for_bot_runtime(&s, cmd, 2000).is_ok());
        }
        fork_home(&mut s, "f1");
        assert_eq!(s.threads["f1"].project_id, "prj_bot_a");
    }

    /// R6-I1: a child of a thread already in the bot's project (side chat, a thread the provider
    /// creates during a bot turn) is allowed there; a parentless thread, a parent in another
    /// project, or a `bot:` link stays refused.
    #[test]
    fn children_of_a_bot_project_thread_are_allowed_there() {
        let s = home_state();
        let child = |id: &str, parent: Option<&str>, link: &str, side_chat: bool| {
            OrchestrationCommand::CreateThread {
                thread_id: id.into(),
                project_id: "prj_bot_a".into(),
                title: "Child".into(),
                provider_instance_id: "claude-default".into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: parent.map(str::to_string),
                link_origin: Some(link.into()),
                is_side_chat: side_chat,
            }
        };
        // Side chat from the home thread, and a thread the provider created during a bot turn.
        assert!(decide(&s, child("c1", Some("home"), "side_chat", true), 2000).is_ok());
        let tool = child("c2", Some("home"), "created_by_tool", false);
        assert!(decide(&s, tool, 2000).is_ok());
        let refused = Some(OrchestratorError::BotProjectReserved);
        // No parent, a parent elsewhere (t1 is in p1), a missing parent, a `bot:` link.
        assert_eq!(
            decide(&s, child("c3", None, "side_chat", true), 2000).err(),
            refused
        );
        assert_eq!(
            decide(&s, child("c4", Some("t1"), "side_chat", true), 2000).err(),
            refused
        );
        assert_eq!(
            decide(&s, child("c5", Some("gone"), "side_chat", true), 2000).err(),
            refused
        );
        assert_eq!(
            decide(&s, child("c6", Some("home"), "bot:bot_a", false), 2000).err(),
            refused
        );
    }

    /// R7-m1: after the bot is deleted its home thread is archived; no child attaches to it.
    #[test]
    fn no_child_attaches_to_an_archived_bot_thread() {
        let mut s = home_state();
        archive_home(&mut s);
        let side_chat = OrchestrationCommand::CreateThread {
            thread_id: "c1".into(),
            project_id: "prj_bot_a".into(),
            title: "Side chat".into(),
            provider_instance_id: "claude-default".into(),
            model_id: None,
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: Some("home".into()),
            link_origin: Some("side_chat".into()),
            is_side_chat: true,
        };
        assert_eq!(
            decide(&s, side_chat, 3000).err(),
            Some(OrchestratorError::BotProjectReserved)
        );
    }

    /// The default project of a run that names none is never a bot's.
    #[test]
    fn default_project_skips_bot_projects() {
        let s = home_state();
        let mut projects: Vec<&Project> = s.projects.values().collect();
        projects.sort_by(|a, b| b.id.cmp(&a.id));
        assert_eq!(projects[0].id, "prj_bot_a", "the bot project comes first");
        assert_eq!(default_project(projects).map(|p| p.id.as_str()), Some("p1"));
        let only_bot = s.projects.values().filter(|p| p.id == "prj_bot_a");
        assert!(default_project(only_bot).is_none());
    }

    #[test]
    fn delete_thread_refuses_a_bot_home_thread_until_the_bot_archived_it() {
        let mut s = home_state();
        let delete = |id: &str| OrchestrationCommand::DeleteThread {
            thread_id: id.into(),
        };
        assert_eq!(
            decide(&s, delete("home"), 2000).err(),
            Some(OrchestratorError::BotHomeThreadDelete)
        );
        assert_eq!(
            OrchestratorError::BotHomeThreadDelete.to_string(),
            "A bot's home thread cannot be deleted. Delete the bot instead."
        );
        assert!(decide(&s, delete("t1"), 2000).is_ok(), "plain thread");
        archive_home(&mut s);
        assert!(decide(&s, delete("home"), 3000).is_ok(), "deleted bot");
    }

    #[test]
    fn delete_project_refuses_a_project_holding_a_live_bot_home_thread() {
        let mut s = home_state();
        let delete = OrchestrationCommand::DeleteProject {
            project_id: "prj_bot_a".into(),
        };
        assert_eq!(
            decide(&s, delete.clone(), 2000).err(),
            Some(OrchestratorError::BotHomeThreadDelete)
        );
        archive_home(&mut s);
        assert!(decide(&s, delete, 3000).is_ok());
    }

    #[test]
    fn update_thread_refuses_to_move_a_bot_home_thread_and_keeps_the_rest() {
        let s = home_state();
        let to = |pid: &str| move_thread("home", pid);
        assert_eq!(
            decide(&s, to("p1"), 2000).err(),
            Some(OrchestratorError::BotHomeThreadMove)
        );
        assert_eq!(
            OrchestratorError::BotHomeThreadMove.to_string(),
            "A bot's home thread cannot be moved."
        );
        assert!(decide(&s, to("prj_bot_a"), 2000).is_ok(), "same project");
        let rename = OrchestrationCommand::UpdateThread {
            thread_id: "home".into(),
            title: Some("Renamed".into()),
            provider_instance_id: None,
            model_id: Some("claude-opus-4-6".into()),
            runtime_mode: Some(RuntimeMode::Supervised),
            interaction_mode: Some(InteractionMode::Plan),
            pinned: Some(true),
            group_name: None,
            project_id: None,
        };
        assert!(decide(&s, rename, 2000).is_ok(), "rename, model, mode, pin");
        let fork = OrchestrationCommand::ForkThread {
            new_thread_id: "f1".into(),
            source_thread_id: "home".into(),
            up_to_ordinal: None,
            title: None,
        };
        assert!(decide(&s, fork, 2000).is_ok(), "fork");
    }

    #[test]
    fn worktree_bound_refuses_a_bot_home_thread() {
        let s = home_state();
        let bind = |id: &str| OrchestrationCommand::WorktreeBound {
            thread_id: id.into(),
            branch: "fondation/x".into(),
            worktree_path: "/tmp/elsewhere".into(),
        };
        assert_eq!(
            decide(&s, bind("home"), 2000).err(),
            Some(OrchestratorError::BotHomeThreadMove)
        );
        assert!(decide(&s, bind("t1"), 2000).is_ok(), "plain thread");
    }

    #[test]
    fn update_project_refuses_a_new_folder_for_a_bot_project() {
        let s = home_state();
        let update = |pid: &str, name: Option<&str>, root: Option<&str>| {
            OrchestrationCommand::UpdateProject {
                project_id: pid.into(),
                name: name.map(str::to_string),
                default_branch: None,
                default_provider_instance_id: None,
                default_runtime_mode: None,
                setup_script: None,
                auto_pull: None,
                root_path: root.map(str::to_string),
            }
        };
        assert_eq!(
            decide(&s, update("prj_bot_a", None, Some("/Users/me/code")), 2000).err(),
            Some(OrchestratorError::BotHomeThreadMove)
        );
        assert!(decide(&s, update("prj_bot_a", Some("Scout 2"), None), 2000).is_ok());
        assert!(
            decide(
                &s,
                update("prj_bot_a", None, Some("/tmp/bots/a/work")),
                2000
            )
            .is_ok()
        );
        assert!(decide(&s, update("p1", None, Some("/tmp/other")), 2000).is_ok());
    }

    #[test]
    fn archive_refuses_a_working_thread_and_keeps_the_first_date() {
        let mut s = base_state();
        let send = OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t1".into(),
            run_id: "r1".into(),
            text: "go".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        };
        let d = decide(&s, send, 2000).unwrap();
        apply(&mut s, &d);
        let archive = |archived| OrchestrationCommand::ArchiveThread {
            thread_id: "t1".into(),
            archived,
        };
        assert_eq!(
            decide(&s, archive(true), 2001).err(),
            Some(OrchestratorError::ThreadWorking)
        );
        let mut t = s.threads["t1"].clone();
        t.run_state = RunState::Idle;
        s.threads.insert("t1".into(), t);
        let d = decide(&s, archive(true), 3000).unwrap();
        apply(&mut s, &d);
        assert_eq!(s.threads["t1"].archived_at_ms, Some(3000));
        let d = decide(&s, archive(true), 4000).unwrap();
        apply(&mut s, &d);
        assert_eq!(s.threads["t1"].archived_at_ms, Some(3000));
        assert_eq!(
            auto_settle(&s, "t1", DAY_MS, 1001 + 30 * DAY_MS),
            Err(OrchestratorError::AutoSettleRejected("archived"))
        );
        let d = decide(&s, archive(false), 5000).unwrap();
        apply(&mut s, &d);
        assert_eq!(s.threads["t1"].archived_at_ms, None);
    }

    #[test]
    fn auto_settle_skips_working_pinned_and_user_unsettled_threads() {
        let mut s = base_state();
        let late = 1001 + 30 * DAY_MS;
        // A turn in progress.
        let send = OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t1".into(),
            run_id: "r1".into(),
            text: "go".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        };
        let d = decide(&s, send, 2000).unwrap();
        apply(&mut s, &d);
        assert_eq!(
            auto_settle(&s, "t1", DAY_MS, late),
            Err(OrchestratorError::AutoSettleRejected("turn in progress"))
        );
        let mut t = s.threads["t1"].clone();
        t.run_state = RunState::Idle;
        t.pending_approvals = 1;
        s.threads.insert("t1".into(), t.clone());
        assert_eq!(
            auto_settle(&s, "t1", DAY_MS, late),
            Err(OrchestratorError::AutoSettleRejected("pending approval"))
        );
        t.pending_approvals = 0;
        t.pinned = true;
        s.threads.insert("t1".into(), t.clone());
        assert_eq!(
            auto_settle(&s, "t1", DAY_MS, late),
            Err(OrchestratorError::AutoSettleRejected("pinned"))
        );
        t.pinned = false;
        s.threads.insert("t1".into(), t);
        // Settle then un-settle by hand: the ticker leaves it alone until real activity.
        let d = decide(
            &s,
            OrchestrationCommand::SettleThread {
                thread_id: "t1".into(),
                settled: true,
            },
            3000,
        )
        .unwrap();
        apply(&mut s, &d);
        let d = decide(
            &s,
            OrchestrationCommand::SettleThread {
                thread_id: "t1".into(),
                settled: false,
            },
            3001,
        )
        .unwrap();
        apply(&mut s, &d);
        assert_eq!(s.threads["t1"].user_unsettled_at_ms, Some(3001));
        assert_eq!(
            auto_settle(&s, "t1", DAY_MS, late),
            Err(OrchestratorError::AutoSettleRejected(
                "un-settled by the user since the last activity"
            ))
        );
        // A stale snapshot loses to the user's change.
        let stale = decide(
            &s,
            OrchestrationCommand::AutoSettleThread {
                thread_id: "t1".into(),
                snapshot_at_ms: late,
                snapshot_updated_at_ms: 1001,
                after_ms: DAY_MS,
                merged_at_ms: None,
            },
            late,
        );
        assert_eq!(
            stale,
            Err(OrchestratorError::AutoSettleRejected(
                "thread changed since the scan"
            ))
        );
    }

    fn merge_settle(
        s: &OrchestratorState,
        tid: &str,
        merged_at: i64,
        now_ms: i64,
    ) -> Result<Decision, OrchestratorError> {
        let snapshot_updated_at_ms = s.threads[tid].updated_at_ms;
        decide(
            s,
            OrchestrationCommand::AutoSettleThread {
                thread_id: tid.into(),
                snapshot_at_ms: now_ms,
                snapshot_updated_at_ms,
                after_ms: 0,
                merged_at_ms: Some(merged_at),
            },
            now_ms,
        )
    }

    #[test]
    fn merged_thread_settles_at_once_with_the_manual_settle_event() {
        let mut s = base_state();
        // Just active: the inactivity delay does not apply to a merge.
        let d = merge_settle(&s, "t1", 1002, 1003).unwrap();
        assert!(
            matches!(d.events.as_slice(), [DomainEvent::ThreadUpserted(t)] if t.settled_at_ms == Some(1003))
        );
        apply(&mut s, &d);
        assert_eq!(
            merge_settle(&s, "t1", 1002, 1004),
            Err(OrchestratorError::AutoSettleRejected("already settled"))
        );
    }

    #[test]
    fn merged_thread_respects_never_user_unsettle_and_ignores_snooze() {
        let mut s = base_state();
        let d = decide(
            &s,
            OrchestrationCommand::SetThreadAutoSettle {
                thread_id: "t1".into(),
                disabled: true,
            },
            1002,
        )
        .unwrap();
        apply(&mut s, &d);
        assert_eq!(
            merge_settle(&s, "t1", 1003, 1004),
            Err(OrchestratorError::AutoSettleRejected(
                "auto-settle set to Never"
            ))
        );
        let d = decide(
            &s,
            OrchestrationCommand::SetThreadAutoSettle {
                thread_id: "t1".into(),
                disabled: false,
            },
            1005,
        )
        .unwrap();
        apply(&mut s, &d);
        // T3: a snoozed thread still settles when its pull request merges.
        s.threads.get_mut("t1").unwrap().snoozed_until_ms = Some(1_000_000);
        assert!(merge_settle(&s, "t1", 1006, 1007).is_ok());
        // T3 `settledOverride: "active"` (user un-settle) keeps it active until new activity.
        let d = decide(
            &s,
            OrchestrationCommand::SettleThread {
                thread_id: "t1".into(),
                settled: false,
            },
            1008,
        )
        .unwrap();
        apply(&mut s, &d);
        assert_eq!(
            merge_settle(&s, "t1", 1009, 1010),
            Err(OrchestratorError::AutoSettleRejected(
                "un-settled by the user since the last activity"
            ))
        );
        assert!(merge_settle_retryable("turn in progress"));
        assert!(!merge_settle_retryable("auto-settle set to Never"));
        assert_eq!(current_run_id(&RunState::Idle), None);
    }

    #[test]
    fn new_activity_wakes_an_auto_settled_thread_and_clears_the_user_pin() {
        let mut s = base_state();
        let now = 1001 + DAY_MS;
        let d = auto_settle(&s, "t1", DAY_MS, now).unwrap();
        apply(&mut s, &d);
        assert!(s.threads["t1"].settled_at_ms.is_some());
        let send = OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t1".into(),
            run_id: "r1".into(),
            text: "again".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        };
        let d = decide(&s, send, now + 1).unwrap();
        apply(&mut s, &d);
        assert_eq!(s.threads["t1"].settled_at_ms, None);
        assert_eq!(s.threads["t1"].user_unsettled_at_ms, None);
    }

    #[test]
    fn approval_feedback_steer_denies_the_card_with_its_text() {
        let mut s = base_state();
        let send = OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t1".into(),
            run_id: "r1".into(),
            text: "go".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        };
        let d = decide(&s, send, 2000).unwrap();
        apply(&mut s, &d);
        let d = decide(
            &s,
            OrchestrationCommand::ProviderTurnStarted {
                thread_id: "t1".into(),
                run_id: "r1".into(),
            },
            2001,
        )
        .unwrap();
        apply(&mut s, &d);
        let item = TurnItem {
            id: "i1".into(),
            thread_id: "t1".into(),
            run_id: "r1".into(),
            ordinal: 0,
            created_at_ms: 2002,
            updated_at_ms: 2002,
            kind: TurnItemKind::ApprovalRequest {
                request_id: "apr1".into(),
                title: "Run".into(),
                command: None,
                hook_digest: None,
                subagent_name: None,
                decision: None,
                preview_path: None,
                preview_target: None,
            },
        };
        let d = decide(
            &s,
            OrchestrationCommand::ProviderRequestOpened {
                thread_id: "t1".into(),
                run_id: "r1".into(),
                item,
            },
            2002,
        )
        .unwrap();
        apply(&mut s, &d);
        let d = decide(
            &s,
            OrchestrationCommand::SteerRun {
                thread_id: "t1".into(),
                steer_id: "s1".into(),
                text: "use staging".into(),
                decline_pending_request: true,
            },
            2003,
        )
        .unwrap();
        let denied = d.events.iter().any(|e| matches!(e, DomainEvent::TurnItemUpserted(TurnItem {
            kind: TurnItemKind::ApprovalRequest { decision: Some(ApprovalDecision::Deny { feedback: Some(f) }), .. }, .. }) if f == "use staging"));
        assert!(denied);
        assert!(d.effects.iter().any(|e| matches!(
            e,
            OutboxEffect::ResolveProviderRequest {
                approved: false,
                ..
            }
        )));
    }

    #[test]
    fn approval_answers_reach_the_provider_with_once_or_session() {
        let mut s = base_state();
        let send = OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t1".into(),
            run_id: "r1".into(),
            text: "go".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        };
        let d = decide(&s, send, 3000).unwrap();
        apply(&mut s, &d);
        let started = OrchestrationCommand::ProviderTurnStarted {
            thread_id: "t1".into(),
            run_id: "r1".into(),
        };
        let d = decide(&s, started, 3001).unwrap();
        apply(&mut s, &d);
        let mut texts = Vec::new();
        for (i, decision) in [
            ApprovalDecision::ApproveOnce,
            ApprovalDecision::ApproveSession,
        ]
        .into_iter()
        .enumerate()
        {
            let rid = format!("apr{i}");
            let item = TurnItem {
                id: format!("i{i}"),
                thread_id: "t1".into(),
                run_id: "r1".into(),
                ordinal: 0,
                created_at_ms: 3002,
                updated_at_ms: 3002,
                kind: TurnItemKind::ApprovalRequest {
                    request_id: rid.clone(),
                    title: "Run command".into(),
                    command: Some("gh issue view 14".into()),
                    hook_digest: None,
                    subagent_name: None,
                    decision: None,
                    preview_path: None,
                    preview_target: None,
                },
            };
            let opened = OrchestrationCommand::ProviderRequestOpened {
                thread_id: "t1".into(),
                run_id: "r1".into(),
                item,
            };
            let d = decide(&s, opened, 3002).unwrap();
            apply(&mut s, &d);
            assert_eq!(s.threads["t1"].pending_approvals, 1);
            let respond = OrchestrationCommand::RespondApproval {
                thread_id: "t1".into(),
                request_id: rid,
                decision,
            };
            let d = decide(&s, respond, 3003).unwrap();
            apply(&mut s, &d);
            assert_eq!(s.threads["t1"].pending_approvals, 0);
            for e in &d.effects {
                if let OutboxEffect::ResolveProviderRequest { approved, text, .. } = e {
                    assert!(approved);
                    texts.push(text.clone());
                }
            }
        }
        assert_eq!(
            texts,
            vec![
                None,
                Some(fondation_protocol::APPROVE_SESSION_TEXT.to_string())
            ]
        );
    }

    #[test]
    fn early_stop_cancels_a_starting_run_and_its_late_process() {
        let mut s = base_state();
        let d1 = decide(
            &s,
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: "t1".into(),
                run_id: "r1".into(),
                text: "Audit".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
            2000,
        )
        .unwrap();
        apply(&mut s, &d1);

        let d2 = decide(
            &s,
            OrchestrationCommand::CancelRun {
                thread_id: "t1".into(),
                reason: "user_stop".into(),
            },
            2005,
        )
        .unwrap();
        // B8: Stop ends a starting run at once and asks the provider to cancel it.
        assert!(matches!(
            d2.effects.as_slice(),
            [OutboxEffect::CancelProviderTurn { run_id, .. }] if run_id == "r1"
        ));
        apply(&mut s, &d2);
        assert!(matches!(
            &s.threads["t1"].run_state,
            RunState::Cancelled { run_id } if run_id == "r1"
        ));

        // The process still confirms its start later: it is cancelled again, the run stays
        // stopped.
        let d3 = decide(
            &s,
            OrchestrationCommand::ProviderTurnStarted {
                thread_id: "t1".into(),
                run_id: "r1".into(),
            },
            2010,
        )
        .unwrap();
        assert!(matches!(
            d3.effects.as_slice(),
            [OutboxEffect::CancelProviderTurn { .. }]
        ));
        assert!(d3.events.is_empty());
    }

    fn send_and_start(s: &mut OrchestratorState, run_id: &str, at: i64) {
        let d = decide(
            s,
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: "t1".into(),
                run_id: run_id.into(),
                text: "Go".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
            at,
        )
        .unwrap();
        apply(s, &d);
        let d = decide(
            s,
            OrchestrationCommand::ProviderTurnStarted {
                thread_id: "t1".into(),
                run_id: run_id.into(),
            },
            at + 1,
        )
        .unwrap();
        apply(s, &d);
    }

    fn failed(run_id: &str) -> OrchestrationCommand {
        OrchestrationCommand::ProviderTurnFailed {
            thread_id: "t1".into(),
            run_id: run_id.into(),
            code: "exit_-1".into(),
            message: "Claude CLI was stopped by a signal".into(),
            detail: None,
        }
    }

    /// A run paused on a usage limit has no provider process left: a stop (bot cancel, global
    /// stop) ends it as `Cancelled`, so nothing resumes it later.
    #[test]
    fn cancel_ends_a_run_paused_on_a_usage_limit() {
        let mut s = base_state();
        send_and_start(&mut s, "r1", 6000);
        let d = decide(
            &s,
            OrchestrationCommand::ProviderUsageLimited {
                thread_id: "t1".into(),
                run_id: "r1".into(),
                reset_at_ms: 9_000,
                auto_resume: true,
            },
            6010,
        )
        .unwrap();
        apply(&mut s, &d);
        assert!(matches!(
            s.threads["t1"].run_state,
            RunState::PausedUsageLimit { .. }
        ));
        let d = decide(
            &s,
            OrchestrationCommand::CancelRun {
                thread_id: "t1".into(),
                reason: "bot_cancel".into(),
            },
            6020,
        )
        .unwrap();
        assert!(d.effects.is_empty(), "no provider turn to cancel");
        apply(&mut s, &d);
        assert!(matches!(
            s.threads["t1"].run_state,
            RunState::Cancelled { ref run_id } if run_id == "r1"
        ));
    }

    #[test]
    fn stop_then_signal_exit_stays_cancelled_without_error_item() {
        let mut s = base_state();
        send_and_start(&mut s, "r1", 4000);
        let d = decide(
            &s,
            OrchestrationCommand::CancelRun {
                thread_id: "t1".into(),
                reason: "user_stop".into(),
            },
            4010,
        )
        .unwrap();
        apply(&mut s, &d);

        let late = decide(&s, failed("r1"), 4020).unwrap();
        assert!(late.events.is_empty(), "a stopped run must not turn Failed");
        assert!(late.effects.is_empty());
        apply(&mut s, &late);
        assert!(matches!(
            s.threads["t1"].run_state,
            RunState::Cancelled { ref run_id } if run_id == "r1"
        ));
    }

    #[test]
    fn late_terminal_reports_of_an_old_run_leave_the_new_run_alone() {
        let mut s = base_state();
        send_and_start(&mut s, "r1", 5000);
        let d = decide(
            &s,
            OrchestrationCommand::CancelRun {
                thread_id: "t1".into(),
                reason: "user_stop".into(),
            },
            5010,
        )
        .unwrap();
        apply(&mut s, &d);
        send_and_start(&mut s, "r2", 5020);

        for late in [
            failed("r1"),
            OrchestrationCommand::ProviderTurnCompleted {
                thread_id: "t1".into(),
                run_id: "r1".into(),
            },
        ] {
            let d = decide(&s, late, 5030).unwrap();
            assert!(d.events.is_empty() && d.effects.is_empty());
        }
        assert!(matches!(
            s.threads["t1"].run_state,
            RunState::Running { ref run_id, .. } if run_id == "r2"
        ));

        // The current run still completes normally.
        let done = decide(
            &s,
            OrchestrationCommand::ProviderTurnCompleted {
                thread_id: "t1".into(),
                run_id: "r2".into(),
            },
            5040,
        )
        .unwrap();
        assert!(matches!(
            done.effects.as_slice(),
            [OutboxEffect::CaptureCheckpoint { .. }]
        ));
    }

    #[test]
    fn steer_queue_fork_subagent_and_usage_limit_invariants() {
        let mut s = base_state();
        let d1 = decide(
            &s,
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: "t1".into(),
                run_id: "r1".into(),
                text: "Start".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
            3000,
        )
        .unwrap();
        apply(&mut s, &d1);
        let d2 = decide(
            &s,
            OrchestrationCommand::ProviderTurnStarted {
                thread_id: "t1".into(),
                run_id: "r1".into(),
            },
            3001,
        )
        .unwrap();
        apply(&mut s, &d2);

        // Queue a turn while busy -> emits TurnQueued & increments queued_turns
        let dq = decide(
            &s,
            OrchestrationCommand::QueueTurn {
                thread_id: "t1".into(),
                run_id: "r2".into(),
                text: "Follow up after completion".into(),
                attachments: vec![],
                sender: None,
            },
            3002,
        )
        .unwrap();
        apply(&mut s, &dq);
        assert_eq!(s.threads["t1"].queued_turns, 1);

        // Fork thread creates a linked child thread with Fork item
        let df = decide(
            &s,
            OrchestrationCommand::ForkThread {
                new_thread_id: "t1_fork".into(),
                source_thread_id: "t1".into(),
                up_to_ordinal: Some(2),
                title: None,
            },
            3003,
        )
        .unwrap();
        apply(&mut s, &df);
        assert_eq!(s.threads["t1_fork"].parent_thread_id.as_deref(), Some("t1"));

        // Subagent delegation creates child thread + parent Subagent card
        let ds = decide(
            &s,
            OrchestrationCommand::DelegateSubagent {
                parent_thread_id: "t1".into(),
                child_thread_id: "t1_sub".into(),
                role: "Code Reviewer".into(),
                prompt: "Review diff".into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                use_worktree: false,
            },
            3004,
        )
        .unwrap();
        apply(&mut s, &ds);
        assert!(s.threads.contains_key("t1_sub"));
        assert!(ds
            .effects
            .iter()
            .any(|e| matches!(e, OutboxEffect::StartProviderTurn { thread_id, .. } if thread_id == "t1_sub")));
    }

    #[test]
    fn subagent_card_joins_the_parents_active_turn() {
        let mut s = base_state();
        s.threads.get_mut("t1").unwrap().run_state = RunState::Running {
            run_id: "run_parent".into(),
            started_at_ms: 1,
            pending_steers: vec![],
        };
        let ds = decide(
            &s,
            OrchestrationCommand::DelegateSubagent {
                parent_thread_id: "t1".into(),
                child_thread_id: "t1_sub2".into(),
                role: "Explore".into(),
                prompt: "Map the repo".into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                use_worktree: false,
            },
            3010,
        )
        .unwrap();
        let card_run = ds.events.iter().find_map(|e| match e {
            DomainEvent::TurnItemUpserted(i) if matches!(i.kind, TurnItemKind::Subagent { .. }) => {
                Some(i.run_id.clone())
            }
            _ => None,
        });
        assert_eq!(card_run.as_deref(), Some("run_parent"));
    }

    #[test]
    fn provider_switch_creates_handoff_and_rollback_refuses_if_unsupported() {
        let mut s = base_state();
        let err = decide(
            &s,
            OrchestrationCommand::RollbackCheckpoint {
                thread_id: "t1".into(),
                checkpoint_id: "cp_1".into(),
                provider_can_rollback: false,
            },
            4000,
        );
        assert_eq!(err, Err(OrchestratorError::RollbackUnsupportedByProvider));

        let d = decide(
            &s,
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: "t1".into(),
                run_id: "r2".into(),
                text: "Continue on Codex".into(),
                attachments: vec![],
                model_id: Some("gpt-5.3-codex".into()),
                provider_instance_id: Some("codex-default".into()),
                runtime_mode: None,
                interaction_mode: None,
            },
            4001,
        )
        .unwrap();
        assert!(
            d.events
                .iter()
                .any(|e| matches!(e, DomainEvent::ContextHandoffCreated { .. }))
        );
        apply(&mut s, &d);
        assert_eq!(s.threads["t1"].provider_instance_id, "codex-default");
    }

    /// Composer T3 : dans un thread existant, l'envoi garde le provider du thread tant que
    /// l'utilisateur n'a pas choisi un autre modèle. Sans provider (ou avec le même), aucun
    /// handoff et aucun changement de provider : le thread `replay` reste sur `replay`.
    #[test]
    fn send_without_or_with_same_provider_keeps_thread_provider() {
        let mut s = base_state();
        s.threads.get_mut("t1").unwrap().provider_instance_id = "replay".into();
        for (i, prov) in [None, Some("replay".to_string())].into_iter().enumerate() {
            let d = decide(
                &s,
                OrchestrationCommand::SendTurn {
                    sender: None,
                    model_options: None,
                    thread_id: "t1".into(),
                    run_id: format!("r_keep{i}"),
                    text: "ping".into(),
                    attachments: vec![],
                    model_id: None,
                    provider_instance_id: prov,
                    runtime_mode: None,
                    interaction_mode: None,
                },
                5000 + i as i64,
            )
            .unwrap();
            assert!(
                !d.events
                    .iter()
                    .any(|e| matches!(e, DomainEvent::ContextHandoffCreated { .. }))
            );
            assert!(d.effects.iter().any(|e| matches!(e,
                OutboxEffect::StartProviderTurn { provider_instance_id, .. } if provider_instance_id == "replay")));
            apply(&mut s, &d);
            assert_eq!(s.threads["t1"].provider_instance_id, "replay");
            s.threads.get_mut("t1").unwrap().run_state = RunState::Idle;
        }
    }

    /// T3 handoff endpoints carry the models, and a same-instance model change records a
    /// `modelSwitch` row (a `handoff` item whose two providers are equal) after the user message.
    #[test]
    fn handoff_items_carry_models_and_model_switch() {
        let mut s = base_state();
        s.next_ordinal.insert("t1".into(), 3);
        let send = |model: &str, prov: Option<&str>, run: &str| OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t1".into(),
            run_id: run.into(),
            text: "go".into(),
            attachments: vec![],
            model_id: Some(model.into()),
            provider_instance_id: prov.map(Into::into),
            runtime_mode: None,
            interaction_mode: None,
        };
        type HandoffRow = (String, String, Option<String>, Option<String>, u64);
        let handoffs = |d: &Decision| -> Vec<HandoffRow> {
            d.events
                .iter()
                .filter_map(|e| match e {
                    DomainEvent::TurnItemUpserted(TurnItem {
                        ordinal,
                        kind:
                            TurnItemKind::Handoff {
                                from_provider,
                                to_provider,
                                from_model,
                                to_model,
                                ..
                            },
                        ..
                    }) => Some((
                        from_provider.clone(),
                        to_provider.clone(),
                        from_model.clone(),
                        to_model.clone(),
                        *ordinal,
                    )),
                    _ => None,
                })
                .collect()
        };
        let from_prov = s.threads["t1"].provider_instance_id.clone();
        let d = decide(&s, send("claude-opus-4-6", None, "r_m"), 6000).unwrap();
        let h = handoffs(&d);
        assert_eq!(h.len(), 1);
        assert_eq!(h[0].0, from_prov);
        assert_eq!(h[0].1, from_prov);
        assert_eq!(h[0].2.as_deref(), Some("claude-sonnet-4-6"));
        assert_eq!(h[0].3.as_deref(), Some("claude-opus-4-6"));
        assert_eq!(h[0].4, 4, "the note follows the user message");
        apply(&mut s, &d);
        s.threads.get_mut("t1").unwrap().run_state = RunState::Idle;

        let d = decide(
            &s,
            send("gpt-5.3-codex", Some("codex-default"), "r_p"),
            6001,
        )
        .unwrap();
        let h = handoffs(&d);
        assert_eq!(h.len(), 1);
        assert_eq!(h[0].1, "codex-default");
        assert_eq!(h[0].2.as_deref(), Some("claude-opus-4-6"));
        assert_eq!(h[0].3.as_deref(), Some("gpt-5.3-codex"));
        apply(&mut s, &d);
        s.threads.get_mut("t1").unwrap().run_state = RunState::Idle;

        // Same model again: nothing to show.
        let d = decide(&s, send("gpt-5.3-codex", None, "r_same"), 6002).unwrap();
        assert!(handoffs(&d).is_empty());
    }

    #[test]
    fn truncate_thread_resets_session_and_refuses_busy_or_invalid() {
        let mut s = base_state();
        // Session native liée par un tour précédent.
        let bound = decide(
            &s,
            OrchestrationCommand::ProviderSessionBound {
                thread_id: "t1".into(),
                session_id: "sess_1".into(),
            },
            5000,
        )
        .unwrap();
        apply(&mut s, &bound);
        assert_eq!(
            s.threads["t1"].provider_session_id.as_deref(),
            Some("sess_1")
        );

        // Ordinal invalide (1 = ThreadCreated) et thread inconnu.
        let invalid = |ord| OrchestrationCommand::TruncateThread {
            thread_id: "t1".into(),
            from_ordinal: ord,
        };
        assert_eq!(
            decide(&s, invalid(1), 5001),
            Err(OrchestratorError::InvalidOrdinal(1))
        );
        assert_eq!(
            decide(&s, invalid(0), 5001),
            Err(OrchestratorError::InvalidOrdinal(0))
        );
        assert!(matches!(
            decide(
                &s,
                OrchestrationCommand::TruncateThread {
                    thread_id: "nope".into(),
                    from_ordinal: 2
                },
                5001
            ),
            Err(OrchestratorError::ThreadNotFound(_))
        ));

        // Tour en cours : refusé.
        let send = decide(
            &s,
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: "t1".into(),
                run_id: "r1".into(),
                text: "Hello".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
            5002,
        )
        .unwrap();
        let mut busy = s.clone();
        apply(&mut busy, &send);
        assert_eq!(
            decide(&busy, invalid(2), 5003),
            Err(OrchestratorError::ThreadBusy("starting"))
        );

        // Thread au repos : troncature + session oubliée.
        let d = decide(&s, invalid(2), 5004).unwrap();
        assert!(matches!(
            d.events.first(),
            Some(DomainEvent::ThreadTruncated { thread_id, from_ordinal: 2 }) if thread_id == "t1"
        ));
        apply(&mut s, &d);
        assert_eq!(s.threads["t1"].provider_session_id, None);
        assert!(d.effects.is_empty());
        // Idempotent : rejouer la même troncature est accepté.
        assert!(decide(&s, invalid(2), 5005).is_ok());
    }

    /// [wave19] T3 attachmentsByQuestionId: the answer keeps its files (at most 100) and the agent
    /// reads their names with the answer.
    #[test]
    fn user_input_answer_keeps_attachments() {
        let mut s = base_state();
        let item = TurnItem {
            id: "itm_q".into(),
            thread_id: "t1".into(),
            run_id: "r1".into(),
            ordinal: 5,
            created_at_ms: 2000,
            updated_at_ms: 2000,
            kind: TurnItemKind::UserInputRequest {
                request_id: "req_q".into(),
                prompt: "Which logo?".into(),
                options: vec![],
                answer: None,
                answer_attachments: vec![],
                multi_select: false,
                questions: vec![],
                answers: Default::default(),
                dismissible: false,
            },
        };
        s.open_requests.insert("req_q".into(), item);
        let asset = |n: usize| fondation_protocol::AssetRef {
            hash_blake3: format!("h{n}"),
            filename: format!("logo{n}.png"),
            mime: "image/png".into(),
            size_bytes: 10,
        };
        let respond = |count: usize| OrchestrationCommand::RespondUserInput {
            thread_id: "t1".into(),
            request_id: "req_q".into(),
            answer: "This one".into(),
            attachments: (0..count).map(asset).collect(),
            answers: Default::default(),
        };
        assert!(matches!(
            decide(
                &s,
                respond(fondation_protocol::USER_INPUT_MAX_ATTACHMENTS + 1),
                3000
            ),
            Err(OrchestratorError::TooManyAttachments)
        ));
        let d = decide(&s, respond(2), 3000).unwrap();
        let kept = d.events.iter().find_map(|e| match e {
            DomainEvent::TurnItemUpserted(TurnItem {
                kind:
                    TurnItemKind::UserInputRequest {
                        answer_attachments, ..
                    },
                ..
            }) => Some(answer_attachments.clone()),
            _ => None,
        });
        assert_eq!(kept.map(|a| a.len()), Some(2));
        let text = d.effects.iter().find_map(|e| match e {
            OutboxEffect::ResolveProviderRequest { text, .. } => text.clone(),
            _ => None,
        });
        let text = text.unwrap();
        assert!(text.starts_with("This one"));
        assert!(text.contains("logo1.png"));
    }

    fn update_provider(provider: &str, model: Option<&str>) -> OrchestrationCommand {
        OrchestrationCommand::UpdateThread {
            thread_id: "t1".into(),
            title: None,
            provider_instance_id: Some(provider.into()),
            model_id: model.map(String::from),
            runtime_mode: None,
            interaction_mode: None,
            pinned: None,
            group_name: None,
            project_id: None,
        }
    }

    fn send_to(run_id: &str, provider: Option<&str>, model: Option<&str>) -> OrchestrationCommand {
        OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t1".into(),
            run_id: run_id.into(),
            text: "Continue on the other account".into(),
            attachments: vec![],
            model_id: model.map(String::from),
            provider_instance_id: provider.map(String::from),
            runtime_mode: None,
            interaction_mode: None,
        }
    }

    /// Provider switch from the thread settings (`update_thread`): the old provider's session id
    /// is dropped (a Claude session belongs to one CLAUDE_CONFIG_DIR, resuming it under another
    /// account fails or hangs), the switch is shown inline, and it is refused while a turn runs.
    #[test]
    fn update_thread_provider_switch_drops_the_session_and_shows_the_handoff() {
        let mut s = base_state();
        s.threads.get_mut("t1").unwrap().provider_session_id = Some("sess-default".into());
        let d = decide(
            &s,
            update_provider("claude-ska", Some("claude-opus-5-5")),
            3000,
        )
        .unwrap();
        assert!(d.events.iter().any(|e| matches!(e,
            DomainEvent::ContextHandoffCreated { from_provider, to_provider, .. }
                if from_provider == "claude-default" && to_provider == "claude-ska")));
        assert!(d.events.iter().any(|e| matches!(e,
            DomainEvent::TurnItemUpserted(TurnItem { kind: TurnItemKind::Handoff { from_provider, to_provider, to_model, .. }, .. })
                if from_provider == "claude-default" && to_provider == "claude-ska"
                    && to_model.as_deref() == Some("claude-opus-5-5"))));
        apply(&mut s, &d);
        let t = &s.threads["t1"];
        assert_eq!(t.provider_instance_id, "claude-ska");
        assert_eq!(t.provider_session_id, None);

        // The next turn starts a fresh session on the new account.
        let d = decide(&s, send_to("r_after", None, None), 3010).unwrap();
        assert!(d.effects.iter().any(|e| matches!(e,
            OutboxEffect::StartProviderTurn { provider_instance_id, provider_session_id: None, .. }
                if provider_instance_id == "claude-ska")));

        // Same provider: no handoff, session kept.
        let mut s = base_state();
        s.threads.get_mut("t1").unwrap().provider_session_id = Some("sess".into());
        let d = decide(&s, update_provider("claude-default", None), 3020).unwrap();
        assert!(
            !d.events
                .iter()
                .any(|e| matches!(e, DomainEvent::ContextHandoffCreated { .. }))
        );
        apply(&mut s, &d);
        assert_eq!(s.threads["t1"].provider_session_id.as_deref(), Some("sess"));

        // While a turn runs the switch is refused, not applied under the running session.
        let mut s = base_state();
        send_and_start(&mut s, "r1", 4000);
        assert!(matches!(
            decide(&s, update_provider("codex-default", None), 4010),
            Err(OrchestratorError::ThreadBusy(_))
        ));
    }

    /// The bug the user hit: a provider picked while a turn works, then a send. The running
    /// session cannot take it (a steer drops the provider), so it waits in the queue with its
    /// provider and model; when the turn ends it starts there with the handoff.
    #[test]
    fn send_to_another_provider_while_running_is_queued_with_its_provider() {
        for target in ["claude-ska", "codex-default"] {
            let mut s = base_state();
            send_and_start(&mut s, "r1", 4000);
            let d = decide(&s, send_to("r2", Some(target), Some("Default")), 4010).unwrap();
            assert!(d.effects.is_empty(), "nothing starts while r1 runs");
            let queued = d.events.iter().find_map(|e| match e {
                DomainEvent::TurnQueued { queued, .. } => Some(queued.clone()),
                _ => None,
            });
            let queued = queued.expect("queued");
            assert_eq!(queued.provider_instance_id.as_deref(), Some(target));
            assert_eq!(
                queued.model_id, None,
                "Default means the provider's default"
            );
            apply(&mut s, &d);
            assert_eq!(s.threads["t1"].queued_turns, 1);
            assert_eq!(s.threads["t1"].provider_instance_id, "claude-default");

            // Drained after the turn: the queued send switches provider with the handoff.
            s.threads.get_mut("t1").unwrap().run_state = RunState::Completed {
                run_id: "r1".into(),
                duration_ms: 1,
            };
            s.threads.get_mut("t1").unwrap().provider_session_id = Some("sess-old".into());
            let d = decide(
                &s,
                send_to(
                    "r2",
                    queued.provider_instance_id.as_deref(),
                    queued.model_id.as_deref(),
                ),
                4100,
            )
            .unwrap();
            assert!(
                d.events
                    .iter()
                    .any(|e| matches!(e, DomainEvent::ContextHandoffCreated { .. }))
            );
            assert!(d.effects.iter().any(|e| matches!(e,
                OutboxEffect::StartProviderTurn { provider_instance_id, provider_session_id: None, handoff_context: Some(_), .. }
                    if provider_instance_id == target)));
        }

        // Same provider while running keeps the old behavior: busy (the app steers instead).
        let mut s = base_state();
        send_and_start(&mut s, "r1", 4000);
        assert!(matches!(
            decide(&s, send_to("r3", Some("claude-default"), None), 4010),
            Err(OrchestratorError::ThreadBusy(_))
        ));
    }

    /// T3 checkpoint revert: refused while a turn runs; once the files are back the timeline is
    /// cut after the checkpoint, counters follow and the provider session is forgotten.
    #[test]
    fn checkpoint_restored_truncates_resets_session_and_counters() {
        let mut s = base_state();
        let bound = decide(
            &s,
            OrchestrationCommand::ProviderSessionBound {
                thread_id: "t1".into(),
                session_id: "sess_1".into(),
            },
            7000,
        )
        .unwrap();
        apply(&mut s, &bound);
        let mut t = s.threads["t1"].clone();
        t.diff_added = 9;
        t.diff_removed = 3;
        s.threads.insert("t1".into(), t);

        let send = decide(
            &s,
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: "t1".into(),
                run_id: "r9".into(),
                text: "go".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
            7001,
        )
        .unwrap();
        let mut busy = s.clone();
        apply(&mut busy, &send);
        let rollback = OrchestrationCommand::RollbackCheckpoint {
            thread_id: "t1".into(),
            checkpoint_id: "cp_1".into(),
            provider_can_rollback: true,
        };
        assert_eq!(
            decide(&busy, rollback.clone(), 7002),
            Err(OrchestratorError::ThreadBusy("starting"))
        );
        let d = decide(&s, rollback, 7003).unwrap();
        assert!(matches!(
            d.effects.as_slice(),
            [OutboxEffect::RestoreCheckpoint { checkpoint_id, .. }] if checkpoint_id == "cp_1"
        ));

        let restored = |from: Option<u64>| OrchestrationCommand::CheckpointRestored {
            thread_id: "t1".into(),
            checkpoint_id: "cp_1".into(),
            truncate_from: from,
            added: 2,
            removed: 1,
        };
        assert_eq!(
            decide(&busy, restored(Some(6)), 7004),
            Err(OrchestratorError::ThreadBusy("starting"))
        );
        assert_eq!(
            decide(&s, restored(Some(1)), 7004),
            Err(OrchestratorError::InvalidOrdinal(1))
        );
        let d = decide(&s, restored(Some(6)), 7005).unwrap();
        assert!(matches!(
            d.events.first(),
            Some(DomainEvent::ThreadTruncated { thread_id, from_ordinal: 6 }) if thread_id == "t1"
        ));
        apply(&mut s, &d);
        let t = &s.threads["t1"];
        assert_eq!(t.provider_session_id, None);
        assert_eq!((t.diff_added, t.diff_removed), (2, 1));
        // Nothing after the checkpoint: no truncation, counters and session still reset.
        let d = decide(&s, restored(None), 7006).unwrap();
        assert!(
            !d.events
                .iter()
                .any(|e| matches!(e, DomainEvent::ThreadTruncated { .. }))
        );
    }

    #[test]
    fn worktree_relocated_moves_every_bound_thread_and_drops_sessions() {
        let mut s = base_state();
        let mk = |id: &str, wt: Option<&str>, sess: Option<&str>| {
            let mut t = s.threads["t1"].clone();
            t.id = id.into();
            t.worktree_path = wt.map(String::from);
            t.provider_session_id = sess.map(String::from);
            t
        };
        let threads = [
            mk("a", Some("/p/.fondation-worktrees/thr_a"), Some("s1")),
            mk("b", Some("/p/.fondation-worktrees/thr_a/api"), Some("s2")),
            mk("c", Some("/p/.fondation-worktrees/thr_ab"), Some("s3")),
            mk("d", None, Some("s4")),
        ];
        for t in threads {
            s.threads.insert(t.id.clone(), t);
        }
        let d = decide(
            &s,
            OrchestrationCommand::WorktreeRelocated {
                from_path: "/p/.fondation-worktrees/thr_a/".into(),
                to_path: "/data/worktrees/p-1/thr_a".into(),
            },
            8000,
        )
        .unwrap();
        apply(&mut s, &d);
        assert_eq!(d.events.len(), 2);
        assert_eq!(
            s.threads["a"].worktree_path.as_deref(),
            Some("/data/worktrees/p-1/thr_a")
        );
        assert_eq!(
            s.threads["b"].worktree_path.as_deref(),
            Some("/data/worktrees/p-1/thr_a/api")
        );
        assert_eq!(s.threads["a"].provider_session_id, None);
        assert_eq!(
            s.threads["c"].worktree_path.as_deref(),
            Some("/p/.fondation-worktrees/thr_ab")
        );
        assert_eq!(s.threads["c"].provider_session_id.as_deref(), Some("s3"));
        assert_eq!(s.threads["d"].provider_session_id.as_deref(), Some("s4"));
        let none = decide(
            &s,
            OrchestrationCommand::WorktreeRelocated {
                from_path: String::new(),
                to_path: "/x".into(),
            },
            8001,
        )
        .unwrap();
        assert!(none.events.is_empty());
    }

    // ── Chat reliability audit 2026-12-17, part B ──

    fn run(s: &mut OrchestratorState, cmd: OrchestrationCommand, at: i64) -> Decision {
        let d = decide(s, cmd, at).unwrap();
        apply(s, &d);
        d
    }

    fn approval_kind(req: &str) -> TurnItemKind {
        TurnItemKind::ApprovalRequest {
            request_id: req.into(),
            title: "Run".into(),
            command: None,
            hook_digest: None,
            subagent_name: None,
            decision: None,
            preview_path: None,
            preview_target: None,
        }
    }

    fn question_kind(req: &str) -> TurnItemKind {
        TurnItemKind::UserInputRequest {
            request_id: req.into(),
            prompt: "Which?".into(),
            options: vec![],
            answer: None,
            answer_attachments: vec![],
            multi_select: false,
            questions: vec![],
            answers: Default::default(),
            dismissible: false,
        }
    }

    fn secret_kind(req: &str) -> TurnItemKind {
        TurnItemKind::SecretRequest {
            request_id: req.into(),
            label: "Token".into(),
            delivery: "env".into(),
            answered: false,
            reason: String::new(),
            url: None,
            placeholder: None,
            fields: vec![],
            status: "pending".into(),
        }
    }

    fn feedback_kind(req: &str) -> TurnItemKind {
        TurnItemKind::FeedbackRequest {
            request_id: req.into(),
            prompt: "Send?".into(),
            response: None,
            preview: None,
            trace: None,
        }
    }

    fn open_req(run_id: &str, ordinal: u64, kind: TurnItemKind) -> OrchestrationCommand {
        OrchestrationCommand::ProviderRequestOpened {
            thread_id: "t1".into(),
            run_id: run_id.into(),
            item: TurnItem {
                id: format!("itm_{ordinal}"),
                thread_id: "t1".into(),
                run_id: run_id.into(),
                ordinal,
                created_at_ms: 0,
                updated_at_ms: 0,
                kind,
            },
        }
    }

    fn steer(id: &str) -> OrchestrationCommand {
        OrchestrationCommand::SteerRun {
            thread_id: "t1".into(),
            steer_id: id.into(),
            text: format!("steer {id}"),
            decline_pending_request: false,
        }
    }

    fn cancel() -> OrchestrationCommand {
        OrchestrationCommand::CancelRun {
            thread_id: "t1".into(),
            reason: "user_stop".into(),
        }
    }

    fn completed(run_id: &str) -> OrchestrationCommand {
        OrchestrationCommand::ProviderTurnCompleted {
            thread_id: "t1".into(),
            run_id: run_id.into(),
        }
    }

    fn captured(run_id: &str) -> OrchestrationCommand {
        OrchestrationCommand::CheckpointCaptured {
            thread_id: "t1".into(),
            run_id: run_id.into(),
            checkpoint_id: format!("cp_{run_id}"),
            git_ref: "none".into(),
            added: 3,
            removed: 1,
        }
    }

    fn state_of(s: &OrchestratorState) -> &RunState {
        &s.threads["t1"].run_state
    }

    fn delivered_steers(d: &Decision) -> Vec<String> {
        d.effects
            .iter()
            .filter_map(|e| match e {
                OutboxEffect::DeliverSteer { steer_id, .. } => Some(steer_id.clone()),
                _ => None,
            })
            .collect()
    }

    fn upserted(d: &Decision) -> Vec<&TurnItemKind> {
        d.events
            .iter()
            .filter_map(|e| match e {
                DomainEvent::TurnItemUpserted(i) => Some(&i.kind),
                _ => None,
            })
            .collect()
    }

    fn compact(s: &mut OrchestratorState) {
        run(
            s,
            OrchestrationCommand::TriggerCompaction {
                thread_id: "t1".into(),
                fork_session_id: "f1".into(),
            },
            5000,
        );
    }

    #[test]
    fn compaction_refuses_a_busy_thread_and_returns_to_the_state_before_it() {
        let mut s = base_state();
        send_and_start(&mut s, "r1", 1000);
        let busy = decide(
            &s,
            OrchestrationCommand::TriggerCompaction {
                thread_id: "t1".into(),
                fork_session_id: "f1".into(),
            },
            1100,
        );
        assert_eq!(busy, Err(OrchestratorError::ThreadBusy("running")));
        run(&mut s, completed("r1"), 1200);
        run(&mut s, captured("r1"), 1300);
        let before = state_of(&s).clone();
        assert!(matches!(before, RunState::Completed { .. }));

        // Failure: back to the finished turn, with a visible notice.
        compact(&mut s);
        assert!(
            matches!(state_of(&s), RunState::Compacting { resume_state: Some(r), .. } if **r == before)
        );
        let d = run(
            &mut s,
            OrchestrationCommand::CompactionFailed {
                thread_id: "t1".into(),
                message: "provider refused".into(),
            },
            5100,
        );
        assert_eq!(state_of(&s), &before);
        assert!(upserted(&d).iter().any(|k| matches!(k,
            TurnItemKind::SystemNotice { level, message }
                if level == "warning" && message.contains("provider refused"))));

        // A completion (or a second failure) that comes once the thread left `Compacting`
        // changes nothing.
        for late in [
            OrchestrationCommand::CompactionCompleted {
                thread_id: "t1".into(),
                tokens_before: 10,
                tokens_after: 5,
                background_fork: false,
            },
            OrchestrationCommand::CompactionFailed {
                thread_id: "t1".into(),
                message: "x".into(),
            },
        ] {
            let d = decide(&s, late, 5200).unwrap();
            assert!(d.events.is_empty() && d.effects.is_empty());
        }

        // Success: same state back, with the compaction row.
        compact(&mut s);
        let d = run(
            &mut s,
            OrchestrationCommand::CompactionCompleted {
                thread_id: "t1".into(),
                tokens_before: 10,
                tokens_after: 5,
                background_fork: false,
            },
            5300,
        );
        assert_eq!(state_of(&s), &before);
        assert!(
            upserted(&d)
                .iter()
                .any(|k| matches!(k, TurnItemKind::Compaction { .. }))
        );

        // A row written before `resume_state` existed goes back to idle.
        s.threads.get_mut("t1").unwrap().run_state = RunState::Compacting {
            run_id: "cmp_old".into(),
            fork_session_id: "f".into(),
            started_at_ms: 0,
            resume_state: None,
        };
        run(
            &mut s,
            OrchestrationCommand::CompactionFailed {
                thread_id: "t1".into(),
                message: String::new(),
            },
            5400,
        );
        assert_eq!(state_of(&s), &RunState::Idle);
    }

    /// B1: steers sent while a question, a secret or a feedback card waits go out once it is
    /// answered, as they already did for approvals.
    #[test]
    fn steers_queued_behind_any_request_are_delivered_on_answer() {
        let answers: Vec<(TurnItemKind, OrchestrationCommand)> = vec![
            (
                question_kind("q1"),
                OrchestrationCommand::RespondUserInput {
                    thread_id: "t1".into(),
                    request_id: "q1".into(),
                    answer: "A".into(),
                    attachments: vec![],
                    answers: Default::default(),
                },
            ),
            (
                secret_kind("q1"),
                OrchestrationCommand::RespondSecret {
                    thread_id: "t1".into(),
                    request_id: "q1".into(),
                    delivered_via: "memory:q1".into(),
                },
            ),
            (
                feedback_kind("q1"),
                OrchestrationCommand::RespondFeedback {
                    thread_id: "t1".into(),
                    request_id: "q1".into(),
                    response: "send".into(),
                },
            ),
            (
                approval_kind("q1"),
                OrchestrationCommand::RespondApproval {
                    thread_id: "t1".into(),
                    request_id: "q1".into(),
                    decision: ApprovalDecision::ApproveOnce,
                },
            ),
        ];
        for (kind, answer) in answers {
            let mut s = base_state();
            send_and_start(&mut s, "r1", 1000);
            run(&mut s, open_req("r1", 5, kind), 1010);
            run(&mut s, steer("s1"), 1020);
            let d = run(&mut s, answer, 1030);
            assert_eq!(delivered_steers(&d), vec!["s1".to_string()]);
            assert!(matches!(state_of(&s),
                RunState::Running { pending_steers, .. } if pending_steers.len() == 1));
            assert_eq!(s.threads["t1"].pending_approvals, 0);
        }
    }

    /// B2: deleting a working thread is refused like archiving it.
    #[test]
    fn delete_thread_refuses_a_working_thread() {
        let mut s = base_state();
        send_and_start(&mut s, "r1", 1000);
        let del = OrchestrationCommand::DeleteThread {
            thread_id: "t1".into(),
        };
        assert_eq!(
            decide(&s, del.clone(), 1100),
            Err(OrchestratorError::ThreadWorking)
        );
        run(&mut s, cancel(), 1200);
        assert!(decide(&s, del, 1300).is_ok());
    }

    /// B7: reports about a stopped or replaced run never touch the thread's current run.
    #[test]
    fn provider_reports_of_an_old_run_are_stale() {
        let mut s = base_state();
        send_and_start(&mut s, "r1", 1000);
        run(&mut s, cancel(), 1100);
        // Late rows of the stopped run: live ones are dropped, closing ones stay, rows with no
        // run id stay.
        let item = |run_id: &str, kind: TurnItemKind| OrchestrationCommand::ProviderItemUpserted {
            item: TurnItem {
                id: "x".into(),
                thread_id: "t1".into(),
                run_id: run_id.into(),
                ordinal: 9,
                created_at_ms: 0,
                updated_at_ms: 0,
                kind,
            },
        };
        let streaming = TurnItemKind::AssistantMessage {
            text: "par".into(),
            streaming: true,
        };
        let finished = TurnItemKind::AssistantMessage {
            text: "partial".into(),
            streaming: false,
        };
        assert!(
            decide(&s, item("r1", streaming.clone()), 1110)
                .unwrap()
                .events
                .is_empty()
        );
        assert_eq!(
            decide(&s, item("r1", finished), 1110).unwrap().events.len(),
            1
        );
        assert_eq!(
            decide(&s, item("", streaming.clone()), 1110)
                .unwrap()
                .events
                .len(),
            1
        );

        send_and_start(&mut s, "r2", 2000);
        let live = state_of(&s).clone();
        // The old run's start, request, usage limit and checkpoint change nothing.
        for (cmd, effects) in [
            (
                OrchestrationCommand::ProviderTurnStarted {
                    thread_id: "t1".into(),
                    run_id: "r1".into(),
                },
                0,
            ),
            (open_req("r1", 9, approval_kind("old")), 1),
            (
                OrchestrationCommand::ProviderUsageLimited {
                    thread_id: "t1".into(),
                    run_id: "r1".into(),
                    reset_at_ms: 9,
                    auto_resume: true,
                },
                0,
            ),
            (captured("r1"), 0),
        ] {
            let d = decide(&s, cmd, 2100).unwrap();
            assert!(d.events.is_empty(), "{d:?}");
            assert_eq!(d.effects.len(), effects);
        }
        // The old run's request is answered no, so its process does not hang on it.
        let d = decide(&s, open_req("r1", 9, approval_kind("old")), 2100).unwrap();
        assert!(matches!(d.effects.as_slice(),
            [OutboxEffect::ResolveProviderRequest { request_id, approved: false, .. }] if request_id == "old"));
        assert_eq!(state_of(&s), &live);
        // Rows of the current run still go through.
        assert_eq!(
            decide(&s, item("r2", streaming), 2110)
                .unwrap()
                .events
                .len(),
            1
        );
    }

    /// B11 side of B7: a secret asked outside any turn is a standalone card.
    #[test]
    fn standalone_secret_card_leaves_the_run_state_alone() {
        let mut s = base_state();
        run(
            &mut s,
            open_req(STANDALONE_REQUEST_RUN_ID, 3, secret_kind("sec")),
            1000,
        );
        assert_eq!(state_of(&s), &RunState::Idle);
        assert_eq!(s.threads["t1"].pending_approvals, 1);
        // A turn can still be sent while it waits.
        send_and_start(&mut s, "r1", 1100);
        run(
            &mut s,
            OrchestrationCommand::RespondSecret {
                thread_id: "t1".into(),
                request_id: "sec".into(),
                delivered_via: "memory:sec".into(),
            },
            1200,
        );
        assert!(matches!(state_of(&s), RunState::Running { .. }));
        assert_eq!(s.threads["t1"].pending_approvals, 0);
    }

    /// B8: Stop works while the checkpoint is captured; the capture still records its row.
    #[test]
    fn stop_while_awaiting_checkpoint_ends_the_run_and_keeps_the_checkpoint() {
        let mut s = base_state();
        send_and_start(&mut s, "r1", 1000);
        run(&mut s, completed("r1"), 1100);
        assert!(matches!(state_of(&s), RunState::AwaitingCheckpoint { .. }));
        let d = run(&mut s, cancel(), 1200);
        assert!(matches!(state_of(&s), RunState::Cancelled { run_id } if run_id == "r1"));
        assert!(d.effects.is_empty(), "the provider already finished");
        let d = run(&mut s, captured("r1"), 1300);
        assert!(matches!(state_of(&s), RunState::Cancelled { .. }));
        assert_eq!(s.threads["t1"].diff_added, 3);
        assert!(
            upserted(&d)
                .iter()
                .any(|k| matches!(k, TurnItemKind::Checkpoint { .. }))
        );
        assert!(
            !d.effects
                .iter()
                .any(|e| matches!(e, OutboxEffect::DrainTurnQueue { .. }))
        );
    }

    /// B9: Stop and failure close every open card of the run; a closed or unknown card takes no
    /// answer, and a card takes one answer only.
    #[test]
    fn stop_and_failure_close_open_cards_and_closed_cards_take_no_answer() {
        for end in [cancel(), failed("r1"), completed("r1")] {
            let mut s = base_state();
            send_and_start(&mut s, "r1", 1000);
            run(&mut s, open_req("r1", 5, approval_kind("a1")), 1010);
            run(&mut s, open_req("r1", 6, question_kind("q1")), 1020);
            run(&mut s, open_req("r1", 7, secret_kind("s1")), 1030);
            run(&mut s, open_req("r1", 8, feedback_kind("f1")), 1040);
            assert_eq!(s.threads["t1"].pending_approvals, 4);
            let d = run(&mut s, end, 1100);
            let kinds = upserted(&d);
            assert!(kinds.iter().any(|k| matches!(k, TurnItemKind::ApprovalRequest {
                decision: Some(ApprovalDecision::Deny { feedback: Some(f) }), .. } if f == "stopped")));
            assert!(
                kinds
                    .iter()
                    .any(|k| matches!(k, TurnItemKind::UserInputRequest {
                answer: Some(a), .. } if a == fondation_protocol::USER_INPUT_CLOSED))
            );
            assert!(
                kinds
                    .iter()
                    .any(|k| matches!(k, TurnItemKind::SecretRequest {
                answered: true, status, .. } if status == "cancelled"))
            );
            assert!(
                kinds
                    .iter()
                    .any(|k| matches!(k, TurnItemKind::FeedbackRequest {
                response: Some(r), .. } if r == "decline"))
            );
            let denied = d
                .effects
                .iter()
                .filter(|e| {
                    matches!(
                        e,
                        OutboxEffect::ResolveProviderRequest {
                            approved: false,
                            ..
                        }
                    )
                })
                .count();
            assert_eq!(denied, 4);
            assert!(s.open_requests.is_empty());
            assert_eq!(
                decide(
                    &s,
                    OrchestrationCommand::RespondApproval {
                        thread_id: "t1".into(),
                        request_id: "a1".into(),
                        decision: ApprovalDecision::ApproveOnce,
                    },
                    1200,
                ),
                Err(OrchestratorError::PendingRequestNotFound("a1".into()))
            );
        }

        // One answer per card, and only on its own thread.
        let mut s = base_state();
        send_and_start(&mut s, "r1", 1000);
        run(&mut s, open_req("r1", 5, feedback_kind("f1")), 1010);
        let answer = |thread: &str| OrchestrationCommand::RespondFeedback {
            thread_id: thread.into(),
            request_id: "f1".into(),
            response: "send".into(),
        };
        let mut t2 = s.threads["t1"].clone();
        t2.id = "t2".into();
        s.threads.insert("t2".into(), t2);
        assert!(decide(&s, answer("t2"), 1015).is_err());
        run(&mut s, answer("t1"), 1020);
        assert_eq!(
            decide(&s, answer("t1"), 1030),
            Err(OrchestratorError::PendingRequestNotFound("f1".into()))
        );
        assert_eq!(s.threads["t1"].pending_approvals, 0);
    }

    /// B10: with two approvals open, answering one keeps the run waiting on the other.
    #[test]
    fn parallel_approvals_keep_the_run_waiting_until_the_last_answer() {
        let mut s = base_state();
        send_and_start(&mut s, "r1", 1000);
        run(&mut s, open_req("r1", 5, approval_kind("a1")), 1010);
        run(&mut s, steer("s1"), 1015);
        run(&mut s, open_req("r1", 6, approval_kind("a2")), 1020);
        // The second request keeps the steer queued behind the first.
        assert!(
            matches!(state_of(&s), RunState::AwaitingInput { request_id, queued_steers, .. }
            if request_id == "a1" && queued_steers.len() == 1)
        );
        let approve = |req: &str| OrchestrationCommand::RespondApproval {
            thread_id: "t1".into(),
            request_id: req.into(),
            decision: ApprovalDecision::ApproveOnce,
        };
        let d = run(&mut s, approve("a1"), 1030);
        assert!(
            matches!(state_of(&s), RunState::AwaitingInput { request_id, .. } if request_id == "a2")
        );
        assert!(delivered_steers(&d).is_empty());
        let d = run(&mut s, approve("a2"), 1040);
        assert!(matches!(state_of(&s), RunState::Running { .. }));
        assert_eq!(delivered_steers(&d), vec!["s1".to_string()]);
        assert_eq!(s.threads["t1"].pending_approvals, 0);
    }

    /// B12: a run id the thread already ran under is refused.
    #[test]
    fn send_turn_refuses_a_run_id_already_used() {
        let mut s = base_state();
        send_and_start(&mut s, "r1", 1000);
        run(&mut s, completed("r1"), 1100);
        run(&mut s, captured("r1"), 1200);
        let again = OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t1".into(),
            run_id: "r1".into(),
            text: "again".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        };
        assert_eq!(
            decide(&s, again, 1300),
            Err(OrchestratorError::RunIdReused("r1".into()))
        );
    }

    /// B15: a failure after the provider completed the run adds no error row to a finished turn.
    #[test]
    fn failure_after_completion_is_stale() {
        let mut s = base_state();
        send_and_start(&mut s, "r1", 1000);
        run(&mut s, completed("r1"), 1100);
        assert!(decide(&s, failed("r1"), 1150).unwrap().events.is_empty());
        run(&mut s, captured("r1"), 1200);
        assert!(decide(&s, failed("r1"), 1250).unwrap().events.is_empty());
        assert!(matches!(state_of(&s), RunState::Completed { .. }));
    }

    #[test]
    fn undelivered_steer_becomes_the_next_queued_turn() {
        let mut s = base_state();
        send_and_start(&mut s, "r1", 1000);
        run(&mut s, steer("s1"), 1010);
        run(&mut s, steer("s2"), 1011);
        run(
            &mut s,
            OrchestrationCommand::ProviderSteerDelivered {
                thread_id: "t1".into(),
                steer_id: "s2".into(),
            },
            1012,
        );
        let undelivered = |id: &str, text: &str| OrchestrationCommand::SteerUndelivered {
            thread_id: "t1".into(),
            steer_id: id.into(),
            text: text.into(),
        };
        // A delivered steer stays as it is.
        assert!(
            decide(&s, undelivered("s2", ""), 1020)
                .unwrap()
                .events
                .is_empty()
        );
        let d = run(&mut s, undelivered("s1", ""), 1020);
        assert!(
            matches!(&d.events[0], DomainEvent::TurnQueued { queued, front: true, .. }
            if queued.text == "steer s1"
                && queued.sender.as_ref().is_some_and(|x| x.attribution == RETRY_ATTRIBUTION))
        );
        assert!(
            matches!(state_of(&s), RunState::Running { pending_steers, .. }
            if pending_steers.len() == 1 && pending_steers[0].steer_id == "s2")
        );
        assert_eq!(s.threads["t1"].queued_turns, 1);
        assert!(d.effects.is_empty(), "the queue drains when the run ends");

        // The run already ended and forgot the steer: the daemon's text is queued and drained.
        run(&mut s, cancel(), 1030);
        let d = run(&mut s, undelivered("s3", "late steer"), 1040);
        assert!(
            matches!(&d.events[0], DomainEvent::TurnQueued { queued, front: true, .. }
            if queued.text == "late steer")
        );
        assert_eq!(s.queued_turns["t1"][0].text, "late steer");
        assert!(matches!(
            d.effects.as_slice(),
            [OutboxEffect::DrainTurnQueue { .. }]
        ));
        // Unknown and no text: nothing.
        assert!(
            decide(&s, undelivered("s9", ""), 1050)
                .unwrap()
                .events
                .is_empty()
        );
    }
}
