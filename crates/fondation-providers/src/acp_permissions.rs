//! Agent-to-client requests of an ACP agent (`session/request_permission`, `fs/*`, `terminal/*`).
//!
//! An ACP agent that sends a request waits for the answer: a request nobody answers leaves the
//! turn on "Working" forever. `session/request_permission` becomes the same approval card as
//! Claude's and Codex's (answered by `resolve_request`); every other method gets a JSON-RPC
//! `-32601` error at once (Fondation advertises no client capability).

use std::collections::HashMap;

use fondation_protocol::{TurnItem, TurnItemKind};
use serde_json::{Value, json};

pub use crate::claude_permissions::{APPROVE_SESSION_TEXT, SharedStdin};

/// The agent's permission request method.
pub const PERMISSION_METHOD: &str = "session/request_permission";

/// One permission request waiting for the user.
pub struct PendingAcpPermission {
    pub thread_id: String,
    /// JSON-RPC `id` of the agent's request (answered with the same id).
    pub rpc_id: Value,
    /// `options` of the request (`optionId`, `kind`).
    pub params: Value,
    pub stdin: SharedStdin,
    /// The approval card, shown as closed when the request ends unanswered.
    pub item: TurnItem,
}

/// Open ACP permission requests of one adapter, by card `request_id`.
#[derive(Default)]
pub struct AcpPermissionRegistry {
    pending: parking_lot::Mutex<HashMap<String, PendingAcpPermission>>,
    /// Cards Stop answered, closed when the turn ends.
    closed: parking_lot::Mutex<Vec<TurnItem>>,
}

impl AcpPermissionRegistry {
    pub fn insert(&self, card_request_id: String, p: PendingAcpPermission) {
        self.pending.lock().insert(card_request_id, p);
    }

    pub fn take(&self, card_request_id: &str) -> Option<PendingAcpPermission> {
        self.pending.lock().remove(card_request_id)
    }

    /// Removes and returns every open request of the thread.
    pub fn drain_thread(&self, thread_id: &str) -> Vec<PendingAcpPermission> {
        let mut map = self.pending.lock();
        let ids: Vec<String> = map
            .iter()
            .filter(|(_, p)| p.thread_id == thread_id)
            .map(|(k, _)| k.clone())
            .collect();
        ids.into_iter().filter_map(|k| map.remove(&k)).collect()
    }

    /// Keeps the cards of requests Stop answered until the turn's end closes them.
    pub fn park_closed(&self, items: impl IntoIterator<Item = TurnItem>) {
        self.closed.lock().extend(items);
    }

    /// Cards of the thread parked by [`Self::park_closed`].
    pub fn take_closed(&self, thread_id: &str) -> Vec<TurnItem> {
        let mut all = self.closed.lock();
        let (mine, rest): (Vec<TurnItem>, Vec<TurnItem>) =
            all.drain(..).partition(|i| i.thread_id == thread_id);
        *all = rest;
        mine
    }

    pub fn open_count(&self, thread_id: &str) -> usize {
        self.pending
            .lock()
            .values()
            .filter(|p| p.thread_id == thread_id)
            .count()
    }
}

/// The approval card of a permission request.
pub fn card_kind(card_request_id: &str, params: &Value) -> TurnItemKind {
    let call = params.get("toolCall").cloned().unwrap_or(json!({}));
    let title = call
        .get("title")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|t| !t.is_empty())
        .unwrap_or("Allow tool call")
        .to_string();
    let raw = call.get("rawInput");
    let command = raw
        .and_then(|r| r.get("command"))
        .and_then(|c| match c {
            Value::String(s) => Some(s.clone()),
            Value::Array(a) => Some(
                a.iter()
                    .filter_map(Value::as_str)
                    .collect::<Vec<_>>()
                    .join(" "),
            ),
            _ => None,
        })
        .or_else(|| {
            raw.filter(|r| !r.is_null() && **r != json!({}))
                .map(|r| r.to_string().chars().take(4000).collect())
        });
    TurnItemKind::ApprovalRequest {
        request_id: card_request_id.to_string(),
        title,
        command,
        hook_digest: None,
        subagent_name: None,
        decision: None,
        preview_path: None,
        preview_target: None,
    }
}

/// Result of a permission request for the user's decision: the option of the matching kind
/// (`allow_always` for "Allow for this session", else `allow_once`; `reject_once` to deny), or
/// `cancelled` when the agent offered no such option.
pub fn decision_result(params: &Value, approved: bool, session: bool) -> Value {
    let options: Vec<(&str, &str)> = params
        .get("options")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(|o| {
                    Some((
                        o.get("optionId")?.as_str()?,
                        o.get("kind").and_then(Value::as_str).unwrap_or(""),
                    ))
                })
                .collect()
        })
        .unwrap_or_default();
    let wanted: &[&str] = match (approved, session) {
        (true, true) => &["allow_always", "allow_once"],
        (true, false) => &["allow_once", "allow_always"],
        (false, _) => &["reject_once", "reject_always"],
    };
    let pick = wanted
        .iter()
        .find_map(|k| options.iter().find(|(_, kind)| kind == k))
        .map(|(id, _)| *id);
    match pick {
        Some(id) => json!({ "outcome": { "outcome": "selected", "optionId": id } }),
        None => cancelled_result(),
    }
}

/// Result of a request withdrawn by Stop.
pub fn cancelled_result() -> Value {
    json!({ "outcome": { "outcome": "cancelled" } })
}

/// The stdin line answering request `rpc_id` with `result`.
pub fn response_line(rpc_id: &Value, result: Value) -> String {
    let mut line = json!({ "jsonrpc": "2.0", "id": rpc_id, "result": result }).to_string();
    line.push('\n');
    line
}

/// The JSON-RPC error answering a request method Fondation does not serve.
pub fn method_not_found_line(rpc_id: &Value, method: &str) -> String {
    let mut line = json!({
        "jsonrpc": "2.0",
        "id": rpc_id,
        "error": { "code": -32601, "message": format!("Method not found: {method}") },
    })
    .to_string();
    line.push('\n');
    line
}

#[cfg(test)]
mod tests {
    use super::*;

    fn params() -> Value {
        json!({
            "sessionId": "s",
            "toolCall": { "toolCallId": "c1", "title": "Run ls", "rawInput": { "command": "ls -la" } },
            "options": [
                { "optionId": "a1", "name": "Allow", "kind": "allow_once" },
                { "optionId": "a2", "name": "Always", "kind": "allow_always" },
                { "optionId": "r1", "name": "Reject", "kind": "reject_once" }
            ]
        })
    }

    #[test]
    fn decisions_pick_the_option_of_the_matching_kind() {
        let p = params();
        assert_eq!(
            decision_result(&p, true, false)["outcome"]["optionId"],
            "a1"
        );
        assert_eq!(decision_result(&p, true, true)["outcome"]["optionId"], "a2");
        assert_eq!(
            decision_result(&p, false, false)["outcome"]["optionId"],
            "r1"
        );
        let none = json!({ "options": [] });
        assert_eq!(decision_result(&none, true, false), cancelled_result());
    }

    #[test]
    fn card_shows_the_title_and_command() {
        let TurnItemKind::ApprovalRequest { title, command, .. } = card_kind("apr_1", &params())
        else {
            panic!("not an approval card");
        };
        assert_eq!(title, "Run ls");
        assert_eq!(command.as_deref(), Some("ls -la"));
    }

    #[test]
    fn unknown_methods_get_a_method_not_found_error() {
        let line = method_not_found_line(&json!(7), "fs/read_text_file");
        let v: Value = serde_json::from_str(line.trim()).unwrap();
        assert_eq!(v["id"], 7);
        assert_eq!(v["error"]["code"], -32601);
    }
}
