//! What the agent session of a chat knows of its session notes, kept across a daemon restart.
//!
//! An ACP agent has no system prompt: it gets the notes in its first prompt, and again when they
//! change, as when Coordinator Mode is turned on (#12). The adapter knows what it sent only while
//! the daemon runs. Without this row, a restart would send the same notes a second time (#15), or
//! hide a change from the agent.

use fondation_providers::{ProviderAdapter, TurnRequest, notes_mark};
use fondation_store::{FondationStore, SESSION_NOTES_KEY};
use serde::{Deserialize, Serialize};

use crate::coordinator_mcp;

#[derive(Serialize, Deserialize, PartialEq)]
struct Row {
    session: String,
    mark: String,
}

fn load(store: &FondationStore, thread_id: &str) -> Option<Row> {
    let row = store.get_kv(&format!("{SESSION_NOTES_KEY}{thread_id}"));
    serde_json::from_value(row.ok()??).ok()
}

/// Before a turn: gives the adapter the mark kept for the session it resumes.
pub(crate) fn restore(store: &FondationStore, adapter: &dyn ProviderAdapter, req: &TurnRequest) {
    let Some(session) = req.provider_session_id.as_deref() else {
        return;
    };
    if adapter.session_notes_mark(session).is_some() {
        return;
    }
    let mark = match load(store, &req.thread_id) {
        Some(row) if row.session == session => row.mark,
        // A session of a version that kept no mark. It got its notes when it started, but maybe
        // not the coordinator note, which such a version did not send to an open session.
        _ => {
            let coordinator = coordinator_mcp::note_of(&req.thread_id);
            let mut notes = req.session_mcp.notes.clone();
            notes.retain(|n| n != coordinator);
            notes_mark(&notes)
        }
    };
    adapter.restore_session_notes_mark(session, mark);
}

/// After a turn: keeps the mark of what the session of the chat got last.
pub(crate) fn save(store: &FondationStore, adapter: &dyn ProviderAdapter, thread_id: &str) {
    let session = store
        .load_orchestrator_state()
        .ok()
        .and_then(|st| st.threads.get(thread_id)?.provider_session_id.clone());
    let Some(session) = session else {
        return;
    };
    let Some(mark) = adapter.session_notes_mark(&session) else {
        return;
    };
    let row = Row { session, mark };
    if load(store, thread_id).as_ref() == Some(&row) {
        return;
    }
    let key = format!("{SESSION_NOTES_KEY}{thread_id}");
    let now_ms = chrono::Utc::now().timestamp_millis();
    if let Err(e) = store.put_kv(&key, &serde_json::json!(row), now_ms) {
        tracing::warn!(thread_id = %thread_id, error = %e, "session_notes_not_saved");
    }
}
