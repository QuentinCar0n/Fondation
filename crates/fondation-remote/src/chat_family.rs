//! Which chats belong to an agent's chat (#28): the tasks it delegated, at any depth, and the chats
//! it started itself. A fork and a side chat name their source as parent, and they are chats of
//! their own.

use std::collections::HashSet;

use fondation_orchestrator::OrchestratorState;
use fondation_protocol::ThreadSummary;
use fondation_store::{STARTED_BY_KEY, StoreError};
use serde_json::json;

use crate::{FondationRuntime, agent_tokens, now_ms};

/// The chat that delegated `t`, if one did.
pub fn delegated_by(t: &ThreadSummary) -> Option<&str> {
    if t.is_side_chat || t.link_origin.as_deref() == Some("fork") {
        return None;
    }
    t.parent_thread_id.as_deref()
}

/// Every task delegated below `root` (children, grandchildren, ...), without `root`.
pub fn delegated_below(state: &OrchestratorState, root: &str) -> HashSet<String> {
    let mut family: HashSet<String> = HashSet::from([root.to_string()]);
    for _ in 0..64 {
        let before = family.len();
        for t in state.threads.values() {
            if delegated_by(t).is_some_and(|p| family.contains(p)) {
                family.insert(t.id.clone());
            }
        }
        if family.len() == before {
            break;
        }
    }
    family.remove(root);
    family
}

/// Notes that the agent of this call started chat `id`. Nothing when the app started it.
pub fn note_started(rt: &FondationRuntime, id: &str) {
    let Some(by) = agent_tokens::calling_thread() else {
        return;
    };
    let key = format!("{STARTED_BY_KEY}{id}");
    if let Err(e) = rt.store.put_kv(&key, &json!(by), now_ms()) {
        tracing::warn!(thread_id = %id, error = %e, "chat_starter_not_noted");
    }
}

/// The chat whose agent delegated `t` or started it.
pub fn parent_of(rt: &FondationRuntime, t: &ThreadSummary) -> Result<Option<String>, StoreError> {
    if let Some(by) = delegated_by(t) {
        return Ok(Some(by.to_string()));
    }
    let row = rt.store.get_kv(&format!("{STARTED_BY_KEY}{}", t.id))?;
    Ok(row.and_then(|v| v.as_str().map(str::to_string)))
}

fn started_by(rt: &FondationRuntime, id: &str) -> Option<String> {
    let row = rt.store.get_kv(&format!("{STARTED_BY_KEY}{id}")).ok()??;
    row.as_str().map(str::to_string)
}

/// Whether chat `id` is `caller`, a task delegated below it, or a chat that it or such a task
/// started. This lets an agent follow a chat. It does not let it answer the chat's requests:
/// see [`delegated_below`].
pub fn belongs_to(
    rt: &FondationRuntime,
    state: &OrchestratorState,
    id: &str,
    caller: &str,
) -> bool {
    let mut at = id.to_string();
    for _ in 0..64 {
        if at == caller {
            return true;
        }
        let up = state
            .threads
            .get(&at)
            .and_then(delegated_by)
            .map(str::to_string)
            .or_else(|| started_by(rt, &at));
        match up {
            Some(up) => at = up,
            None => return false,
        }
    }
    false
}
