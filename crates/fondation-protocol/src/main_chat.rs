//! The main chat (#28): one conversation that oversees every other chat of the daemon.
//! Contract: docs/specs/2026-12-23-main-chat.md.

use serde::{Deserialize, Serialize};

use crate::{ArtifactCard, MediaFile};

/// Name of the main chat. The only place that spells it: the owner has not decided it yet.
pub const MAIN_CHAT_NAME: &str = "Main chat";
/// Thread id of the main chat. A fixed id is what makes a second one impossible.
pub const MAIN_CHAT_ID: &str = "thr_main_chat";
/// `link_origin` of the main chat.
pub const MAIN_CHAT_ORIGIN: &str = "main_chat";
/// `link_origin` of a chat the main chat started.
pub const MAIN_CHAT_STARTED_ORIGIN: &str = "main_chat_started";

/// What a [`ChatUpdate`] says. Text on the wire: an app that meets a value it does not know shows
/// the title and `detail`.
pub mod chat_event {
    /// A question, an approval or a plan waits for the person.
    pub const NEEDS_DECISION: &str = "needs_decision";
    /// The chat cannot go on by itself (usage limit, a request that ended with no answer).
    pub const BLOCKED: &str = "blocked";
    pub const FAILED: &str = "failed";
    pub const FINISHED: &str = "finished";
}

/// A `chat_updates` item: what happened in other chats, written by the daemon without a model.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatUpdates {
    /// One line per chat and state; several when they came close together.
    pub updates: Vec<ChatUpdate>,
    /// Finished or failed chats left out of a very large group.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub more: u32,
}

fn is_zero(n: &u32) -> bool {
    *n == 0
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatUpdate {
    /// Stable for one state of one chat. The same key never comes twice.
    pub key: String,
    /// See [`chat_event`].
    pub event: String,
    pub thread_id: String,
    pub title: String,
    pub project_id: String,
    pub project_name: String,
    pub run_id: String,
    pub at_ms: i64,
    /// What to decide, for `needs_decision`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub decision: Option<ChatDecision>,
    /// Why it failed or is blocked, or the start of the final answer. Text written by the other
    /// chat: show it as plain text.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    /// When a usage limit resets.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reset_at_ms: Option<i64>,
    /// Set once the state is over (answered here or elsewhere, resumed, stopped).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cleared_at_ms: Option<i64>,
    /// Media and artifacts of the finished turn. They stay in the other chat, nothing is copied.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub refs: Vec<ChatRef>,
}

/// The exact decision a chat waits for.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatDecision {
    /// `approval`, `user_input`, `secret`, `feedback`, `plan`, `link`, `handoff`...
    pub kind: String,
    /// The request to answer, or the plan's item id for `plan`.
    pub request_id: String,
    pub question: String,
    /// The command an approval is about.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
    /// The possible answers, in the order the chat gave them.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub options: Vec<String>,
    /// Questions asked at once in the same request (1 for most).
    #[serde(default = "one")]
    pub question_count: u32,
}

fn one() -> u32 {
    1
}

/// A media or artifact item of another chat.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatRef {
    pub item_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    /// Files of a `media` item (at most 4): sizes and hashes, never the bytes.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub media: Vec<MediaFile>,
    /// Identity of an artifact. Its page is read from `/api/artifacts/{id}`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub artifact: Option<ArtifactCard>,
}

/// Live event: the main chat's agent opens a chat on the person's screen.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MainChatOpen {
    pub thread_id: String,
    /// The device that shows the main chat (`/api/notifications/presence`), when one does. Only
    /// that device opens the chat.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device_id: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{DomainEvent, TurnItemKind};

    #[test]
    fn an_update_reads_and_writes_the_same() {
        let v = serde_json::json!({
            "type": "chat_updates",
            "updates": [{
                "key": "req:q1", "event": "needs_decision", "thread_id": "thr_1",
                "title": "Fix login", "project_id": "p1", "project_name": "Web",
                "run_id": "run_1", "at_ms": 10,
                "decision": {
                    "kind": "user_input", "request_id": "q1", "question": "Which database?",
                    "options": ["sqlite", "postgres"], "question_count": 1
                }
            }]
        });
        let kind: TurnItemKind = serde_json::from_value(v.clone()).unwrap();
        assert!(matches!(&kind, TurnItemKind::ChatUpdates(u) if u.updates.len() == 1));
        assert_eq!(serde_json::to_value(&kind).unwrap(), v);
        let rmp = rmp_serde::to_vec_named(&kind).unwrap();
        assert_eq!(rmp_serde::from_slice::<TurnItemKind>(&rmp).unwrap(), kind);
    }

    #[test]
    fn the_open_event_names_the_chat_and_the_device() {
        let ev = DomainEvent::MainChatOpen(MainChatOpen {
            thread_id: "thr_1".into(),
            device_id: Some("mac-1".into()),
        });
        assert_eq!(
            serde_json::to_value(&ev).unwrap(),
            serde_json::json!({
                "type": "main_chat.open", "thread_id": "thr_1", "device_id": "mac-1"
            })
        );
    }
}
