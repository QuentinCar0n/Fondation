//! Tool rows of a Claude turn (pilot 2026-12-15, bug 8).
//!
//! A `tool_use` block opens a row (command, file change, search, other tool) and the matching
//! `tool_result` block, in the next `user` message, ends it. Before this module the result only
//! fed the command output: rows kept `exit_code: null`, `duration_ms: null`, other tools stayed
//! `running` forever and file changes always showed +0 -0.

use fondation_protocol::{TurnItem, TurnItemKind};
use serde_json::Value;

/// Text of a `tool_result` block: a plain string, or the `text` parts of a content array.
pub fn result_text(block: &Value) -> String {
    match block.get("content") {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(parts)) => parts
            .iter()
            .filter_map(|p| p.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n"),
        _ => String::new(),
    }
}

/// Exit code of a failed Bash call: Claude starts the result with `Exit code N`.
fn exit_code_in(text: &str) -> Option<i32> {
    let rest = text.trim_start().strip_prefix("Exit code")?;
    rest.split_whitespace().next()?.parse().ok()
}

/// Ends the row of a tool call with its result. Returns whether the row changed.
pub fn finish_item(item: &mut TurnItem, block: &Value, text: &str, now_ms: i64) -> bool {
    let is_error = block.get("is_error").and_then(Value::as_bool) == Some(true);
    let elapsed = (now_ms - item.created_at_ms).max(0) as u64;
    let changed = match &mut item.kind {
        // The result only says that it started: it still runs.
        TurnItemKind::CommandExecution {
            background: true, ..
        } if !is_error => false,
        TurnItemKind::CommandExecution {
            exit_code,
            duration_ms,
            ..
        } => {
            if exit_code.is_none() {
                *exit_code = Some(if is_error {
                    exit_code_in(text).unwrap_or(1)
                } else {
                    0
                });
            }
            if duration_ms.is_none() {
                *duration_ms = Some(elapsed);
            }
            true
        }
        TurnItemKind::DynamicTool { status, .. } => {
            *status = if is_error { "failed" } else { "completed" }.into();
            true
        }
        TurnItemKind::FileChange { status, .. } if is_error => {
            *status = "failed".into();
            true
        }
        TurnItemKind::FileSearch {
            matches, status, ..
        } => {
            if !is_error {
                *matches = text.lines().filter(|l| !l.trim().is_empty()).count() as u32;
            }
            *status = if is_error { "failed" } else { "completed" }.into();
            true
        }
        TurnItemKind::WebSearch { status, .. } => {
            *status = if is_error { "failed" } else { "completed" }.into();
            true
        }
        _ => false,
    };
    if changed {
        item.updated_at_ms = now_ms;
    }
    changed
}

/// Ends a row whose call never got a result before the turn ended. Returns whether it changed.
pub fn stop_unfinished(item: &mut TurnItem, now_ms: i64) -> bool {
    let elapsed = (now_ms - item.created_at_ms).max(0) as u64;
    let changed = match &mut item.kind {
        TurnItemKind::DynamicTool { status, .. }
        | TurnItemKind::FileSearch { status, .. }
        | TurnItemKind::WebSearch { status, .. }
            if status == "running" =>
        {
            *status = "stopped".into();
            true
        }
        TurnItemKind::CommandExecution {
            exit_code: None,
            duration_ms,
            background: false,
            ..
        } if duration_ms.is_none() => {
            *duration_ms = Some(elapsed);
            true
        }
        _ => false,
    };
    if changed {
        item.updated_at_ms = now_ms;
    }
    changed
}

/// Lines a text holds (a trailing newline does not count as a line).
fn line_count(text: &str) -> u32 {
    text.lines().count() as u32
}

/// Lines added and removed by replacing `old` with `new`: lines shared at the start and the end
/// are left out.
pub(crate) fn replace_counts(old: &str, new: &str) -> (u32, u32) {
    let a: Vec<&str> = old.lines().collect();
    let b: Vec<&str> = new.lines().collect();
    let prefix = a.iter().zip(&b).take_while(|(x, y)| x == y).count();
    let suffix = a[prefix..]
        .iter()
        .rev()
        .zip(b[prefix..].iter().rev())
        .take_while(|(x, y)| x == y)
        .count();
    (
        (b.len() - prefix - suffix) as u32,
        (a.len() - prefix - suffix) as u32,
    )
}

/// The arguments on the row of a tool that has no row of its own kind.
pub fn row_summary(input: &Value) -> String {
    crate::secret_arguments::row_text(input)
        .chars()
        .take(120)
        .collect()
}

/// Lines added and removed by an `Edit`, `MultiEdit` or `Write` call, from its input. A `Write`
/// counts its whole content as added (the previous file is not known here).
pub fn edit_line_counts(tool: &str, input: &Value) -> (u32, u32) {
    let s = |v: &Value, k: &str| v.get(k).and_then(Value::as_str).unwrap_or("").to_string();
    match tool {
        "Edit" => replace_counts(&s(input, "old_string"), &s(input, "new_string")),
        "MultiEdit" => input
            .get("edits")
            .and_then(Value::as_array)
            .map(|edits| {
                edits.iter().fold((0, 0), |(a, r), e| {
                    let (da, dr) = replace_counts(&s(e, "old_string"), &s(e, "new_string"));
                    (a + da, r + dr)
                })
            })
            .unwrap_or((0, 0)),
        "Write" => (line_count(&s(input, "content")), 0),
        _ => (0, 0),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn item(kind: TurnItemKind) -> TurnItem {
        TurnItem {
            id: "i".into(),
            thread_id: "t".into(),
            run_id: "r".into(),
            ordinal: 3,
            created_at_ms: 1_000,
            updated_at_ms: 1_000,
            kind,
        }
    }

    fn command() -> TurnItem {
        item(TurnItemKind::CommandExecution {
            command_id: "toolu_1".into(),
            command: "git status".into(),
            cwd: None,
            exit_code: None,
            duration_ms: None,
            background: false,
        })
    }

    /// `npm run dev` in the background: the tool answers at once, the server goes on.
    #[test]
    fn a_background_command_has_no_exit_code() {
        let mut dev = command();
        if let TurnItemKind::CommandExecution { background, .. } = &mut dev.kind {
            *background = true;
        }
        let started = dev.clone();
        let block = json!({"type": "tool_result",
            "content": "Command running in background with ID: bash_1"});
        assert!(!finish_item(&mut dev, &block, &result_text(&block), 1_020));
        assert!(
            !stop_unfinished(&mut dev, 9_000),
            "the turn ended, not the command"
        );
        assert_eq!(dev, started);
        // One that could not start did end.
        let block = json!({"type": "tool_result", "is_error": true, "content": "Exit code 127"});
        assert!(finish_item(&mut dev, &block, "Exit code 127", 1_020));
    }

    #[test]
    fn a_search_says_how_it_ended() {
        let search = || {
            item(TurnItemKind::WebSearch {
                query: "rust".into(),
                results: 0,
                status: "running".into(),
            })
        };
        let status = |i: &TurnItem| match &i.kind {
            TurnItemKind::WebSearch { status, .. } => status.clone(),
            _ => unreachable!(),
        };
        let (mut done, mut failed, mut cut) = (search(), search(), search());
        assert!(finish_item(&mut done, &json!({}), "Links", 1_001));
        assert!(finish_item(
            &mut failed,
            &json!({"is_error": true}),
            "403",
            1_001
        ));
        assert!(stop_unfinished(&mut cut, 1_001));
        assert_eq!(
            [status(&done), status(&failed), status(&cut)],
            ["completed", "failed", "stopped"]
        );
        // Rows of an older daemon, and older apps, know no status.
        let old = json!({"type": "web_search", "query": "rust", "results": 2});
        let kind: TurnItemKind = serde_json::from_value(old.clone()).unwrap();
        assert_eq!(serde_json::to_value(&kind).unwrap(), old);
    }

    #[test]
    fn a_command_result_sets_exit_code_and_duration() {
        let mut ok = command();
        let block = json!({"type": "tool_result", "tool_use_id": "toolu_1", "content": "clean"});
        assert!(finish_item(&mut ok, &block, &result_text(&block), 1_250));
        assert!(matches!(
            ok.kind,
            TurnItemKind::CommandExecution {
                exit_code: Some(0),
                duration_ms: Some(250),
                ..
            }
        ));
        assert_eq!(ok.ordinal, 3, "finishing a row never renumbers it");

        let mut failed = command();
        let block = json!({"type": "tool_result", "is_error": true,
            "content": [{"type": "text", "text": "Exit code 2\nno such file"}]});
        assert_eq!(result_text(&block), "Exit code 2\nno such file");
        finish_item(&mut failed, &block, &result_text(&block), 1_100);
        assert!(matches!(
            failed.kind,
            TurnItemKind::CommandExecution {
                exit_code: Some(2),
                ..
            }
        ));
    }

    #[test]
    fn other_tools_stop_running() {
        let mut read = item(TurnItemKind::DynamicTool {
            name: "Read".into(),
            summary: "{}".into(),
            status: "running".into(),
            server: None,
            app_html: None,
        });
        let block = json!({"type": "tool_result", "content": "1 fn main() {}"});
        assert!(finish_item(&mut read, &block, "1 fn main() {}", 1_010));
        assert!(
            matches!(&read.kind, TurnItemKind::DynamicTool { status, .. } if status == "completed")
        );

        let mut never = item(TurnItemKind::DynamicTool {
            name: "Task".into(),
            summary: "{}".into(),
            status: "running".into(),
            server: None,
            app_html: None,
        });
        assert!(stop_unfinished(&mut never, 2_000));
        assert!(
            matches!(&never.kind, TurnItemKind::DynamicTool { status, .. } if status == "stopped")
        );
        assert!(
            !stop_unfinished(&mut read, 2_000),
            "a finished row is left alone"
        );

        let mut search = item(TurnItemKind::FileSearch {
            query: "calc".into(),
            matches: 0,
            status: "running".into(),
        });
        finish_item(&mut search, &json!({}), "a.py\nb.py\n", 1_001);
        assert!(matches!(
            search.kind,
            TurnItemKind::FileSearch { matches: 2, ref status, .. } if status == "completed"
        ));
    }

    #[test]
    fn the_row_of_a_tool_hides_a_secret_argument() {
        let input = json!({ "page": "Album", "api_token": "example" });
        assert_eq!(
            row_summary(&input),
            r#"{"api_token":"hidden","page":"Album"}"#
        );
        assert_eq!(row_summary(&json!({})), "{}");
    }

    #[test]
    fn edit_counts_come_from_the_tool_input() {
        assert_eq!(
            edit_line_counts(
                "Edit",
                &json!({"old_string": "def mul(a, b):\n    return a + b\n",
                        "new_string": "def mul(a, b):\n    return a * b\n"})
            ),
            (1, 1)
        );
        assert_eq!(
            edit_line_counts("Write", &json!({"content": "a\nb\nc\n"})),
            (3, 0)
        );
        assert_eq!(
            edit_line_counts(
                "MultiEdit",
                &json!({"edits": [
                    {"old_string": "x", "new_string": "x\ny"},
                    {"old_string": "p\nq", "new_string": ""}
                ]})
            ),
            (1, 2)
        );
        assert_eq!(edit_line_counts("Read", &json!({})), (0, 0));
    }
}
