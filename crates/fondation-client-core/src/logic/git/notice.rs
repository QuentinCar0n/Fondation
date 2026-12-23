//! Notices about the branch of a thread: "Branch changed from ...", and the worktree a new thread
//! can take again (`BranchChangeNotice.swift`, `FondationAPI+PreviousWorktree.swift`).

use std::collections::HashMap;

use fondation_protocol::{GitBranchRef, GitStatusInfo};

use crate::logic::ordering::NO_PROJECT_ID;
use crate::logic::swift_text::{last_path_component, trim};

/// What is known of the thread and of the checkout. The two JSON texts are the answers of
/// `git/status` and `git/refs`, none while they load.
#[derive(Debug, Clone, Default, uniffi::Record)]
pub struct BranchNoticeInput {
    pub thread_project_id: String,
    pub thread_branch: Option<String>,
    pub thread_worktree_path: Option<String>,
    pub status_json: Option<String>,
    pub status_project_id: Option<String>,
    pub refs_json: Option<String>,
    pub refs_project_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BranchChange {
    /// The branch the thread ran on.
    pub from: String,
    /// The branch checked out now in the project's folder.
    pub to: String,
}

/// The notice, only from safe data: nothing while something loads, for a chat without a project,
/// a thread with its own worktree, a detached HEAD, or a branch that is not there any more.
#[uniffi::export]
pub fn branch_change_notice(input: BranchNoticeInput) -> Option<BranchChange> {
    let project = &input.thread_project_id;
    if project == NO_PROJECT_ID
        || !input.thread_worktree_path.unwrap_or_default().is_empty()
        || input.status_project_id.as_ref() != Some(project)
        || input.refs_project_id.as_ref() != Some(project)
    {
        return None;
    }
    let status: GitStatusInfo = serde_json::from_str(&input.status_json?).ok()?;
    let refs: Vec<GitBranchRef> = serde_json::from_str(&input.refs_json?).ok()?;
    let from = trim(input.thread_branch.as_deref()?);
    let to = trim(status.branch.as_deref()?);
    let exists = || refs.iter().any(|r| !r.is_remote && r.name == from);
    (status.is_repo && !from.is_empty() && !to.is_empty() && from != to && exists()).then(|| {
        BranchChange {
            from: from.into(),
            to: to.into(),
        }
    })
}

/// The setting `branchChangeNoticeDismissed` holds, per thread, the pair that was closed.
fn dismissed_value(notice: &BranchChange) -> String {
    format!("{}\n{}", notice.from, notice.to)
}

fn dismissed_map(stored: Option<&str>) -> HashMap<String, String> {
    stored
        .and_then(|s| serde_json::from_str(s).ok())
        .unwrap_or_default()
}

/// Whether the cross was tapped for this very pair: another branch brings the notice back.
#[uniffi::export]
pub fn branch_notice_dismissed(
    stored: Option<String>,
    thread_id: String,
    notice: BranchChange,
) -> bool {
    dismissed_map(stored.as_deref()).get(&thread_id) == Some(&dismissed_value(&notice))
}

/// The setting to store after a tap on the cross.
#[uniffi::export]
pub fn dismiss_branch_notice(
    stored: Option<String>,
    thread_id: String,
    notice: BranchChange,
) -> String {
    let mut map = dismissed_map(stored.as_deref());
    map.insert(thread_id, dismissed_value(&notice));
    serde_json::json!(map).to_string()
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorktreeThread {
    pub project_id: String,
    pub title: String,
    pub branch: Option<String>,
    pub worktree_path: Option<String>,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PreviousWorktree {
    pub path: String,
    pub branch: String,
    pub thread_title: String,
    /// The folder's name, for the Workspace menu.
    pub label: String,
}

/// "Composer: Previous Worktree": the worktree of the thread of this project changed last.
/// `threads`: the active ones, then the settled ones; the first of two equal dates wins.
#[uniffi::export]
pub fn previous_worktree(
    project_id: Option<String>,
    threads: Vec<WorktreeThread>,
) -> Option<PreviousWorktree> {
    let project = project_id?;
    let filled = |s: &Option<String>| s.as_deref().is_some_and(|s| !s.is_empty());
    let mut best: Option<WorktreeThread> = None;
    for t in threads {
        if t.project_id == project
            && filled(&t.worktree_path)
            && filled(&t.branch)
            && best
                .as_ref()
                .is_none_or(|b| b.updated_at_ms < t.updated_at_ms)
        {
            best = Some(t);
        }
    }
    let t = best?;
    let path = t.worktree_path?;
    // Windows paths too: the machine may be a PC.
    let label = last_path_component(path.trim_end_matches('\\'));
    let label = label.rsplit('\\').next().unwrap_or(label).to_string();
    Some(PreviousWorktree {
        label,
        path,
        branch: t.branch?,
        thread_title: t.title,
    })
}

/// The command that gives a new thread an existing worktree. The daemon takes it from the host
/// only (403 for a paired device): on a phone the choice cannot be kept.
#[uniffi::export]
pub fn worktree_bound_command(thread_id: String, branch: String, path: String) -> String {
    serde_json::json!({
        "type": "worktree_bound",
        "thread_id": thread_id,
        "branch": branch,
        "worktree_path": path,
    })
    .to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn status(branch: Option<&str>, repo: bool) -> Option<String> {
        Some(
            json!({"is_repo": repo, "branch": branch, "dirty_files": 0, "ahead": 0, "behind": 0,
                "push_hooks": null})
            .to_string(),
        )
    }
    fn refs(names: &[&str]) -> Option<String> {
        let list: Vec<_> = names
            .iter()
            .map(|n| json!({"name": n, "is_current": false, "is_remote": false}))
            .collect();
        Some(json!(list).to_string())
    }
    fn input(branch: Option<&str>, status_json: Option<String>) -> BranchNoticeInput {
        BranchNoticeInput {
            thread_project_id: "p1".into(),
            thread_branch: branch.map(Into::into),
            thread_worktree_path: None,
            status_json,
            status_project_id: Some("p1".into()),
            refs_json: refs(&["main", "feature"]),
            refs_project_id: Some("p1".into()),
        }
    }
    fn change(from: &str, to: &str) -> BranchChange {
        BranchChange {
            from: from.into(),
            to: to.into(),
        }
    }

    #[test]
    fn shows_only_for_a_real_change() {
        let eval = |to| branch_change_notice(input(Some("feature"), status(Some(to), true)));
        assert_eq!(eval("main"), Some(change("feature", "main")));
        assert_eq!(eval("feature"), None);
    }

    #[test]
    fn stays_hidden_without_safe_data() {
        let base = || input(Some("feature"), status(Some("main"), true));
        let none = |i: BranchNoticeInput| assert_eq!(branch_change_notice(i), None);
        none(input(Some("feature"), None));
        none(BranchNoticeInput {
            status_project_id: Some("p2".into()),
            ..base()
        });
        none(BranchNoticeInput {
            refs_project_id: None,
            ..base()
        });
        none(input(None, status(Some("main"), true)));
        none(input(Some(""), status(Some("main"), true)));
        let no = || Some(NO_PROJECT_ID.to_string());
        none(BranchNoticeInput {
            thread_project_id: NO_PROJECT_ID.into(),
            status_project_id: no(),
            refs_project_id: no(),
            ..base()
        });
        none(BranchNoticeInput {
            thread_worktree_path: Some("/tmp/wt".into()),
            ..base()
        });
        none(input(Some("feature"), status(None, false)));
        none(input(Some("feature"), status(None, true)));
        none(input(Some("feature"), status(Some(""), true)));
    }

    #[test]
    fn ignores_a_default_branch_that_does_not_exist() {
        let eval = |names: &[&str]| {
            branch_change_notice(BranchNoticeInput {
                refs_json: refs(names),
                ..input(Some("main"), status(Some("master"), true))
            })
        };
        assert_eq!(eval(&["master"]), None);
        assert_eq!(eval(&["main", "master"]), Some(change("main", "master")));
    }

    #[test]
    fn dismissal_persists_per_thread_and_pair() {
        let is = |stored: Option<&str>, thread: &str, to: &str| {
            branch_notice_dismissed(stored.map(Into::into), thread.into(), change("feature", to))
        };
        assert!(!is(None, "t1", "main"));
        let stored = dismiss_branch_notice(None, "t1".into(), change("feature", "main"));
        assert!(is(Some(&stored), "t1", "main"));
        assert!(!is(Some(&stored), "t2", "main"));
        assert!(!is(Some(&stored), "t1", "release"));
        let both = dismiss_branch_notice(Some(stored), "t2".into(), change("a", "b"));
        assert!(is(Some(&both), "t1", "main"));
    }

    #[test]
    fn the_last_worktree_of_the_project_comes_back() {
        let thread = |title: &str, project: &str, path: &str, at| WorktreeThread {
            project_id: project.into(),
            title: title.into(),
            branch: Some("b".into()),
            worktree_path: Some(path.into()),
            updated_at_ms: at,
        };
        let threads = vec![
            thread("old", "p", "/w/old", 1),
            thread("first", "p", "/w/first", 5),
            thread("same date", "p", "/w/second", 5),
            thread("other project", "q", "/w/q", 9),
            thread("no worktree", "p", "", 9),
        ];
        let found = previous_worktree(Some("p".into()), threads.clone()).unwrap();
        assert_eq!(
            (found.label.as_str(), found.thread_title.as_str()),
            ("first", "first")
        );
        assert_eq!(previous_worktree(None, threads), None);
        let pc = previous_worktree(Some("p".into()), vec![thread("w", "p", r"C:\w\wt1", 1)]);
        assert_eq!(pc.unwrap().label, "wt1");
    }
}
