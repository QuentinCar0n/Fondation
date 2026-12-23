//! Sub-agents (`AgentRunRow.swift`, `SubagentTimelineCard.swift`, `SubagentReportCard.swift`).

use super::item::{Item, Kind, Thread};
use crate::logic::swift_text::{trim, trim_lines};
use crate::logic::text::format::elapsed_timer;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum AgentRunState {
    Working,
    Waiting,
    Completed,
    Failed,
    Stopped,
    Idle,
    Queued,
    Paused,
    WaitingForSlot,
}

impl AgentRunState {
    pub(crate) fn of_thread(thread: &Thread) -> Self {
        let run = &thread.run_state;
        if run.is_working() {
            return Self::Working;
        }
        if run.is_awaiting_input() || thread.pending_approvals > 0 {
            return Self::Waiting;
        }
        match run.kind.as_str() {
            "completed" => Self::Completed,
            "failed" | "error" => Self::Failed,
            "cancelled" | "interrupted" => Self::Stopped,
            _ => Self::Idle,
        }
    }

    /// From the status of a card, when its thread is not known. No status: running.
    pub(crate) fn of_card(status: Option<&str>) -> Self {
        match status.unwrap_or("running") {
            "pending" | "running" | "starting" => Self::Working,
            "waiting" | "awaiting_input" | "awaiting_approval" | "waiting_for_input" => {
                Self::Waiting
            }
            "waiting_to_start" => Self::Queued,
            "waiting_for_slot" => Self::WaitingForSlot,
            "paused" => Self::Paused,
            "completed" | "done" => Self::Completed,
            "failed" | "error" => Self::Failed,
            "cancelled" | "interrupted" | "stopped" => Self::Stopped,
            _ => Self::Idle,
        }
    }
}

/// The status line of an agent: "Working · 2m 10s", "Done in 1m 5s", then the note. A working row
/// asks again every second.
#[uniffi::export]
pub fn agent_run_status(
    state: AgentRunState,
    started_at_ms: Option<i64>,
    ended_at_ms: Option<i64>,
    now_ms: i64,
    note: Option<String>,
) -> String {
    let timer = |from: i64, to: i64| elapsed_timer((to - from) / 1000);
    let base = match (state, started_at_ms, ended_at_ms) {
        (AgentRunState::Working, Some(s), _) => format!("Working · {}", timer(s, now_ms)),
        (AgentRunState::Working, ..) => "Working".into(),
        (AgentRunState::Waiting, ..) => "Waiting for you".into(),
        (AgentRunState::Completed, Some(s), Some(e)) if e > s => {
            format!("Done in {}", timer(s, e))
        }
        (AgentRunState::Completed, ..) => "Done".into(),
        (AgentRunState::Failed, ..) => "Failed".into(),
        (AgentRunState::Stopped, ..) => "Stopped".into(),
        (AgentRunState::Queued, ..) => "Waiting to start".into(),
        (AgentRunState::WaitingForSlot, ..) => "Waiting for a slot".into(),
        (AgentRunState::Paused, ..) => "Paused".into(),
        (AgentRunState::Idle, ..) => "Idle".into(),
    };
    match note.filter(|n| !n.is_empty()) {
        Some(note) => format!("{base} · {note}"),
        None => base,
    }
}

/// State of an agent's thread, from its `ThreadSummary` JSON (the Agents panel).
#[uniffi::export]
pub fn agent_run_state(thread_json: String) -> AgentRunState {
    let thread: Thread = serde_json::from_str(&thread_json).unwrap_or_default();
    AgentRunState::of_thread(&thread)
}

/// The title without the "[role] " the orchestrator puts first; the role, then "Subagent", when
/// nothing is left.
#[uniffi::export]
pub fn agent_clean_title(title: Option<String>, role: Option<String>) -> String {
    clean_title(title.as_deref(), role.as_deref())
}

pub(crate) fn clean_title(title: Option<&str>, role: Option<&str>) -> String {
    let mut t = trim(title.unwrap_or(""));
    if t.starts_with('[')
        && let Some((_, rest)) = t.split_once(']')
    {
        t = trim(rest);
    }
    let role = trim(role.unwrap_or(""));
    [t, role, "Subagent"]
        .into_iter()
        .find(|s| !s.is_empty())
        .unwrap_or("")
        .to_string()
}

/// A sub-agent card.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineSubagent {
    pub title: String,
    pub state: AgentRunState,
    pub started_at_ms: Option<i64>,
    pub ended_at_ms: Option<i64>,
    /// "Has a question", "Opened as a chat".
    pub note: Option<String>,
    /// Tap: opens this thread.
    pub child_thread_id: Option<String>,
    /// "Open as Chat" is offered.
    pub can_promote: bool,
}

const PROMOTED: &str = "promoted";

/// The daemon keeps this card in step with its agent: the card is the truth. An older daemon writes
/// no time, and a card opened as a chat no longer follows: the child thread is read instead.
pub(crate) fn is_live(kind: &Kind) -> bool {
    let status = kind.status.as_deref();
    status != Some(PROMOTED)
        && (kind.started_at_ms.is_some()
            || kind.ended_at_ms.is_some()
            || status == Some("waiting_to_start"))
}

pub(crate) fn wait_note(request: Option<&str>) -> Option<&'static str> {
    Some(match request? {
        "user_input" => "Has a question",
        "approval" => "Needs approval",
        "secret" => "Needs a secret",
        "feedback" => "Asks for feedback",
        _ => return None,
    })
}

pub(crate) fn subagent(item: &Item, child: Option<&Thread>) -> TimelineSubagent {
    let k = &item.kind;
    let status = k.status.as_deref();
    let live = is_live(k);
    let state = match child {
        Some(child) if !live => AgentRunState::of_thread(child),
        _ => AgentRunState::of_card(status),
    };
    let run = child.map(|c| &c.run_state);
    let started = run.and_then(|r| r.started_at_ms);
    let duration = run.and_then(|r| r.duration_ms);
    let note = if status == Some(PROMOTED) {
        Some("Opened as a chat")
    } else if state == AgentRunState::Waiting {
        wait_note(k.pending_request_kind.as_deref())
    } else {
        None
    };
    let title = child.map(|c| c.title.as_str()).or(k.title.as_deref());
    TimelineSubagent {
        title: clean_title(title, k.role.as_deref()),
        state,
        started_at_ms: if live {
            k.started_at_ms
        } else {
            started.or(Some(item.created_at_ms))
        },
        ended_at_ms: if live {
            k.ended_at_ms
        } else {
            started.zip(duration).map(|(s, d)| s + d as i64)
        },
        note: note.map(Into::into),
        child_thread_id: k.child_thread_id.clone(),
        can_promote: k.child_thread_id.is_some() && status != Some(PROMOTED),
    }
}

/// The result of a sub-agent in its parent chat.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineSubagentReport {
    pub title: String,
    /// "Done", "Failed" or "Stopped".
    pub outcome: String,
    pub failed: bool,
    /// Inline Markdown.
    pub summary: String,
    pub child_thread_id: Option<String>,
}

pub(crate) fn report(item: &Item) -> TimelineSubagentReport {
    let outcome = match item.kind.outcome.as_deref() {
        Some("failed") => "Failed",
        Some("cancelled") => "Stopped",
        _ => "Done",
    };
    TimelineSubagentReport {
        title: clean_title(item.kind.title.as_deref(), None),
        outcome: outcome.into(),
        failed: outcome == "Failed",
        summary: trim_lines(item.kind.summary.as_deref().unwrap_or("")).into(),
        child_thread_id: item.kind.child_thread_id.clone(),
    }
}
