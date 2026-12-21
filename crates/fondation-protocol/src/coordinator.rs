//! Coordinator chats (#12): a thread that stays free and hands real work to background
//! sub-agents (`docs/specs/2026-12-21-coordinator-chat.md`).

use serde::{Deserialize, Serialize};

/// `ThreadSummary.mode`. A mode this build does not know reads as `Normal`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case", from = "ThreadModeWire")]
pub enum ThreadMode {
    #[default]
    Normal,
    /// The chat gets the `fondation-agents` MCP server and the coordinator note: it answers
    /// quick questions and starts sub-agents for the rest.
    Coordinator,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum ThreadModeWire {
    Coordinator,
    #[serde(other)]
    Normal,
}

impl From<ThreadModeWire> for ThreadMode {
    fn from(w: ThreadModeWire) -> Self {
        match w {
            ThreadModeWire::Coordinator => ThreadMode::Coordinator,
            ThreadModeWire::Normal => ThreadMode::Normal,
        }
    }
}

impl ThreadMode {
    pub fn is_normal(&self) -> bool {
        *self == ThreadMode::Normal
    }
}

/// Status a sub-agent card shows (`TurnItemKind::Subagent.status`).
pub mod subagent_status {
    /// Held by the per-chat limit: its task waits in its queue.
    pub const WAITING_TO_START: &str = "waiting_to_start";
    pub const RUNNING: &str = "running";
    /// Waits for an approval or an answer (`pending_request_kind` says which).
    pub const WAITING_FOR_INPUT: &str = "waiting_for_input";
    pub const PAUSED: &str = "paused";
    pub const COMPLETED: &str = "completed";
    pub const FAILED: &str = "failed";
    pub const CANCELLED: &str = "cancelled";
    /// The child's turn waits for a free running-turn slot of its provider account.
    pub const WAITING_FOR_SLOT: &str = "waiting_for_slot";
    /// The child was opened as a chat of its own: the card stops following it.
    pub const PROMOTED: &str = "promoted";

    /// The child's turn is over: the card shows its end and a report is written.
    pub fn is_terminal(status: &str) -> bool {
        matches!(status, COMPLETED | FAILED | CANCELLED)
    }

    /// The child holds one of its chat's running slots.
    pub fn is_live(status: &str) -> bool {
        matches!(
            status,
            RUNNING | WAITING_FOR_INPUT | PAUSED | WAITING_FOR_SLOT
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_unknown_mode_reads_as_normal() {
        let m: ThreadMode = serde_json::from_str("\"future_mode\"").unwrap();
        assert_eq!(m, ThreadMode::Normal);
        let c: ThreadMode = serde_json::from_str("\"coordinator\"").unwrap();
        assert_eq!(c, ThreadMode::Coordinator);
        assert_eq!(serde_json::to_string(&c).unwrap(), "\"coordinator\"");
    }
}
