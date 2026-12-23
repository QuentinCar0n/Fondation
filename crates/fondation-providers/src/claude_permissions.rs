//! Tool approvals of a `claude -p` turn them with the Agent SDK's `canUseTool`.
//!
//! The CLI runs with `--input-format stream-json --permission-prompt-tool stdio`: the prompt goes
//! in on stdin as a stream-json user message, and every tool call that needs an answer comes out
//! as a `control_request` (`subtype: can_use_tool`). The adapter shows it as an approval card and
//! writes the user's answer back as a `control_response`. Without this channel a print-mode CLI
//! denies such calls on its own and the user never sees a prompt.

use std::collections::HashMap;
use std::sync::Arc;

use fondation_protocol::{ApprovalDecision, InteractionMode, RuntimeMode, TurnItem, TurnItemKind};
use serde_json::{Value, json};
use tokio::io::AsyncWriteExt;
use tokio::process::ChildStdin;

/// `text` of a `ResolveProviderRequest` that answers "Allow for this session" (the decision itself
/// only carries `approved: true`). Re-exported from the protocol crate.
pub use fondation_protocol::APPROVE_SESSION_TEXT;

/// Stdin of a running `claude -p` process, shared by the turn and the approval answers. `None`
/// once the turn's `result` arrived (stdin closed so the CLI exits).
pub type SharedStdin = Arc<tokio::sync::Mutex<Option<ChildStdin>>>;

/// Most characters of a tool input shown on the approval card.
const CARD_INPUT_MAX: usize = 4000;

/// Files of the daemon that hold its credentials (API token, client tokens): Claude never reads
/// nor edits them (SEC1). Set once by the daemon at start; empty otherwise (tests, tools).
static PROTECTED_FILES: std::sync::OnceLock<Vec<std::path::PathBuf>> = std::sync::OnceLock::new();

/// Records the daemon's credential files. The first call wins.
pub fn protect_files(paths: Vec<std::path::PathBuf>) {
    let _ = PROTECTED_FILES.set(paths);
}

/// `permissions.deny` rules for the protected files: `Read` and `Edit` on each absolute path
/// (`//` marks an absolute path in Claude rules), and `Bash` (on Windows also `PowerShell`) on
/// any command naming the file.
/// The Bash rule matches the command text only: a command that builds the name (a glob, a
/// variable, a script) still gets through, so it narrows the gap without closing it.
pub fn protected_deny_rules() -> Vec<String> {
    deny_rules_for(PROTECTED_FILES.get().map(Vec::as_slice).unwrap_or_default())
}

/// A path as Claude Code matches it in a rule, after the leading `/` of the rule: as is on
/// Unix; on Windows in its POSIX form, drive letter first (`C:\Users\x` is `/c/Users/x`).
fn rule_path(p: &std::path::Path) -> String {
    let s = p.display().to_string();
    #[cfg(windows)]
    {
        let s = s.strip_prefix(r"\\?\").unwrap_or(&s).replace('\\', "/");
        let b = s.as_bytes();
        if b.len() >= 2 && b[1] == b':' && b[0].is_ascii_alphabetic() {
            return format!("/{}{}", (b[0] as char).to_ascii_lowercase(), &s[2..]);
        }
        s
    }
    #[cfg(not(windows))]
    s
}

pub fn deny_rules_for(paths: &[std::path::PathBuf]) -> Vec<String> {
    paths
        .iter()
        .filter(|p| p.is_absolute())
        .flat_map(|p| {
            let name = p.file_name().map(|n| n.to_string_lossy().to_string());
            let p = rule_path(p);
            let name = name.filter(|n| !n.is_empty());
            let bash = name.as_ref().map(|n| format!("Bash(*{n}*)"));
            // Windows: Claude Code's PowerShell tool has its own rules; `Read` only covers the
            // cmdlets it reads paths from (not `[IO.File]::ReadAllText`).
            let powershell = name
                .filter(|_| cfg!(windows))
                .map(|n| format!("PowerShell(*{n}*)"));
            [
                Some(format!("Read(/{p})")),
                Some(format!("Edit(/{p})")),
                bash,
                powershell,
            ]
        })
        .flatten()
        .collect()
}

/// Permission flags of a turn: Supervised asks for
/// everything, Auto-accept edits asks for commands, Auto lets Claude's own review ask, Full access
/// never asks. Plan keeps Claude's plan mode. The prompt tool is always set: Claude routes plan
/// mode writes and what its Auto review leaves open to it, even in Full access.
pub fn permission_args(runtime: RuntimeMode, interaction: InteractionMode) -> Vec<String> {
    let mut args: Vec<String> = Vec::new();
    if runtime == RuntimeMode::FullAccess {
        args.push("--dangerously-skip-permissions".into());
    }
    let mode = if interaction == InteractionMode::Plan {
        Some("plan")
    } else {
        match runtime {
            RuntimeMode::Supervised => Some("default"),
            RuntimeMode::AutoAcceptEdits => Some("acceptEdits"),
            RuntimeMode::Auto => Some("auto"),
            RuntimeMode::FullAccess => None,
        }
    };
    if let Some(m) = mode {
        args.push("--permission-mode".into());
        args.push(m.into());
    }
    args.extend(
        [
            "--input-format",
            "stream-json",
            "--permission-prompt-tool",
            "stdio",
        ]
        .iter()
        .map(|s| s.to_string()),
    );
    args
}

/// The stream-json line that carries the prompt on stdin.
pub fn user_message_line(prompt: &str) -> String {
    let mut line = json!({
        "type": "user",
        "message": { "role": "user", "content": prompt },
        "parent_tool_use_id": null,
    })
    .to_string();
    line.push('\n');
    line
}

/// One `can_use_tool` request waiting for the user.
pub struct PendingPermission {
    pub thread_id: String,
    /// `request_id` of the CLI's `control_request` (answered with the same id).
    pub cli_request_id: String,
    pub tool_name: String,
    pub tool_use_id: Option<String>,
    pub input: Value,
    pub suggestions: Option<Value>,
    pub stdin: SharedStdin,
    /// The question form's card (`AskUserQuestion`), closed when the call ends unanswered.
    pub question_item: Option<TurnItem>,
    /// The approval card, shown as closed when the call ends unanswered.
    pub approval_item: Option<TurnItem>,
}

impl PendingPermission {
    /// The card of this request (question form or approval).
    pub fn card(self) -> Option<TurnItem> {
        self.question_item.or(self.approval_item)
    }
}

/// Open approvals of one adapter, by card `request_id`, and the tool calls they asked about.
#[derive(Default)]
pub struct PermissionRegistry {
    pending: parking_lot::Mutex<HashMap<String, PendingPermission>>,
    /// `tool_use_id`s that had a card (with their thread): their refusal is already on that card.
    asked: parking_lot::Mutex<HashMap<String, String>>,
}

impl PermissionRegistry {
    pub fn insert(&self, card_request_id: String, p: PendingPermission) {
        if let Some(t) = &p.tool_use_id {
            self.asked.lock().insert(t.clone(), p.thread_id.clone());
        }
        self.pending.lock().insert(card_request_id, p);
    }

    /// Reads an open request without taking it.
    pub fn peek<T>(
        &self,
        card_request_id: &str,
        f: impl FnOnce(&PendingPermission) -> T,
    ) -> Option<T> {
        self.pending.lock().get(card_request_id).map(f)
    }

    pub fn take(&self, card_request_id: &str) -> Option<PendingPermission> {
        self.pending.lock().remove(card_request_id)
    }

    /// Drops the request the CLI cancelled (`control_cancel_request`) and returns it.
    pub fn cancel_cli_request(&self, cli_request_id: &str) -> Vec<PendingPermission> {
        self.drain(|p| p.cli_request_id == cli_request_id)
    }

    /// Forgets the thread's requests once its process is gone and returns the ones still open.
    pub fn clear_thread(&self, thread_id: &str) -> Vec<PendingPermission> {
        self.asked.lock().retain(|_, t| t != thread_id);
        self.drain(|p| p.thread_id == thread_id)
    }

    fn drain(&self, pick: impl Fn(&PendingPermission) -> bool) -> Vec<PendingPermission> {
        let mut pending = self.pending.lock();
        let keys: Vec<String> = pending
            .iter()
            .filter(|(_, p)| pick(p))
            .map(|(k, _)| k.clone())
            .collect();
        keys.iter().filter_map(|k| pending.remove(k)).collect()
    }

    pub fn was_asked(&self, tool_use_id: &str) -> bool {
        self.asked.lock().contains_key(tool_use_id)
    }
}

/// Title and detail of the approval card for a tool call.
pub fn card_text(tool_name: &str, input: &Value) -> (String, Option<String>) {
    let s = |k: &str| input.get(k).and_then(Value::as_str).map(str::to_string);
    let (title, detail) = match tool_name {
        "Bash" | "PowerShell" => ("Run command".to_string(), s("command")),
        "Edit" | "MultiEdit" | "NotebookEdit" => (
            "Edit file".to_string(),
            s("file_path").or_else(|| s("notebook_path")),
        ),
        "Write" => ("Write file".to_string(), s("file_path")),
        "WebFetch" => ("Fetch URL".to_string(), s("url")),
        "WebSearch" => ("Search the web".to_string(), s("query")),
        other => (format!("Use {other}"), None),
    };
    let detail = detail.or_else(|| {
        let raw = input.to_string();
        (raw != "{}" && raw != "null").then(|| cut(&raw))
    });
    (title, detail.map(|d| cut(&d)))
}

fn cut(s: &str) -> String {
    if s.chars().count() <= CARD_INPUT_MAX {
        s.to_string()
    } else {
        let head: String = s.chars().take(CARD_INPUT_MAX).collect();
        format!("{head}…")
    }
}

/// The approval card of a `can_use_tool` request.
pub fn approval_kind(card_request_id: &str, request: &Value) -> TurnItemKind {
    let tool = request
        .get("tool_name")
        .and_then(Value::as_str)
        .unwrap_or("tool");
    let input = request.get("input").cloned().unwrap_or(json!({}));
    let (title, command) = card_text(tool, &input);
    TurnItemKind::ApprovalRequest {
        request_id: card_request_id.to_string(),
        title,
        command,
        hook_digest: None,
        subagent_name: request
            .get("agent_id")
            .and_then(Value::as_str)
            .map(str::to_string),
        decision: None,
        preview_path: None,
        preview_target: None,
    }
}

/// The `response` of a `control_response` for the user's decision: the session answer adds the CLI's suggestions, moved to the
/// session, or a session rule for the tool.
pub fn permission_response(p: &PendingPermission, approved: bool, text: Option<&str>) -> Value {
    let session = text == Some(APPROVE_SESSION_TEXT);
    if approved {
        let mut r = json!({ "behavior": "allow", "updatedInput": p.input });
        if let Some(id) = &p.tool_use_id {
            r["toolUseID"] = json!(id);
        }
        if session {
            r["updatedPermissions"] = session_updates(&p.tool_name, p.suggestions.as_ref());
        }
        return r;
    }
    let feedback = text.map(str::trim).filter(|t| !t.is_empty() && !session);
    let message = match feedback {
        Some(f) => format!("The user declined this tool call and said:\n{f}"),
        None => "User declined tool execution.".to_string(),
    };
    let mut r = json!({ "behavior": "deny", "message": message });
    if let Some(id) = &p.tool_use_id {
        r["toolUseID"] = json!(id);
    }
    r
}

fn session_updates(tool_name: &str, suggestions: Option<&Value>) -> Value {
    let updates: Vec<Value> = suggestions
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter(|s| s.get("type").and_then(Value::as_str) != Some("setMode"))
                .map(|s| {
                    let mut s = s.clone();
                    s["destination"] = json!("session");
                    s
                })
                .collect()
        })
        .unwrap_or_default();
    if !updates.is_empty() {
        return Value::Array(updates);
    }
    json!([{
        "type": "addRules",
        "rules": [{ "toolName": tool_name }],
        "behavior": "allow",
        "destination": "session",
    }])
}

/// The full stdin line answering CLI request `cli_request_id` with `response`.
pub fn control_response_line(cli_request_id: &str, response: Value) -> String {
    let mut line = json!({
        "type": "control_response",
        "response": { "subtype": "success", "request_id": cli_request_id, "response": response },
    })
    .to_string();
    line.push('\n');
    line
}

/// The error answer to a control request this adapter does not handle, so the CLI never waits.
pub fn control_error_line(cli_request_id: &str, error: &str) -> String {
    let mut line = json!({
        "type": "control_response",
        "response": { "subtype": "error", "request_id": cli_request_id, "error": error },
    })
    .to_string();
    line.push('\n');
    line
}

/// An `AskUserQuestion` input Fondation cannot show as a form (no readable question): Claude is
/// told to ask in its reply instead, so the turn ends with the question rather than with a
/// refusal the user never saw.
pub const ASK_IN_REPLY: &str = "Fondation could not show this question form. Ask the question \
in plain text in your reply, with the options listed, and end your turn so the user can answer.";

/// Writes `line` to the process stdin. A process that is gone is not an error: the turn ends on
/// its own.
pub async fn write_line(stdin: &SharedStdin, line: &str) {
    let mut guard = stdin.lock().await;
    if let Some(w) = guard.as_mut()
        && (w.write_all(line.as_bytes()).await.is_err() || w.flush().await.is_err())
    {
        *guard = None;
    }
}

/// Closes stdin so the CLI exits after its `result`.
pub async fn close(stdin: &SharedStdin) {
    if let Some(mut w) = stdin.lock().await.take() {
        let _ = w.shutdown().await;
    }
}

/// A short line naming a refused tool call, for the timeline.
pub fn denial_notice(tool_name: &str, input: &Value) -> String {
    let (title, detail) = card_text(tool_name, input);
    let what = match detail {
        Some(d) => {
            let first = d.lines().next().unwrap_or("").to_string();
            format!("{title}: {}", cut_short(&first))
        }
        None => title,
    };
    format!(
        "Claude Code refused {what} without asking (permission rules or Auto review). Switch \
Access to Full access, or allow it in the project's .claude/settings.json, then send the \
message again."
    )
}

fn cut_short(s: &str) -> String {
    if s.chars().count() <= 160 {
        s.to_string()
    } else {
        format!("{}…", s.chars().take(160).collect::<String>())
    }
}

/// Feedback of an approval card the agent withdrew, or whose process ended, before an answer.
pub const CARD_EXPIRED_NOTE: &str = "Expired: the agent no longer waits for this answer.";

/// Marks an unanswered card closed: a question form gets the closed answer, an approval the
/// expired denial. `false` when the card was already answered.
pub fn expire_card(kind: &mut TurnItemKind) -> bool {
    match kind {
        TurnItemKind::ApprovalRequest { decision, .. } if decision.is_none() => {
            *decision = Some(ApprovalDecision::Deny {
                feedback: Some(CARD_EXPIRED_NOTE.to_string()),
            });
            true
        }
        other => crate::claude_questions::closed(other),
    }
}

#[cfg(test)]
mod protected_tests {
    use super::*;

    #[cfg(windows)]
    #[test]
    fn credential_files_get_posix_rules_on_windows() {
        let rules = deny_rules_for(&[
            r"C:\Users\Jean Dupont\AppData\Local\Fondation\data\api-token".into(),
            r"relative\api-token".into(),
        ]);
        assert_eq!(
            rules,
            vec![
                "Read(//c/Users/Jean Dupont/AppData/Local/Fondation/data/api-token)".to_string(),
                "Edit(//c/Users/Jean Dupont/AppData/Local/Fondation/data/api-token)".to_string(),
                "Bash(*api-token*)".to_string(),
                "PowerShell(*api-token*)".to_string(),
            ]
        );
    }

    #[cfg(unix)]
    #[test]
    fn credential_files_get_read_edit_and_bash_deny_rules() {
        let rules = deny_rules_for(&[
            "/Users/q/Library/Application Support/Fondation/api-token".into(),
            "relative/api-token".into(),
        ]);
        assert_eq!(
            rules,
            vec![
                "Read(//Users/q/Library/Application Support/Fondation/api-token)".to_string(),
                "Edit(//Users/q/Library/Application Support/Fondation/api-token)".to_string(),
                "Bash(*api-token*)".to_string(),
            ]
        );
    }
}
