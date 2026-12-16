//! Approvals of a Codex turn (`codex app-server`), shown as the same cards as Claude's.
//!
//! With `approvalPolicy: "untrusted"` (Supervised) or `"on-request"`, the app-server sends a
//! JSON-RPC *request* before it runs a command or applies a patch, and waits for the answer.
//! Before this module the adapter never read those requests: the turn stayed `running` forever
//! (E2E pilot 2026-12-15, blocker 1). Methods, params and decisions come from the installed CLI's
//! own schema (`codex app-server generate-json-schema`, codex-cli 0.177):
//!
//! - `item/commandExecution/requestApproval` (`command`, `cwd`, `reason`, `availableDecisions`):
//!   decisions `accept`, `acceptForSession`, `decline` (the turn goes on), `cancel` (the turn is
//!   interrupted).
//! - `item/fileChange/requestApproval` (`itemId`, `reason`, `grantRoot`): same decisions. The
//!   files are those of the `fileChange` item started just before (see `codex_items`).
//! - `item/permissions/requestApproval` (`permissions`, `reason`): the answer grants the asked
//!   profile for the turn or the session, or nothing.
//! - Legacy `execCommandApproval` / `applyPatchApproval`: `approved`, `approved_for_session`,
//!   `denied`, `abort`.
//!
//! Any other server request (user input forms, MCP elicitations, dynamic tools, token refresh)
//! gets an answer at once, so Codex never waits on a request nobody will see.
//!
//! Like Claude's cards, a Codex card waits for the user: no timer answers it. Stop answers every
//! open card with `cancel` and interrupts the turn (see `CodexAppServerAdapter::cancel_turn`);
//! a card Codex settles on its own (`serverRequest/resolved`) is forgotten.

use std::collections::HashMap;

use fondation_protocol::TurnItemKind;
use serde_json::{Value, json};

pub use crate::claude_permissions::{APPROVE_SESSION_TEXT, SharedStdin};

/// Most characters of a command or file list shown on the card.
const CARD_DETAIL_MAX: usize = 4000;

/// Server request methods answered by an approval card.
pub const APPROVAL_METHODS: [&str; 5] = [
    "item/commandExecution/requestApproval",
    "item/fileChange/requestApproval",
    "item/permissions/requestApproval",
    "execCommandApproval",
    "applyPatchApproval",
];

/// Whether `method` is a server request this adapter shows as an approval card.
pub fn is_approval_method(method: &str) -> bool {
    APPROVAL_METHODS.contains(&method)
}

/// One Codex approval request waiting for the user.
pub struct PendingCodexApproval {
    pub thread_id: String,
    /// JSON-RPC `id` of the app-server request (answered with the same id, number or string).
    pub rpc_id: Value,
    pub method: String,
    pub params: Value,
    pub stdin: SharedStdin,
}

/// Open Codex approvals of one adapter, by card `request_id`.
#[derive(Default)]
pub struct CodexApprovalRegistry {
    pending: parking_lot::Mutex<HashMap<String, PendingCodexApproval>>,
}

impl CodexApprovalRegistry {
    pub fn insert(&self, card_request_id: String, p: PendingCodexApproval) {
        self.pending.lock().insert(card_request_id, p);
    }

    pub fn take(&self, card_request_id: &str) -> Option<PendingCodexApproval> {
        self.pending.lock().remove(card_request_id)
    }

    /// Drops the request Codex settled itself (`serverRequest/resolved`).
    pub fn forget_rpc(&self, thread_id: &str, rpc_id: &Value) {
        self.pending
            .lock()
            .retain(|_, p| !(p.thread_id == thread_id && &p.rpc_id == rpc_id));
    }

    /// Removes and returns every open request of the thread.
    pub fn drain_thread(&self, thread_id: &str) -> Vec<PendingCodexApproval> {
        let mut map = self.pending.lock();
        let ids: Vec<String> = map
            .iter()
            .filter(|(_, p)| p.thread_id == thread_id)
            .map(|(k, _)| k.clone())
            .collect();
        ids.into_iter().filter_map(|k| map.remove(&k)).collect()
    }

    pub fn open_count(&self, thread_id: &str) -> usize {
        self.pending
            .lock()
            .values()
            .filter(|p| p.thread_id == thread_id)
            .count()
    }
}

fn cut(s: &str) -> String {
    if s.chars().count() <= CARD_DETAIL_MAX {
        s.to_string()
    } else {
        let head: String = s.chars().take(CARD_DETAIL_MAX).collect();
        format!("{head}…")
    }
}

/// The command a shell wrapper runs: `/bin/zsh -lc 'ls -la'` reads `ls -la`. Other text is
/// returned as is.
pub fn unwrap_shell(command: &str) -> String {
    let c = command.trim();
    for shell in ["/bin/zsh", "/bin/bash", "/bin/sh", "zsh", "bash", "sh"] {
        for flag in [" -lc ", " -c "] {
            let Some(rest) = c.strip_prefix(shell).and_then(|r| r.strip_prefix(flag)) else {
                continue;
            };
            let rest = rest.trim();
            if rest.len() >= 2 && rest.starts_with('\'') && rest.ends_with('\'') {
                return rest[1..rest.len() - 1].replace("'\\''", "'");
            }
            if rest.len() >= 2 && rest.starts_with('"') && rest.ends_with('"') {
                return rest[1..rest.len() - 1].replace("\\\"", "\"");
            }
            return rest.to_string();
        }
    }
    c.to_string()
}

/// Command text of an approval request: v2 `command` is a string, legacy `command` an argv.
fn request_command(params: &Value) -> Option<String> {
    match params.get("command") {
        Some(Value::String(s)) if !s.trim().is_empty() => Some(unwrap_shell(s)),
        Some(Value::Array(argv)) => {
            let parts: Vec<&str> = argv.iter().filter_map(Value::as_str).collect();
            if parts.len() == 3 && (parts[1] == "-lc" || parts[1] == "-c") {
                Some(parts[2].to_string())
            } else if parts.is_empty() {
                None
            } else {
                Some(parts.join(" "))
            }
        }
        _ => None,
    }
}

/// Title and detail of the card. `files` lists the paths of the `fileChange` item the request
/// is about (v2 requests carry only the item id).
pub fn card_text(method: &str, params: &Value, files: &[String]) -> (String, Option<String>) {
    let reason = params
        .get("reason")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|r| !r.is_empty());
    let with_reason = |detail: Option<String>| match (detail, reason) {
        (Some(d), Some(r)) => Some(format!("{d}\n\n{r}")),
        (Some(d), None) => Some(d),
        (None, Some(r)) => Some(r.to_string()),
        (None, None) => None,
    };
    let (title, detail) = match method {
        "item/commandExecution/requestApproval" | "execCommandApproval" => {
            let network = params
                .get("networkApprovalContext")
                .is_some_and(|n| !n.is_null());
            let title = if network {
                "Allow network access"
            } else {
                "Run command"
            };
            (title.to_string(), with_reason(request_command(params)))
        }
        "item/fileChange/requestApproval" | "applyPatchApproval" => {
            let mut paths: Vec<String> = files.to_vec();
            if let Some(map) = params.get("fileChanges").and_then(Value::as_object) {
                paths.extend(map.keys().cloned());
            }
            if let Some(root) = params.get("grantRoot").and_then(Value::as_str) {
                paths.push(format!("Write access under {root}"));
            }
            let title = if paths.len() == 1 {
                "Edit file"
            } else {
                "Edit files"
            };
            let detail = (!paths.is_empty()).then(|| paths.join("\n"));
            (title.to_string(), with_reason(detail))
        }
        "item/permissions/requestApproval" => {
            let p = params.get("permissions").cloned().unwrap_or(json!({}));
            let mut lines = Vec::new();
            if p.pointer("/network/enabled").and_then(Value::as_bool) == Some(true) {
                lines.push("Network access".to_string());
            }
            for key in ["write", "read"] {
                if let Some(a) = p
                    .pointer(&format!("/fileSystem/{key}"))
                    .and_then(Value::as_array)
                {
                    for path in a.iter().filter_map(Value::as_str) {
                        lines.push(format!(
                            "{} {path}",
                            if key == "write" { "Write" } else { "Read" }
                        ));
                    }
                }
            }
            if lines.is_empty() && p != json!({}) {
                lines.push(p.to_string());
            }
            let detail = (!lines.is_empty()).then(|| lines.join("\n"));
            ("Grant permissions".to_string(), with_reason(detail))
        }
        other => (format!("Allow {other}"), with_reason(None)),
    };
    (title, detail.map(|d| cut(&d)))
}

/// The approval card of a Codex request.
pub fn approval_kind(
    card_request_id: &str,
    method: &str,
    params: &Value,
    files: &[String],
) -> TurnItemKind {
    let (title, command) = card_text(method, params, files);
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

/// What the user (or Stop) decided about a card.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CodexDecision {
    Accept,
    AcceptForSession,
    Decline,
    /// Stop pressed while the card was open: Codex interrupts the turn.
    Cancel,
}

impl CodexDecision {
    /// The decision of a `ResolveProviderRequest` (`text` = [`APPROVE_SESSION_TEXT`] for "Allow
    /// for this session").
    pub fn from_answer(approved: bool, text: Option<&str>) -> Self {
        match (approved, text == Some(APPROVE_SESSION_TEXT)) {
            (true, true) => Self::AcceptForSession,
            (true, false) => Self::Accept,
            (false, _) => Self::Decline,
        }
    }
}

/// The JSON-RPC `result` answering request `method` with `decision`.
pub fn decision_result(method: &str, params: &Value, decision: CodexDecision) -> Value {
    match method {
        "execCommandApproval" | "applyPatchApproval" => {
            let d = match decision {
                CodexDecision::Accept => "approved",
                CodexDecision::AcceptForSession => "approved_for_session",
                CodexDecision::Decline => "denied",
                CodexDecision::Cancel => "abort",
            };
            json!({ "decision": d })
        }
        "item/permissions/requestApproval" => {
            let asked = params.get("permissions").cloned().unwrap_or(json!({}));
            match decision {
                CodexDecision::Accept => json!({ "permissions": asked, "scope": "turn" }),
                CodexDecision::AcceptForSession => {
                    json!({ "permissions": asked, "scope": "session" })
                }
                CodexDecision::Decline | CodexDecision::Cancel => {
                    json!({ "permissions": {}, "scope": "turn" })
                }
            }
        }
        _ => {
            let d = match decision {
                CodexDecision::Accept => "accept",
                CodexDecision::AcceptForSession => "acceptForSession",
                CodexDecision::Decline => "decline",
                CodexDecision::Cancel => "cancel",
            };
            json!({ "decision": d })
        }
    }
}

/// The stdin line answering request `rpc_id` with `result`.
pub fn response_line(rpc_id: &Value, result: Value) -> String {
    let mut line = json!({ "jsonrpc": "2.0", "id": rpc_id, "result": result }).to_string();
    line.push('\n');
    line
}

/// The answer to a server request this adapter does not show: a decline where the protocol has
/// one, else a JSON-RPC error. Codex goes on without waiting.
pub fn unsupported_answer_line(rpc_id: &Value, method: &str) -> String {
    let mut line = match method {
        "mcpServer/elicitation/request" => json!({
            "jsonrpc": "2.0", "id": rpc_id, "result": { "action": "decline", "content": null }
        }),
        _ => json!({
            "jsonrpc": "2.0",
            "id": rpc_id,
            "error": { "code": -32601, "message": format!("Fondation does not handle {method}") },
        }),
    }
    .to_string();
    line.push('\n');
    line
}

/// `turn/interrupt` of the running Codex turn (request id 4).
pub fn interrupt_line(codex_thread_id: &str, turn_id: &str) -> String {
    let mut line = json!({
        "jsonrpc": "2.0",
        "id": 4,
        "method": "turn/interrupt",
        "params": { "threadId": codex_thread_id, "turnId": turn_id },
    })
    .to_string();
    line.push('\n');
    line
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shell_wrappers_are_unwrapped() {
        assert_eq!(unwrap_shell("/bin/zsh -lc 'ls -la'"), "ls -la");
        assert_eq!(
            unwrap_shell("/bin/bash -lc 'echo '\\''hi'\\'''"),
            "echo 'hi'"
        );
        assert_eq!(unwrap_shell("cargo test"), "cargo test");
    }

    #[test]
    fn decisions_follow_the_method() {
        let p = json!({});
        assert_eq!(
            decision_result(
                "item/commandExecution/requestApproval",
                &p,
                CodexDecision::AcceptForSession
            ),
            json!({ "decision": "acceptForSession" })
        );
        assert_eq!(
            decision_result("applyPatchApproval", &p, CodexDecision::Decline),
            json!({ "decision": "denied" })
        );
        assert_eq!(
            decision_result("execCommandApproval", &p, CodexDecision::Cancel),
            json!({ "decision": "abort" })
        );
        let perm = json!({ "permissions": { "network": { "enabled": true } } });
        assert_eq!(
            decision_result(
                "item/permissions/requestApproval",
                &perm,
                CodexDecision::Accept
            ),
            json!({ "permissions": { "network": { "enabled": true } }, "scope": "turn" })
        );
        assert_eq!(
            CodexDecision::from_answer(true, Some(APPROVE_SESSION_TEXT)),
            CodexDecision::AcceptForSession
        );
        assert_eq!(
            CodexDecision::from_answer(false, Some("use staging")),
            CodexDecision::Decline
        );
    }

    #[test]
    fn cards_name_the_command_or_the_files() {
        let (t, d) = card_text(
            "item/commandExecution/requestApproval",
            &json!({ "command": "/bin/zsh -lc 'rm calc.py'", "reason": "cleanup" }),
            &[],
        );
        assert_eq!(t, "Run command");
        assert_eq!(d.as_deref(), Some("rm calc.py\n\ncleanup"));
        let (t, d) = card_text(
            "item/fileChange/requestApproval",
            &json!({ "itemId": "x" }),
            &["/w/note.txt".into()],
        );
        assert_eq!(t, "Edit file");
        assert_eq!(d.as_deref(), Some("/w/note.txt"));
        let (_, d) = card_text(
            "execCommandApproval",
            &json!({ "command": ["/bin/zsh", "-lc", "make test"] }),
            &[],
        );
        assert_eq!(d.as_deref(), Some("make test"));
    }
}
