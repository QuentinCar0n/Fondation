//! What a screen reader says of the open thread (`ScreenReaderStatus.swift`), after the setting
//! `pref.chat.srAnnouncements`.

use std::collections::HashMap;

use crate::logic::swift;
use crate::logic::swift_text::last_path_component;

/// What the thread waits for or does; `None` when it rests.
#[uniffi::export]
pub fn thread_spoken_status(
    run_kind: String,
    pending_approvals: u32,
    pending_request_kind: Option<String>,
) -> Option<String> {
    let text = if pending_approvals > 0 || pending_request_kind.as_deref() == Some("approval") {
        "Needs approval"
    } else if run_kind == "awaiting_input" || pending_request_kind.is_some() {
        "Needs input"
    } else {
        match run_kind.as_str() {
            "starting" | "running" | "awaiting_checkpoint" => "Working",
            "compacting" => "Compacting",
            "paused_usage_limit" => "Usage limit",
            "failed" => "Failed",
            _ => return None,
        }
    };
    Some(text.into())
}

/// `Needs approval - Fix login`, or the thread name alone when it rests.
#[uniffi::export]
pub fn thread_window_title(status: Option<String>, thread_title: String) -> String {
    match status {
        None => thread_title,
        Some(s) if thread_title.is_empty() => s,
        Some(s) => format!("{s} - {thread_title}"),
    }
}

/// What the announcements read of a timeline item.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct SpokenItem {
    pub id: String,
    /// `kind.type`.
    pub kind: String,
    pub streaming: bool,
    /// Text of a message, command, path, query or name of a tool, after the kind.
    pub detail: Option<String>,
}

/// What to say when the open thread goes from `old` to `new` (same thread). `mode`: `off`,
/// `status` (the default, also when unknown), `statusAndMessages` or `everything`. The steps come
/// first, then the status that followed them.
#[uniffi::export]
pub fn thread_announcements(
    old_status: Option<String>,
    new_status: Option<String>,
    old_items: Vec<SpokenItem>,
    new_items: Vec<SpokenItem>,
    mode: Option<String>,
) -> Vec<String> {
    let (messages, steps) = match mode.as_deref() {
        Some("off") => return Vec::new(),
        Some("statusAndMessages") => (true, false),
        Some("everything") => (true, true),
        _ => (false, false),
    };
    let mut out = Vec::new();
    if messages {
        let was_streaming: HashMap<&str, bool> = old_items
            .iter()
            .map(|it| (it.id.as_str(), it.streaming))
            .collect();
        let last_answer = new_items
            .iter()
            .rfind(|it| it.kind == "assistant_message")
            .map(|it| it.id.as_str());
        let detail = |it: &SpokenItem, fallback: &str| -> String {
            it.detail.clone().unwrap_or_else(|| fallback.into())
        };
        for it in &new_items {
            // Rows that just finished: new and complete, or a reply that stopped streaming.
            if it.streaming || was_streaming.get(it.id.as_str()) == Some(&false) {
                continue;
            }
            match it.kind.as_str() {
                "assistant_message" => {
                    // The final answer is not read: the status says the agent finished.
                    let text = it.detail.as_deref().map(swift::trim).unwrap_or_default();
                    let is_final = new_status.is_none() && last_answer == Some(it.id.as_str());
                    if !is_final && !text.is_empty() {
                        out.push(swift::prefix(text, 400).into());
                    }
                }
                "command_execution" if steps => {
                    out.push(format!("Ran {}", detail(it, "a command")));
                }
                "file_change" if steps => out.push(format!(
                    "Edited {}",
                    last_path_component(&detail(it, "a file"))
                )),
                // Swift says a file search in "statusAndMessages" too: its `where` holds for
                // the last pattern only.
                "file_search" => out.push(format!("Searched {}", detail(it, ""))),
                "web_search" if steps => out.push(format!("Searched {}", detail(it, ""))),
                "dynamic_tool" => out.push(format!("Used {}", detail(it, "a tool"))),
                "mcp_tool_call" if steps => out.push(format!("Used {}", detail(it, "a tool"))),
                _ => {}
            }
        }
    }
    if old_status != new_status {
        match new_status.as_deref() {
            Some("Working") if old_status.is_none() => out.push("Agent started".into()),
            Some(s @ ("Needs approval" | "Needs input" | "Failed" | "Usage limit")) => {
                out.push(s.into());
            }
            None => out.push("Agent finished".into()),
            _ => {}
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(id: &str, kind: &str, detail: Option<&str>) -> SpokenItem {
        SpokenItem {
            id: id.into(),
            kind: kind.into(),
            streaming: false,
            detail: detail.map(Into::into),
        }
    }
    fn items() -> Vec<SpokenItem> {
        vec![
            item("u", "user_message", Some("Go")),
            item("think", "reasoning", Some("Hmm")),
            item("ok", "command_execution", Some("ls")),
            item("ko", "command_execution", Some("make")),
            item("note", "assistant_message", Some("Looking")),
            item("edit", "file_change", Some("src/a.swift")),
            item("ask", "approval_request", None),
            item("final", "assistant_message", Some("Done")),
        ]
    }
    fn say(
        old: Option<&str>,
        new: Option<&str>,
        old_items: Vec<SpokenItem>,
        new_items: Vec<SpokenItem>,
        mode: &str,
    ) -> Vec<String> {
        let s = |v: Option<&str>| v.map(String::from);
        thread_announcements(s(old), s(new), old_items, new_items, s(Some(mode)))
    }

    #[test]
    fn status_and_title() {
        let st = |k: &str, n, r: Option<&str>| thread_spoken_status(k.into(), n, r.map(Into::into));
        assert_eq!(st("running", 1, None).as_deref(), Some("Needs approval"));
        assert_eq!(
            st("awaiting_input", 0, None).as_deref(),
            Some("Needs input")
        );
        assert_eq!(
            st("idle", 0, Some("secret")).as_deref(),
            Some("Needs input")
        );
        assert_eq!(st("completed", 0, None), None);
        let title = |s: Option<&str>, t: &str| thread_window_title(s.map(Into::into), t.into());
        assert_eq!(
            title(Some("Needs approval"), "Fix login"),
            "Needs approval - Fix login"
        );
        assert_eq!(title(None, "Fix login"), "Fix login");
        assert_eq!(title(Some("Failed"), ""), "Failed");
    }

    #[test]
    fn status_mode_says_only_transitions() {
        assert_eq!(
            say(None, Some("Working"), vec![], vec![], "status"),
            ["Agent started"]
        );
        assert_eq!(
            say(Some("Working"), None, vec![], items(), "status"),
            ["Agent finished"]
        );
        assert!(say(None, Some("Working"), vec![], vec![], "off").is_empty());
        assert!(
            say(
                Some("Needs input"),
                Some("Working"),
                vec![],
                vec![],
                "status"
            )
            .is_empty()
        );
    }

    #[test]
    fn messages_and_steps_follow_the_mode() {
        let w = Some("Working");
        let old = || items()[..1].to_vec();
        assert_eq!(
            say(w, w, old(), items(), "statusAndMessages"),
            ["Looking", "Done"]
        );
        assert_eq!(
            say(w, w, old(), items(), "everything"),
            ["Ran ls", "Ran make", "Looking", "Edited a.swift", "Done"]
        );
        // The turn ends: its last answer is not read, the steps come before the status.
        assert_eq!(
            say(w, None, old(), items(), "statusAndMessages"),
            ["Looking", "Agent finished"]
        );
    }

    #[test]
    fn a_reply_is_read_when_it_stops_streaming() {
        let mut streaming = item("a", "assistant_message", Some("Hel"));
        streaming.streaming = true;
        let w = Some("Working");
        let mode = "statusAndMessages";
        assert!(say(w, w, vec![], vec![streaming.clone()], mode).is_empty());
        let done = vec![item("a", "assistant_message", Some(" Hello "))];
        assert_eq!(say(w, w, vec![streaming], done.clone(), mode), ["Hello"]);
        assert!(say(w, w, done.clone(), done, mode).is_empty());
    }
}
