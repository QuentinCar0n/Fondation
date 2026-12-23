//! Every active thread of the daemon in one read only list, for a chat that follows all the
//! others (`docs/specs/2026-12-23-control-chat.md`): who works, who waits for the user and for
//! what. Built from the in-memory orchestrator state, without a database read.
//!
//! It holds titles, states and times, never message content: no request text or command, no
//! failure message, no folder path, no provider session id.

use std::sync::Arc;

use axum::extract::{Query, State};
use axum::http::StatusCode;
use axum::routing::get;
use axum::{Json, Router};
use fondation_orchestrator::{OrchestratorState, run_started_at, thread_status};
use fondation_protocol::{RunState, ThreadMode, ThreadSummary, TurnItemKind, subagent_status};
use serde::{Deserialize, Serialize};

use crate::CoreRuntime;

/// Most threads one answer lists.
pub const MAX_LIMIT: usize = 1_000;
/// Threads `GET /api/threads/overview` lists without a `limit`.
const DEFAULT_LIMIT: usize = 200;
/// Longest `status_line` (characters).
const STATUS_LINE_MAX_CHARS: usize = 80;
/// Status of a thread that never ran, or is at rest with no result to show.
pub const IDLE: &str = "idle";

/// What a thread waits for from the user.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum WaitingFor {
    None,
    Approval,
    Question,
}

/// Why a thread needs the user, most urgent first (the order of the list). The same cases as
/// the push notifications of `mobile_push::classify_for`, a finished turn aside.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Attention {
    /// An approval or a question is open.
    Request,
    Failed,
    UsageLimit,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ThreadOverview {
    pub thread_id: String,
    pub title: String,
    pub project_id: String,
    /// `None`: the project row is gone.
    pub project_name: Option<String>,
    pub parent_thread_id: Option<String>,
    pub is_side_chat: bool,
    pub mode: ThreadMode,
    pub provider_instance_id: String,
    pub model_id: Option<String>,
    /// A `subagent_status` value, or [`IDLE`].
    pub status: String,
    pub waiting_for: WaitingFor,
    /// `ThreadSummary.pending_request_kind` while the thread waits: tells a secret or a link
    /// request from a plain approval.
    pub pending_request_kind: Option<String>,
    /// When the oldest open request of the current run appeared.
    pub waiting_since_ms: Option<i64>,
    /// `None` once a run ended, except for a sub-agent, whose card keeps it.
    pub started_at_ms: Option<i64>,
    /// Known for sub-agents only (their card); other threads have `duration_ms`.
    pub ended_at_ms: Option<i64>,
    /// Length of the last run, when it completed.
    pub duration_ms: Option<u64>,
    /// The launch phase while starting, the failure code once failed.
    pub status_line: Option<String>,
    pub needs_attention: bool,
    pub attention: Option<Attention>,
    pub queued_turns: u32,
    pub snoozed_until_ms: Option<i64>,
    pub updated_at_ms: i64,
}

/// Counts over every active thread, whatever the limit of the list.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct OverviewCounts {
    pub total: usize,
    pub needs_attention: usize,
    pub waiting: usize,
    /// A turn is under way and nothing is asked of the user.
    pub working: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Overview {
    pub counts: OverviewCounts,
    pub threads: Vec<ThreadOverview>,
}

/// The active threads (neither settled nor archived, as in the shell). Those that need the user
/// come first: open requests, the longest wait first, then failures, then usage limits. Then
/// the working ones, then the rest, the latest change first. At most `limit` (1 to
/// [`MAX_LIMIT`]) are listed.
pub fn build(state: &OrchestratorState, limit: usize) -> Overview {
    let mut threads: Vec<ThreadOverview> = state
        .threads
        .values()
        .filter(|t| t.settled_at_ms.is_none() && t.archived_at_ms.is_none())
        .map(|t| entry(state, t))
        .collect();
    let counts = OverviewCounts {
        total: threads.len(),
        needs_attention: threads.iter().filter(|t| t.needs_attention).count(),
        waiting: threads
            .iter()
            .filter(|t| t.waiting_for != WaitingFor::None)
            .count(),
        working: threads.iter().filter(|t| is_working(t)).count(),
    };
    threads.sort_by(|a, b| {
        rank(a)
            .cmp(&rank(b))
            .then_with(|| wait_key(a).cmp(&wait_key(b)))
            .then_with(|| b.updated_at_ms.cmp(&a.updated_at_ms))
            .then_with(|| a.thread_id.cmp(&b.thread_id))
    });
    threads.truncate(limit.clamp(1, MAX_LIMIT));
    Overview { counts, threads }
}

fn is_working(t: &ThreadOverview) -> bool {
    matches!(
        t.status.as_str(),
        subagent_status::RUNNING | subagent_status::WAITING_FOR_SLOT
    )
}

fn rank(t: &ThreadOverview) -> u8 {
    match t.attention {
        Some(Attention::Request) => 0,
        Some(Attention::Failed) => 1,
        Some(Attention::UsageLimit) => 2,
        None if is_working(t) => 3,
        None => 4,
    }
}

/// Oldest request first; a wait of unknown age comes after the known ones.
fn wait_key(t: &ThreadOverview) -> i64 {
    t.waiting_since_ms.unwrap_or(i64::MAX)
}

fn entry(state: &OrchestratorState, t: &ThreadSummary) -> ThreadOverview {
    let card = match state.subagent_cards.get(&t.id).map(|c| &c.kind) {
        Some(TurnItemKind::Subagent {
            status,
            started_at_ms,
            ended_at_ms,
            ..
        }) => Some((status.as_str(), *started_at_ms, *ended_at_ms)),
        _ => None,
    };
    let card_status = card.map(|(s, _, _)| s);
    let (status, pending) = match thread_status(t) {
        // Only the card knows that a sub-agent is held by a limit.
        Some((subagent_status::RUNNING, _))
            if card_status == Some(subagent_status::WAITING_FOR_SLOT) =>
        {
            (subagent_status::WAITING_FOR_SLOT, None)
        }
        Some(s) => s,
        None if card_status == Some(subagent_status::WAITING_TO_START) => {
            (subagent_status::WAITING_TO_START, None)
        }
        None => (IDLE, None),
    };
    let waiting_for = match (status, pending.as_deref()) {
        // The thread list's rule: "Input" for a question, "Approval" for any other request.
        (subagent_status::WAITING_FOR_INPUT, Some("user_input")) => WaitingFor::Question,
        (subagent_status::WAITING_FOR_INPUT, _) => WaitingFor::Approval,
        _ => WaitingFor::None,
    };
    let attention = match status {
        subagent_status::WAITING_FOR_INPUT => Some(Attention::Request),
        subagent_status::FAILED => Some(Attention::Failed),
        subagent_status::PAUSED => Some(Attention::UsageLimit),
        _ => None,
    };
    let run = fondation_orchestrator::current_run_id(&t.run_state);
    let waiting_since_ms = (waiting_for != WaitingFor::None)
        .then(|| {
            state
                .open_requests
                .values()
                .filter(|i| i.thread_id == t.id && Some(i.run_id.as_str()) == run)
                .map(|i| i.created_at_ms)
                .min()
        })
        .flatten();
    let ended = subagent_status::is_terminal(status);
    ThreadOverview {
        thread_id: t.id.clone(),
        title: t.title.clone(),
        project_id: t.project_id.clone(),
        project_name: state.projects.get(&t.project_id).map(|p| p.name.clone()),
        parent_thread_id: t.parent_thread_id.clone(),
        is_side_chat: t.is_side_chat,
        mode: t.mode,
        provider_instance_id: t.provider_instance_id.clone(),
        model_id: t.model_id.clone(),
        status: status.to_string(),
        waiting_for,
        pending_request_kind: pending,
        waiting_since_ms,
        started_at_ms: run_started_at(&t.run_state)
            .or_else(|| card.filter(|_| ended).and_then(|(_, started, _)| started)),
        ended_at_ms: card.filter(|_| ended).and_then(|(_, _, end)| end),
        duration_ms: match &t.run_state {
            RunState::Completed { duration_ms, .. } => Some(*duration_ms),
            _ => None,
        },
        status_line: status_line(&t.run_state),
        needs_attention: attention.is_some(),
        attention,
        queued_turns: t.queued_turns,
        snoozed_until_ms: t.snoozed_until_ms,
        updated_at_ms: t.updated_at_ms,
    }
}

/// The short label the run state carries. A failure's message can quote the agent's output, so
/// only its code is given.
fn status_line(state: &RunState) -> Option<String> {
    let line = match state {
        RunState::Starting { phase, .. } => phase,
        RunState::Failed { code, .. } => code,
        _ => return None,
    };
    let line: String = line.trim().chars().take(STATUS_LINE_MAX_CHARS).collect();
    (!line.is_empty()).then_some(line)
}

#[derive(Debug, Default, Deserialize)]
struct OverviewQuery {
    limit: Option<usize>,
}

/// `GET /api/threads/overview?limit=`.
async fn api_overview(
    State(rt): State<Arc<CoreRuntime>>,
    Query(q): Query<OverviewQuery>,
) -> Result<Json<Overview>, (StatusCode, String)> {
    let state = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(build(&state, q.limit.unwrap_or(DEFAULT_LIMIT))))
}

pub fn overview_router() -> Router<Arc<CoreRuntime>> {
    Router::new().route("/api/threads/overview", get(api_overview))
}

#[cfg(test)]
#[path = "overview_tests.rs"]
mod tests;
