//! Links to pull requests, and the panels that open on their own (`PullRequestLinks.swift`).

use std::collections::HashSet;

use serde_json::Value;

use crate::logic::percent::decode_or_raw;
use crate::logic::swift;

/// The pull request of a web link: `/owner/repo/pull/7`, `/pulls/7`, or `/-/merge_requests/7`.
/// The setting `pref.pr.openInApp` and the modifier key that opens the link as usual are the
/// caller's.
#[uniffi::export]
pub fn pull_request_link_number(url: String) -> Option<u64> {
    let (scheme, rest) = url.split_once("://")?;
    if !["http", "https"].contains(&scheme.to_lowercase().as_str()) {
        return None;
    }
    let end = rest.find(['?', '#']).unwrap_or(rest.len());
    let (_, path) = rest[..end].split_once('/')?;
    let path = decode_or_raw(path);
    let parts: Vec<&str> = path.split('/').filter(|p| !p.is_empty()).collect();
    ["pull", "pulls", "merge_requests"].iter().find_map(|m| {
        let i = parts.iter().position(|p| p == m).filter(|i| *i >= 2)?;
        parts.get(i + 1)?.parse().ok().filter(|n| *n > 0)
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ProactivePanel {
    PullRequest,
    Changes,
}

/// What a finished turn changed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct RunChanges {
    pub files: u32,
    pub lines: u32,
}

/// The panel a finished turn opens on its own (setting `pref.pr.openPanelsProactively`): the
/// linked pull request, else the changes from 3 files or 50 lines.
#[uniffi::export]
pub fn proactive_panel(
    has_linked_pull_request: bool,
    changes: RunChanges,
) -> Option<ProactivePanel> {
    if has_linked_pull_request {
        return Some(ProactivePanel::PullRequest);
    }
    (changes.files >= 3 || changes.lines >= 50).then_some(ProactivePanel::Changes)
}

/// Files and lines changed by a run, from the JSON list of the timeline items.
#[uniffi::export]
pub fn run_changes(items_json: String, run_id: String) -> RunChanges {
    let items: Vec<Value> = serde_json::from_str(&items_json).unwrap_or_default();
    let mut paths = HashSet::new();
    let mut lines = 0i64;
    for item in &items {
        let kind = &item["kind"];
        if item["run_id"].as_str() != Some(&run_id) || kind["type"] != "file_change" {
            continue;
        }
        paths.extend(kind["path"].as_str().or(item["id"].as_str()));
        let count = |key: &str| swift::as_int(&kind[key]).unwrap_or(0);
        lines += count("added") + count("removed");
    }
    RunChanges {
        files: paths.len() as u32,
        lines: lines.clamp(0, i64::from(u32::MAX)) as u32,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ChildThreadPlacement {
    MainView,
    SubagentsPanel,
    SideChatPanel,
}

/// Where a click on another thread shows it. `stored`: the setting `pref.chat.openSubagentsIn`.
/// `is_child`: a sub-agent or a side chat of the open thread. `main_key_held`: the key that
/// always opens the main view (Command, or Control on Windows).
#[uniffi::export]
pub fn child_thread_placement(
    stored: Option<String>,
    is_child: bool,
    is_side_chat: bool,
    main_key_held: bool,
) -> ChildThreadPlacement {
    if !is_child || main_key_held || stored.is_some_and(|s| s != "panel") {
        ChildThreadPlacement::MainView
    } else if is_side_chat {
        ChildThreadPlacement::SideChatPanel
    } else {
        ChildThreadPlacement::SubagentsPanel
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn links_give_their_number() {
        for (url, n) in [
            ("https://github.com/o/r/pull/7", Some(7)),
            ("HTTPS://github.com/o/r/pull/7/files?x=1#y", Some(7)),
            ("https://git.example/o/r/pulls/12", Some(12)),
            ("https://gitlab.com/g/s/r/-/merge_requests/3", Some(3)),
            ("https://github.com/o/pull/7", None),
            ("https://github.com/o/r/pull/0", None),
            ("https://github.com/o/r/pull/new", None),
            ("https://github.com/o/r/pulls", None),
            ("https://github.com/o/r/issues/7", None),
            ("ftp://github.com/o/r/pull/7", None),
            ("https://github.com", None),
        ] {
            assert_eq!(pull_request_link_number(url.into()), n, "{url}");
        }
    }

    #[test]
    fn a_large_turn_opens_a_panel() {
        let panel = |linked, files, lines| proactive_panel(linked, RunChanges { files, lines });
        assert_eq!(panel(true, 0, 0), Some(ProactivePanel::PullRequest));
        assert_eq!(panel(false, 3, 0), Some(ProactivePanel::Changes));
        assert_eq!(panel(false, 1, 50), Some(ProactivePanel::Changes));
        assert_eq!(panel(false, 2, 49), None);
        let items = r#"[
            {"id":"1","run_id":"r","kind":{"type":"file_change","path":"a","added":2,"removed":1}},
            {"id":"2","run_id":"r","kind":{"type":"file_change","path":"a","added":4}},
            {"id":"3","run_id":"r","kind":{"type":"file_change"}},
            {"id":"4","run_id":"s","kind":{"type":"file_change","path":"b","added":9}},
            {"id":"5","run_id":"r","kind":{"type":"agent_message","path":"c"}}]"#;
        assert_eq!(
            run_changes(items.into(), "r".into()),
            RunChanges { files: 2, lines: 7 }
        );
    }

    #[test]
    fn child_threads_open_in_their_panel() {
        use ChildThreadPlacement::*;
        let place = |s: Option<&str>, child, side, key| {
            child_thread_placement(s.map(Into::into), child, side, key)
        };
        assert_eq!(place(None, true, false, false), SubagentsPanel);
        assert_eq!(place(Some("panel"), true, true, false), SideChatPanel);
        assert_eq!(place(Some("main"), true, true, false), MainView);
        assert_eq!(place(None, true, true, true), MainView);
        assert_eq!(place(None, false, false, false), MainView);
    }
}
