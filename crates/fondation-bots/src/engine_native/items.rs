//! Thread rows of a native turn, shaped like the rows of the provider engines (decision 9):
//! a `fondation-computer` tool is `mcp__fondation-computer__<tool>` with its server set, the
//! shell is a `CommandExecution`, a write a `FileChange`. Every text passes through the
//! turn's [`Redactor`](crate::engine_native::redact::Redactor), and typed text never shows:
//! `type` and `ax_set_value` read `<n> characters`.

use std::path::Path;

use fondation_protocol::{TurnItem, TurnItemKind};
use serde_json::Value;

use crate::computer::gateway::sanitize_target;
use crate::computer::mcp::SERVER_NAME;
use crate::engine_native::gate::NativeTurnRef;
use crate::engine_native::local_tools::FileWrite;
use crate::policy::key_steps;

/// Status of a row: `running`, `completed`, `failed`, `denied` or `stopped`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RowStatus {
    Running,
    Completed,
    Failed,
    Denied,
    Stopped,
}

impl RowStatus {
    pub fn as_str(self) -> &'static str {
        match self {
            RowStatus::Running => "running",
            RowStatus::Completed => "completed",
            RowStatus::Failed => "failed",
            RowStatus::Denied => "denied",
            RowStatus::Stopped => "stopped",
        }
    }
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

/// A row of the turn; `ordinal` 0, the `fondation-remote` feeder sets it.
fn row(turn: &NativeTurnRef, kind: TurnItemKind) -> TurnItem {
    let now = now_ms();
    TurnItem {
        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
        thread_id: turn.thread_id.clone(),
        run_id: turn.run_id.clone(),
        ordinal: 0,
        created_at_ms: now,
        updated_at_ms: now,
        kind,
    }
}

fn masked(turn: &NativeTurnRef, text: &str) -> String {
    turn.redactor.redact(text).into_owned()
}

/// Row of a `fondation-computer` tool call, `running`.
pub fn computer_row(turn: &NativeTurnRef, tool: &str, args: &Value) -> TurnItem {
    row(
        turn,
        TurnItemKind::DynamicTool {
            name: format!("mcp__{SERVER_NAME}__{tool}"),
            summary: masked(turn, &target_summary(tool, args)),
            status: RowStatus::Running.as_str().into(),
            server: Some(SERVER_NAME.into()),
            app_html: None,
        },
    )
}

/// Row of a `shell` call. Its end sets the exit code and the duration ([`set_status`]).
pub fn shell_row(turn: &NativeTurnRef, command_id: &str, command: &str, cwd: &Path) -> TurnItem {
    row(
        turn,
        TurnItemKind::CommandExecution {
            command_id: command_id.into(),
            command: masked(turn, command),
            cwd: Some(masked(turn, &cwd.to_string_lossy())),
            exit_code: None,
            duration_ms: None,
            background: false,
        },
    )
}

/// Row of a `write_file` that ran: `added` for a new file, `modified` otherwise.
pub fn file_change_row(turn: &NativeTurnRef, path: &Path, w: &FileWrite) -> TurnItem {
    row(
        turn,
        TurnItemKind::FileChange {
            path: masked(turn, &path.to_string_lossy()),
            added: w.added,
            removed: w.removed,
            status: if w.created { "added" } else { "modified" }.into(),
        },
    )
}

/// Row of a `read_file` call, `running`.
pub fn read_file_row(turn: &NativeTurnRef, path: &Path) -> TurnItem {
    row(
        turn,
        TurnItemKind::DynamicTool {
            name: "read_file".into(),
            summary: masked(turn, &path.to_string_lossy()),
            status: RowStatus::Running.as_str().into(),
            server: None,
            app_html: None,
        },
    )
}

/// The model's reply text, final (not streaming).
pub fn assistant_row(turn: &NativeTurnRef, text: &str) -> TurnItem {
    row(
        turn,
        TurnItemKind::AssistantMessage {
            text: masked(turn, text),
            streaming: false,
        },
    )
}

/// Settles a row. A tool row takes the status; a command row takes the exit code and the
/// duration (it has no status field); a file row keeps `added` or `modified` once completed
/// and reads `denied`, `failed` or `stopped` otherwise. `updated_at_ms` moves to now.
pub fn set_status(
    item: &mut TurnItem,
    status: RowStatus,
    exit_code: Option<i32>,
    duration_ms: Option<u64>,
) {
    match &mut item.kind {
        TurnItemKind::DynamicTool { status: s, .. } => *s = status.as_str().into(),
        TurnItemKind::CommandExecution {
            exit_code: code,
            duration_ms: ms,
            ..
        } => {
            if exit_code.is_some() {
                *code = exit_code;
            }
            if duration_ms.is_some() {
                *ms = duration_ms;
            }
        }
        TurnItemKind::FileChange { status: s, .. }
            if !matches!(status, RowStatus::Running | RowStatus::Completed) =>
        {
            *s = status.as_str().into();
        }
        _ => {}
    }
    item.updated_at_ms = now_ms();
}

/// Short text of what a computer call targets, from the sanitized journal target: app and
/// element, coordinates, bundle ID or path. Typed text and field values never show:
/// `type` and `ax_set_value` read `<n> characters`, `key` reads `<n> steps`.
pub fn target_summary(tool: &str, args: &Value) -> String {
    let t = sanitize_target(tool, args, None);
    let get = |k: &str| match t.get(k) {
        Some(Value::String(s)) => Some(s.clone()),
        Some(v @ (Value::Number(_) | Value::Bool(_))) => Some(v.to_string()),
        _ => None,
    };
    let f = |k: &str| get(k).unwrap_or_else(|| "?".into());
    let in_app = |text: String| match get("app") {
        Some(app) => format!("{text} in {app}"),
        None => text,
    };
    match tool {
        "type" | "ax_set_value" => format!("{} characters", f("chars")),
        "ax_press" => in_app(format!("element {}", f("elementId"))),
        "click" | "scroll" => in_app(format!("({}, {})", f("x"), f("y"))),
        "drag" => in_app(format!(
            "({}, {}) to ({}, {})",
            f("fromX"),
            f("fromY"),
            f("toX"),
            f("toY")
        )),
        // Never the keys: a sequence of letters is typed text.
        "key" => {
            let n = args
                .get("keys")
                .and_then(Value::as_str)
                .map_or(0, |k| key_steps(k).len());
            in_app(format!("{n} {}", if n == 1 { "step" } else { "steps" }))
        }
        "app_open" => match (get("bundleId"), get("path")) {
            (Some(b), Some(p)) => format!("{p} with {b}"),
            (Some(b), None) => b,
            (None, Some(p)) => p,
            (None, None) => String::new(),
        },
        "window_focus" => match (get("windowId"), get("title")) {
            (Some(id), _) => in_app(format!("window {id}")),
            (None, Some(title)) => in_app(format!("window \"{title}\"")),
            _ => in_app("a window".into()),
        },
        _ => get("app").unwrap_or_default(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine_native::redact::Redactor;
    use crate::test_support::test_bot;
    use serde_json::json;

    fn turn() -> NativeTurnRef {
        NativeTurnRef {
            bot: test_bot("bot_a", "thread_a"),
            inbox_id: "inbox_1".into(),
            thread_id: "thread_a".into(),
            run_id: "run_1".into(),
            redactor: Redactor::new(["sk-test-secret-123"]),
        }
    }

    #[test]
    fn computer_row_matches_provider_rows() {
        let it = computer_row(
            &turn(),
            "ax_press",
            &json!({"app":"com.apple.TextEdit","elementId":"e1"}),
        );
        assert!(it.id.starts_with("itm_"), "{}", it.id);
        assert_eq!(it.thread_id, "thread_a");
        assert_eq!(it.run_id, "run_1");
        assert_eq!(it.ordinal, 0);
        match it.kind {
            TurnItemKind::DynamicTool {
                name,
                summary,
                server,
                status,
                app_html,
            } => {
                assert_eq!(name, "mcp__fondation-computer__ax_press");
                assert_eq!(summary, "element e1 in com.apple.TextEdit");
                assert_eq!(server.as_deref(), Some("fondation-computer"));
                assert_eq!(status, "running");
                assert!(app_html.is_none());
            }
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn typed_text_never_in_summary() {
        assert_eq!(
            target_summary("type", &json!({"text":"hunter2 secret"})),
            "14 characters"
        );
        let s = target_summary("ax_set_value", &json!({"elementId":"e","value":"hunter2"}));
        assert!(!s.contains("hunter2"), "{s}");
        assert_eq!(s, "7 characters");
    }

    #[test]
    fn summaries_name_the_target() {
        assert_eq!(
            target_summary("click", &json!({"x": 10, "y": 20})),
            "(10, 20)"
        );
        assert_eq!(
            target_summary("drag", &json!({"fromX":1,"fromY":2,"toX":3,"toY":4})),
            "(1, 2) to (3, 4)"
        );
        assert_eq!(
            target_summary("app_open", &json!({"bundleId":"com.apple.Notes"})),
            "com.apple.Notes"
        );
        assert_eq!(target_summary("key", &json!({"keys":"cmd+s"})), "1 step");
        let s = target_summary("key", &json!({"keys":"h u n t e r"}));
        assert_eq!(s, "6 steps");
        assert_eq!(target_summary("screenshot", &json!({})), "");
    }

    #[test]
    fn rows_mask_the_key() {
        let t = turn();
        let leak = "sk-test-secret-123";
        let rows = [
            computer_row(&t, "click", &json!({"app": leak, "x": 1, "y": 2})),
            shell_row(&t, "cmd_1", &format!("echo {leak}"), Path::new("/tmp")),
            read_file_row(&t, Path::new(&format!("/tmp/{leak}"))),
            file_change_row(
                &t,
                Path::new(&format!("/tmp/{leak}.txt")),
                &FileWrite {
                    created: true,
                    added: 1,
                    removed: 0,
                },
            ),
            assistant_row(&t, &format!("the key is {leak}")),
        ];
        for r in rows {
            let text = serde_json::to_string(&r).unwrap();
            assert!(!text.contains(leak), "{text}");
            assert!(text.contains("[redacted]"), "{text}");
        }
    }

    #[test]
    fn set_status_settles_each_kind() {
        let t = turn();
        let mut tool = read_file_row(&t, Path::new("/tmp/a"));
        set_status(&mut tool, RowStatus::Denied, None, None);
        assert!(
            matches!(&tool.kind, TurnItemKind::DynamicTool { status, .. } if status == "denied")
        );
        let mut cmd = shell_row(&t, "cmd_1", "ls", Path::new("/tmp"));
        set_status(&mut cmd, RowStatus::Completed, Some(0), Some(12));
        match &cmd.kind {
            TurnItemKind::CommandExecution {
                exit_code,
                duration_ms,
                cwd,
                ..
            } => {
                assert_eq!(*exit_code, Some(0));
                assert_eq!(*duration_ms, Some(12));
                assert_eq!(cwd.as_deref(), Some("/tmp"));
            }
            other => panic!("{other:?}"),
        }
        let w = FileWrite {
            created: false,
            added: 2,
            removed: 1,
        };
        let mut file = file_change_row(&t, Path::new("/tmp/a"), &w);
        set_status(&mut file, RowStatus::Completed, None, None);
        assert!(
            matches!(&file.kind, TurnItemKind::FileChange { status, added: 2, removed: 1, .. } if status == "modified")
        );
        set_status(&mut file, RowStatus::Failed, None, None);
        assert!(
            matches!(&file.kind, TurnItemKind::FileChange { status, .. } if status == "failed")
        );
        assert!(file.updated_at_ms >= file.created_at_ms);
    }
}
