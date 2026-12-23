//! "Tool calls in chat" (`TimelineDisplayPrefs.swift`, `MobileToolCalls.swift`): which tool rows
//! the timeline keeps. Approvals, questions, errors and every other standalone row always show.

/// What the filter reads of a timeline item.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ToolCallItem {
    pub id: String,
    pub run_id: String,
    /// `kind.type` of the item.
    pub kind: String,
    pub status: Option<String>,
    pub exit_code: Option<i32>,
    /// An MCP app card: a row of its own, never hidden.
    pub is_mcp_card: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ToolCallsChoice {
    pub id: String,
    pub label: String,
}

/// Choices of the phone setting, `show-all` first and by default.
#[uniffi::export]
pub fn mobile_tool_calls_choices() -> Vec<ToolCallsChoice> {
    [
        ("show-all", "Show all"),
        ("hide-successful", "Hide successful"),
        ("hide-all", "Hide all"),
        ("zen", "Zen"),
    ]
    .iter()
    .map(|(id, label)| ToolCallsChoice {
        id: id.to_string(),
        label: label.to_string(),
    })
    .collect()
}

impl ToolCallItem {
    pub fn is_tool_call(&self) -> bool {
        !self.is_mcp_card
            && matches!(
                self.kind.as_str(),
                "command_execution"
                    | "file_change"
                    | "file_search"
                    | "web_search"
                    | "dynamic_tool"
                    | "mcp_tool_call"
            )
    }

    /// Ended with an error: a non-zero exit, a failed or declined status.
    pub fn failed(&self) -> bool {
        if self.kind == "command_execution" {
            return self.exit_code.unwrap_or(0) != 0;
        }
        matches!(
            self.status.as_deref(),
            Some("failed" | "error" | "declined" | "cancelled" | "canceled" | "denied")
        )
    }

    /// A command of the working run without an exit code, or a running status.
    pub fn running(&self, working_run_id: Option<&str>) -> bool {
        if self.kind == "command_execution" {
            return self.exit_code.is_none() && Some(self.run_id.as_str()) == working_run_id;
        }
        matches!(
            self.status.as_deref(),
            Some("running" | "in_progress" | "inProgress" | "pending" | "starting")
        )
    }
}

/// Positions of the items the timeline keeps. `stored`: the value of either app
/// (`fondation.mobile.toolCalls` or `pref.chat.toolCalls`); absent or unknown keeps everything.
#[uniffi::export]
pub fn visible_tool_calls(
    items: Vec<ToolCallItem>,
    stored: Option<String>,
    working_run_id: Option<String>,
) -> Vec<u32> {
    let run = working_run_id.as_deref();
    let keep = |f: &dyn Fn(usize, &ToolCallItem) -> bool| {
        items
            .iter()
            .enumerate()
            .filter(|(i, it)| f(*i, it))
            .map(|(i, _)| i as u32)
            .collect()
    };
    match stored.as_deref() {
        Some("hide-successful" | "hideSuccessful") => {
            keep(&|_, it| !it.is_tool_call() || it.failed() || it.running(run))
        }
        Some("hide-all") => keep(&|_, it| !it.is_tool_call()),
        Some("zen") => {
            // The last message of each run is its final answer; earlier ones are progress notes.
            let mut last = std::collections::HashMap::new();
            for (i, it) in items.iter().enumerate() {
                if it.kind == "assistant_message" {
                    last.insert(it.run_id.as_str(), i);
                }
            }
            keep(&|i, it| {
                !it.is_tool_call()
                    && match it.kind.as_str() {
                        "reasoning" => false,
                        "assistant_message" => last.get(it.run_id.as_str()) == Some(&i),
                        _ => true,
                    }
            })
        }
        _ => keep(&|_, _| true),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(id: &str, kind: &str, exit_code: Option<i32>, status: Option<&str>) -> ToolCallItem {
        ToolCallItem {
            id: id.into(),
            run_id: "r1".into(),
            kind: kind.into(),
            status: status.map(Into::into),
            exit_code,
            is_mcp_card: false,
        }
    }

    fn items() -> Vec<ToolCallItem> {
        vec![
            item("u", "user_message", None, None),
            item("think", "reasoning", None, None),
            item("ok", "command_execution", Some(0), None),
            item("ko", "command_execution", Some(2), None),
            item("note", "assistant_message", None, None),
            item("edit", "file_change", None, Some("modified")),
            item("ask", "approval_request", None, None),
            item("final", "assistant_message", None, None),
        ]
    }

    fn shown(stored: Option<&str>) -> Vec<String> {
        let all = items();
        visible_tool_calls(all.clone(), stored.map(Into::into), None)
            .into_iter()
            .map(|i| all[i as usize].id.clone())
            .collect()
    }

    #[test]
    fn show_all_is_the_default() {
        for v in [None, Some("unknown"), Some("show-all"), Some("showAll")] {
            assert_eq!(shown(v).len(), items().len());
        }
    }

    #[test]
    fn hide_successful_keeps_failures_and_messages() {
        for v in ["hide-successful", "hideSuccessful"] {
            assert_eq!(shown(Some(v)), ["u", "think", "ko", "note", "ask", "final"]);
        }
    }

    #[test]
    fn hide_successful_keeps_the_command_still_running() {
        let run = vec![item("run", "command_execution", None, None)];
        let n = |w: Option<&str>| {
            visible_tool_calls(
                run.clone(),
                Some("hideSuccessful".into()),
                w.map(Into::into),
            )
            .len()
        };
        assert_eq!((n(Some("r1")), n(None)), (1, 0));
    }

    #[test]
    fn hide_all_drops_every_tool_call_but_keeps_messages_and_requests() {
        assert_eq!(
            shown(Some("hide-all")),
            ["u", "think", "note", "ask", "final"]
        );
    }

    #[test]
    fn zen_shows_only_final_answers_and_what_needs_the_user() {
        assert_eq!(shown(Some("zen")), ["u", "ask", "final"]);
    }
}
