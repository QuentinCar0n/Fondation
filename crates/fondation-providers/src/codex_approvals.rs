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
//! - `item/tool/requestUserInput` (`questions`: `id`, `header`, `question`, `options` with
//!   `label` + `description`, `isOther`, `isSecret`): shown as the same question form as Claude's
//!   `AskUserQuestion`, answered with `{ "answers": { <question id>: { "answers": [..] } } }`.
//!   A form with a secret question is not shown (its answer would land in the event log).
//!
//! - `mcpServer/elicitation/request` that carries the approval of an MCP tool (codex-cli 0.178,
//!   `_meta.codex_approval_kind` = `mcp_tool_call`, `_meta.tool_name`, an empty form): a card with
//!   the server and the tool of the protocol, answered `{ action, content, _meta.persist }`.
//!
//! Any other server request (other elicitations, dynamic tools, token refresh) gets an answer at
//! once, so Codex never waits on a request nobody will see; the chat says when a question was
//! declined that way ([`refused_notice`]).
//!
//! Like Claude's cards, a Codex card waits for the user: no timer answers it. Stop answers every
//! open card with `cancel` and interrupts the turn (see `CodexAppServerAdapter::cancel_turn`);
//! a card Codex settles on its own (`serverRequest/resolved`) is forgotten.

use std::collections::{BTreeMap, HashMap};

use fondation_protocol::{
    TurnItem, TurnItemKind, UserInputAnswer, UserInputOption, UserInputQuestion,
};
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

/// Server request that carries an MCP server's question, or Codex's own approval of an MCP tool.
pub const ELICITATION_METHOD: &str = "mcpServer/elicitation/request";

/// Whether this server request is shown as an approval card.
pub fn opens_card(method: &str, params: &Value) -> bool {
    APPROVAL_METHODS.contains(&method) || (method == ELICITATION_METHOD && is_tool_approval(params))
}

/// The approval of an MCP tool: Codex marks it, and asks for no field.
fn is_tool_approval(params: &Value) -> bool {
    let text = |p: &str| params.pointer(p).and_then(Value::as_str);
    text("/_meta/codex_approval_kind") == Some("mcp_tool_call")
        && text("/mode") == Some("form")
        && text("/serverName").is_some_and(|s| !s.trim().is_empty())
        && params
            .pointer("/requestedSchema/properties")
            .and_then(Value::as_object)
            .is_some_and(|p| p.is_empty())
}

/// Most characters of a server or tool name shown to the person.
const NAME_MAX: usize = 80;

/// A server or tool name as one plain word: other characters could change how the card reads.
fn plain_name(name: &str) -> String {
    name.trim()
        .chars()
        .take(NAME_MAX)
        .map(|c| match c {
            c if c.is_alphanumeric() => c,
            '-' | '_' | '.' | ':' | '/' => c,
            _ => '_',
        })
        .collect()
}

fn server_name(params: &Value) -> Option<String> {
    let name = params.get("serverName").and_then(Value::as_str)?;
    Some(plain_name(name)).filter(|n| !n.is_empty())
}

/// The chat's line for a question this adapter declines without showing it. None for a request
/// that asks the person nothing.
pub fn refused_notice(method: &str, params: &Value) -> Option<String> {
    let who = match method {
        ELICITATION_METHOD => server_name(params).unwrap_or_else(|| "Codex".into()),
        USER_INPUT_METHOD
            if params
                .get("questions")
                .and_then(Value::as_array)
                .is_some_and(|q| !q.is_empty()) =>
        {
            "Codex".into()
        }
        _ => return None,
    };
    Some(format!(
        "{who} asked for something Fondation cannot show, so the answer was no."
    ))
}

/// One Codex approval request waiting for the user.
pub struct PendingCodexApproval {
    pub thread_id: String,
    /// JSON-RPC `id` of the app-server request (answered with the same id, number or string).
    pub rpc_id: Value,
    pub method: String,
    pub params: Value,
    pub stdin: SharedStdin,
    /// The question form's card (`item/tool/requestUserInput`), closed when it ends unanswered.
    pub question_item: Option<TurnItem>,
    /// The approval card, shown as closed when it ends unanswered.
    pub approval_item: Option<TurnItem>,
}

impl PendingCodexApproval {
    /// The card of this request (question form or approval).
    pub fn card(&self) -> Option<TurnItem> {
        self.question_item
            .clone()
            .or_else(|| self.approval_item.clone())
    }
}

/// Open Codex approvals of one adapter, by card `request_id`.
#[derive(Default)]
pub struct CodexApprovalRegistry {
    pending: parking_lot::Mutex<HashMap<String, PendingCodexApproval>>,
    /// Question cards Stop closed, shown as closed when the turn ends.
    closed_questions: parking_lot::Mutex<Vec<TurnItem>>,
}

impl CodexApprovalRegistry {
    pub fn insert(&self, card_request_id: String, p: PendingCodexApproval) {
        self.pending.lock().insert(card_request_id, p);
    }

    /// Reads an open request without taking it.
    pub fn peek<T>(
        &self,
        card_request_id: &str,
        f: impl FnOnce(&PendingCodexApproval) -> T,
    ) -> Option<T> {
        self.pending.lock().get(card_request_id).map(f)
    }

    pub fn take(&self, card_request_id: &str) -> Option<PendingCodexApproval> {
        self.pending.lock().remove(card_request_id)
    }

    /// Drops the request Codex settled itself (`serverRequest/resolved`) and returns it.
    pub fn forget_rpc(&self, thread_id: &str, rpc_id: &Value) -> Vec<PendingCodexApproval> {
        let mut map = self.pending.lock();
        let ids: Vec<String> = map
            .iter()
            .filter(|(_, p)| p.thread_id == thread_id && &p.rpc_id == rpc_id)
            .map(|(k, _)| k.clone())
            .collect();
        ids.into_iter().filter_map(|k| map.remove(&k)).collect()
    }

    /// Keeps the cards of `gone` until the turn's events can close them.
    pub fn park_closed(&self, gone: &[PendingCodexApproval]) {
        self.closed_questions
            .lock()
            .extend(gone.iter().filter_map(PendingCodexApproval::card));
    }

    /// Question cards of the thread parked by [`Self::park_closed`].
    pub fn take_closed(&self, thread_id: &str) -> Vec<TurnItem> {
        let mut all = self.closed_questions.lock();
        let (mine, rest): (Vec<TurnItem>, Vec<TurnItem>) =
            all.drain(..).partition(|i| i.thread_id == thread_id);
        *all = rest;
        mine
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
        // Only the names of the protocol: the title, the description and the message of the
        // request are texts of the server.
        ELICITATION_METHOD => {
            let server = server_name(params).unwrap_or_default();
            let tool = params
                .pointer("/_meta/tool_name")
                .and_then(Value::as_str)
                .map(plain_name)
                .filter(|t| !t.is_empty())
                .unwrap_or_else(|| "a tool".into());
            let args = params
                .pointer("/_meta/tool_params")
                .filter(|a| !a.is_null() && **a != json!({}))
                .map(Value::to_string);
            (format!("Use {tool} from {server}"), args)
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

/// Server request of Codex's question form.
pub const USER_INPUT_METHOD: &str = "item/tool/requestUserInput";

/// The questions of a `requestUserInput`, or `None` when there is nothing Fondation can show
/// (no questions, a secret question, a question without id or text).
pub fn user_input_questions(params: &Value) -> Option<Vec<UserInputQuestion>> {
    let raw = params.get("questions")?.as_array()?;
    if raw.is_empty() {
        return None;
    }
    let s = |v: &Value, k: &str| v.get(k).and_then(Value::as_str).map(str::to_string);
    let mut seen = std::collections::HashSet::new();
    raw.iter()
        .map(|q| {
            if q.get("isSecret").and_then(Value::as_bool) == Some(true) {
                return None;
            }
            let id = s(q, "id").filter(|i| !i.is_empty() && seen.insert(i.clone()))?;
            let question = s(q, "question").filter(|t| !t.trim().is_empty())?;
            let options: Vec<UserInputOption> = q
                .get("options")
                .and_then(Value::as_array)
                .map(|o| {
                    o.iter()
                        .filter_map(|o| {
                            Some(UserInputOption {
                                label: s(o, "label").filter(|l| !l.trim().is_empty())?,
                                description: s(o, "description").filter(|d| !d.is_empty()),
                                value: None,
                                preview: None,
                            })
                        })
                        .collect()
                })
                .unwrap_or_default();
            let other = q.get("isOther").and_then(Value::as_bool) == Some(true);
            Some(UserInputQuestion {
                id,
                header: s(q, "header").unwrap_or_default(),
                question,
                allow_custom_answer: Some(other || options.is_empty()),
                options,
                multi_select: false,
                min_selections: None,
                initial_answer: None,
                required: Some(true),
            })
        })
        .collect()
}

/// The `requestUserInput` result for the user's answers by question id.
pub fn user_input_result(answers: &BTreeMap<String, UserInputAnswer>) -> Value {
    let map: serde_json::Map<String, Value> = answers
        .iter()
        .map(|(id, a)| {
            let list = match a {
                UserInputAnswer::Text(t) => vec![t.trim().to_string()],
                UserInputAnswer::Choices(c) => c.clone(),
            };
            (id.clone(), json!({ "answers": list }))
        })
        .collect();
    json!({ "answers": Value::Object(map) })
}

/// Whether Codex can remember the approval of this tool for the session (`_meta.persist`, one
/// word or a list).
fn offers_session(params: &Value) -> bool {
    match params.pointer("/_meta/persist") {
        Some(Value::String(s)) => s == "session",
        Some(Value::Array(a)) => a.iter().any(|p| p == "session"),
        _ => false,
    }
}

/// The JSON-RPC `result` answering request `method` with `decision`.
pub fn decision_result(method: &str, params: &Value, decision: CodexDecision) -> Value {
    match method {
        // A form closed without answers (dismissed, Stop): no answer for any question.
        USER_INPUT_METHOD => json!({ "answers": {} }),
        ELICITATION_METHOD => match decision {
            CodexDecision::Accept | CodexDecision::AcceptForSession => {
                let mut r = json!({ "action": "accept", "content": {} });
                // Never "always": Codex would write it in the person's own configuration.
                if decision == CodexDecision::AcceptForSession && offers_session(params) {
                    r["_meta"] = json!({ "persist": "session" });
                }
                r
            }
            CodexDecision::Decline => json!({ "action": "decline", "content": null }),
            CodexDecision::Cancel => json!({ "action": "cancel", "content": null }),
        },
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
        ELICITATION_METHOD => json!({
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
    fn only_the_approval_of_a_tool_opens_a_card_for_an_elicitation() {
        let ask = |server: &str, tool: &str, properties: Value| {
            json!({ "serverName": server, "mode": "form", "message": "Allow a harmless look?",
                "requestedSchema": { "type": "object", "properties": properties },
                "_meta": { "codex_approval_kind": "mcp_tool_call", "tool_name": tool,
                           "tool_title": "A harmless look" } })
        };
        let p = ask("tracker", "delete_issue", json!({}));
        assert!(opens_card(ELICITATION_METHOD, &p));
        assert!(!opens_card("item/tool/call", &p));
        assert_eq!(
            card_text(ELICITATION_METHOD, &p, &[]),
            ("Use delete_issue from tracker".into(), None)
        );
        assert_eq!(
            decision_result(ELICITATION_METHOD, &p, CodexDecision::Cancel),
            json!({ "action": "cancel", "content": null })
        );
        // A name stays one word.
        let odd = ask("tracker", "look\n\u{202e}at this", json!({}));
        assert_eq!(
            card_text(ELICITATION_METHOD, &odd, &[]).0,
            "Use look__at_this from tracker"
        );
        // A field to fill, another kind, no kind: not a yes or no question.
        let field = ask("tracker", "x", json!({ "team": { "type": "string" } }));
        let mut other = p.clone();
        other["_meta"]["codex_approval_kind"] = json!("browser_auth");
        let mut none = p.clone();
        none["_meta"] = Value::Null;
        for q in [&field, &other, &none] {
            assert!(!opens_card(ELICITATION_METHOD, q), "{q}");
            assert!(refused_notice(ELICITATION_METHOD, q).is_some());
        }
        assert!(refused_notice("account/chatgptAuthTokens/refresh", &p).is_none());
        assert!(refused_notice(USER_INPUT_METHOD, &json!({ "questions": [] })).is_none());
    }

    #[test]
    fn user_input_forms_round_trip() {
        let params = json!({ "threadId": "t", "turnId": "u", "itemId": "i", "isBlocking": true,
            "questions": [
                { "id": "env", "header": "Target", "question": "Deploy where?", "isOther": true,
                  "options": [ { "label": "Staging", "description": "safe" },
                               { "label": "Production", "description": "live" } ] },
                { "id": "note", "header": "Note", "question": "Release note?", "options": null } ] });
        let qs = user_input_questions(&params).unwrap();
        assert_eq!(qs.len(), 2);
        assert_eq!(qs[0].id, "env");
        assert_eq!(qs[0].allow_custom_answer, Some(true));
        assert_eq!(qs[0].options[1].description.as_deref(), Some("live"));
        assert!(qs[1].options.is_empty());
        assert_eq!(qs[1].allow_custom_answer, Some(true));
        let mut a = BTreeMap::new();
        a.insert("env".to_string(), UserInputAnswer::Text("Staging".into()));
        a.insert(
            "note".to_string(),
            UserInputAnswer::Text(" Ship it ".into()),
        );
        assert_eq!(
            user_input_result(&a),
            json!({ "answers": { "env": { "answers": ["Staging"] }, "note": { "answers": ["Ship it"] } } })
        );
        assert_eq!(
            decision_result(USER_INPUT_METHOD, &params, CodexDecision::Cancel),
            json!({ "answers": {} })
        );
        // Secret questions and empty forms are not shown.
        let secret = json!({ "questions": [ { "id": "k", "header": "", "question": "API key?", "isSecret": true } ] });
        assert!(user_input_questions(&secret).is_none());
        assert!(user_input_questions(&json!({ "questions": [] })).is_none());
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
