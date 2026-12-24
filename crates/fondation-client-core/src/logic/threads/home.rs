//! HOME: the new chat of the phone apps (`MobileChatsLanding.swift`, `MobileHomeContinueCard.swift`,
//! `MobileThreadDraftContext.swift`, `MobileThreadB2CloneBanner.swift`): the chats it offers to go
//! back to, the branch it starts from, a project still being cloned.

use std::collections::HashSet;

use fondation_protocol::GitBranchRef;
use serde::Deserialize;

use super::chat_list::is_bot_project;
use crate::ffi_types::ThreadView;
use crate::logic::composer::send::is_run_working;
use crate::logic::error::LogicError;
use crate::logic::plan::{CallPlan, read, segment};
use crate::logic::swift;

fn needs_you(t: &ThreadView) -> bool {
    t.status == "awaiting_input" || t.pending_approvals > 0
}

/// A chat of the new chat page.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HomeChat {
    pub thread_id: String,
    /// First line of the title; "New chat" when it has none.
    pub title: String,
    pub needs_you: bool,
    pub working: bool,
    /// Start of the running turn (Unix ms).
    pub started_at_ms: Option<i64>,
}

fn chat(t: &ThreadView, untitled: &str) -> HomeChat {
    let title = swift::trim(t.title.lines().find(|l| !l.is_empty()).unwrap_or(""));
    HomeChat {
        thread_id: t.id.clone(),
        title: if title.is_empty() { untitled } else { title }.into(),
        needs_you: needs_you(t),
        working: is_run_working(t.status.clone()),
        started_at_ms: t.run_started_at_ms,
    }
}

/// The latest chats above the composer, at most `limit` (5, or 3 with very large text). Without
/// side chats, sub-agents, bots and archived chats.
#[uniffi::export]
pub fn home_recent_chats(
    threads: Vec<ThreadView>,
    archived: Vec<String>,
    bot_threads: Vec<String>,
    limit: u32,
) -> Vec<HomeChat> {
    let hidden: HashSet<String> = archived.into_iter().chain(bot_threads).collect();
    let mut shown: Vec<ThreadView> = threads
        .into_iter()
        .filter(|t| {
            !t.is_side_chat
                && t.parent_thread_id.is_none()
                && !hidden.contains(&t.id)
                && !is_bot_project(t)
        })
        .collect();
    shown.sort_by_key(|t| std::cmp::Reverse(t.updated_at_ms));
    shown
        .iter()
        .take(limit as usize)
        .map(|t| chat(t, "New chat"))
        .collect()
}

/// The one chat of the line "Continue": the latest that waits for the user, else the latest at
/// work, which only counts while the machine answers.
#[uniffi::export]
pub fn home_continue_chat(threads: Vec<ThreadView>, connected: bool) -> Option<HomeChat> {
    let open = || {
        threads
            .iter()
            .filter(|t| !t.is_side_chat && t.archived_at_ms.is_none())
    };
    let latest = |t: &&ThreadView| t.updated_at_ms;
    open()
        .filter(|t| needs_you(t))
        .max_by_key(latest)
        .or_else(|| {
            open()
                .filter(|t| connected && is_run_working(t.status.clone()))
                .max_by_key(latest)
        })
        .map(|t| chat(t, "Untitled chat"))
}

/// Where a new chat starts, chosen for one project.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct DraftBranch {
    /// A worktree of its own, from `branch`; else the checkout of the project.
    pub worktree: bool,
    pub branch: Option<String>,
    pub start_from_remote: bool,
}

/// A branch of the sheet.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DraftBranchRow {
    pub name: String,
    /// `current`, `worktree`, `remote`, `default`.
    pub badge: Option<String>,
    pub selected: bool,
}

/// The sheet "Branch" and the words of its chip.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DraftBranches {
    pub rows: Vec<DraftBranchRow>,
    /// `main`, or `From main (remote)` with a worktree.
    pub label: String,
    /// The branch a worktree starts from, for the machine; `None` in the checkout.
    pub base_branch: Option<String>,
    /// A worktree needs a branch and there is none.
    pub needs_branch: bool,
}

fn refs(json: Option<&str>) -> Vec<GitBranchRef> {
    json.and_then(|j| serde_json::from_str(j).ok())
        .unwrap_or_default()
}

/// `refs_json`: the answer of `git/refs`, none while it loads. `status_branch`: the branch of
/// `git/status`. `query`: the search field.
#[uniffi::export]
pub fn draft_branches(
    draft: DraftBranch,
    refs_json: Option<String>,
    status_branch: Option<String>,
    root_path: String,
    default_branch: Option<String>,
    query: String,
) -> DraftBranches {
    let all = refs(refs_json.as_deref());
    let local: HashSet<&str> = all
        .iter()
        .filter(|r| !r.is_remote)
        .map(|r| r.name.as_str())
        .collect();
    let current = all.iter().find(|r| r.is_current && !r.is_remote);
    let selected = draft
        .branch
        .clone()
        .or_else(|| current.map(|r| r.name.clone()));
    let main = default_branch.unwrap_or_else(|| "main".into());
    let short = |name: &str| name.split_once('/').map_or(name, |(_, n)| n).to_string();
    let q = swift::trim(&query).to_lowercase();
    let offered = |remote: bool| all.iter().filter(move |r| r.is_remote == remote);
    let rows = offered(false)
        .chain(offered(true).filter(|r| draft.worktree && !local.contains(short(&r.name).as_str())))
        .filter(|r| r.name.to_lowercase().contains(&q))
        .map(|r| DraftBranchRow {
            badge: if r.is_current {
                Some("current")
            } else if r.worktree_path.as_ref().is_some_and(|p| *p != root_path) {
                Some("worktree")
            } else if r.is_remote {
                Some("remote")
            } else if r.name == main {
                Some("default")
            } else {
                None
            }
            .map(Into::into),
            selected: selected.as_ref() == Some(&r.name),
            name: r.name.clone(),
        })
        .collect();
    let known = selected.clone().or(status_branch);
    let label = if refs_json.is_none() && draft.branch.is_none() {
        "Loading branches…".to_string()
    } else {
        let name = known.clone().unwrap_or_else(|| "main".into());
        match (draft.worktree, draft.start_from_remote) {
            (false, _) => name,
            (true, false) => format!("From {name}"),
            (true, true) => format!("From {name} (remote)"),
        }
    };
    let base = known.filter(|_| draft.worktree);
    DraftBranches {
        rows,
        label,
        needs_branch: draft.worktree && base.is_none() && refs_json.is_some(),
        base_branch: base.map(|b| {
            if draft.start_from_remote {
                format!("origin/{b}")
            } else {
                b
            }
        }),
    }
}

/// A branch was picked for a worktree: a remote one is kept under its own name, started from the
/// remote side. In the checkout the app switches branch first (`draft_switch_plan`).
#[uniffi::export]
pub fn draft_pick_branch(draft: DraftBranch, refs_json: String, name: String) -> DraftBranch {
    let remote = refs(Some(&refs_json))
        .iter()
        .any(|r| r.is_remote && r.name == name);
    match name.split_once('/') {
        Some((_, short)) if draft.worktree && remote => DraftBranch {
            branch: Some(short.into()),
            start_from_remote: true,
            ..draft
        },
        _ => DraftBranch {
            branch: Some(name),
            ..draft
        },
    }
}

#[uniffi::export]
pub fn draft_switch_plan(project_id: String, branch: String) -> CallPlan {
    CallPlan::post(
        format!("/api/projects/{}/git/switch", segment(&project_id)),
        serde_json::json!({ "name": branch }),
    )
}

/// Why the branch was not checked out. `None`: it was.
#[uniffi::export]
pub fn draft_switch_failure(status: u16, body: String) -> Option<String> {
    if (200..300).contains(&status) {
        return None;
    }
    let text = swift::json_object(&body)
        .and_then(|o| Some(o.get("error")?.as_str()?.to_string()))
        .unwrap_or(body);
    let text = swift::trim(&text);
    Some(if text.is_empty() || status == 0 {
        "The branch could not be checked out.".into()
    } else {
        text.into()
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ClonePhase {
    Cloning,
    Failed,
    Cancelled,
}

/// The card over a new chat whose project is being cloned.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CloneBanner {
    pub phase: ClonePhase,
    /// "Cloning kiwi".
    pub title: String,
    pub detail: Option<String>,
    /// Ask `GET /api/projects/{id}/clone` again after this.
    pub poll_after_ms: u64,
}

/// `None`: nothing to say, the clone is done or there was none. A message cannot be sent before.
#[uniffi::export]
pub fn clone_banner(status: u16, body: String, project_name: String) -> Option<CloneBanner> {
    #[derive(Deserialize)]
    struct Status {
        phase: String,
        message: Option<String>,
    }
    let s: Status = read::<Status>(&body).ok().filter(|_| status == 200)?;
    let said = s.message.filter(|m| !m.trim().is_empty());
    let (phase, title, detail) = match s.phase.as_str() {
        "cloning" => (
            ClonePhase::Cloning,
            format!("Cloning {project_name}"),
            Some(said.unwrap_or_else(|| "Cloning repository".into())),
        ),
        "failed" => (
            ClonePhase::Failed,
            format!("Failed to clone {project_name}"),
            said,
        ),
        "cancelled" => (
            ClonePhase::Cancelled,
            format!("Cancelled cloning {project_name}"),
            said,
        ),
        _ => return None,
    };
    Some(CloneBanner {
        phase,
        title,
        detail,
        poll_after_ms: if phase == ClonePhase::Cloning {
            1_000
        } else {
            3_000
        },
    })
}

/// Whether the folder of a project is a Git repository, and its branch: `git/status`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DraftCheckout {
    pub is_repository: bool,
    pub branch: Option<String>,
}

#[uniffi::export]
pub fn draft_checkout(json: String) -> Result<DraftCheckout, LogicError> {
    let s: fondation_protocol::GitStatusInfo = read(&json)?;
    Ok(DraftCheckout {
        is_repository: s.is_repo,
        branch: s.branch,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn thread(id: &str, status: &str, at: i64) -> ThreadView {
        ThreadView {
            id: id.into(),
            title: id.into(),
            status: status.into(),
            updated_at_ms: at,
            project_id: Some("p".into()),
            ..Default::default()
        }
    }
    fn ids(l: &[HomeChat]) -> Vec<&str> {
        l.iter().map(|c| c.thread_id.as_str()).collect()
    }

    #[test]
    fn the_latest_chats_without_the_ones_of_other_pages() {
        let mut side = thread("side", "idle", 9);
        side.is_side_chat = true;
        let mut child = thread("child", "idle", 9);
        child.parent_thread_id = Some("a".into());
        let mut bot = thread("bot", "idle", 9);
        bot.project_id = Some("prj_bot_1".into());
        let mut b = thread("b", "awaiting_input", 5);
        b.title = "\n  Second try \nmore".into();
        let mut untitled = thread("c", "running", 4);
        untitled.title = " ".into();
        let list = vec![
            thread("a", "idle", 1),
            side,
            child,
            bot,
            b,
            untitled,
            thread("gone", "idle", 8),
            thread("home", "idle", 7),
        ];
        let l = home_recent_chats(list.clone(), vec!["gone".into()], vec!["home".into()], 5);
        assert_eq!(ids(&l), ["b", "c", "a"]);
        assert_eq!((l[0].title.as_str(), l[0].needs_you), ("Second try", true));
        assert_eq!((l[1].title.as_str(), l[1].working), ("New chat", true));
        assert_eq!(home_recent_chats(list, vec![], vec![], 2).len(), 2);
    }

    #[test]
    fn the_line_continue_prefers_a_chat_that_waits() {
        let list = vec![
            thread("w", "running", 9),
            thread("n1", "awaiting_input", 2),
            thread("n2", "awaiting_input", 3),
        ];
        assert_eq!(
            home_continue_chat(list.clone(), true).unwrap().thread_id,
            "n2"
        );
        let work = vec![list[0].clone(), thread("i", "idle", 10)];
        assert_eq!(
            home_continue_chat(work.clone(), true).unwrap().thread_id,
            "w"
        );
        assert_eq!(
            home_continue_chat(work, false),
            None,
            "nothing proves it still runs"
        );
    }

    const REFS: &str = r#"[{"name":"main","is_current":true,"is_remote":false,"worktree_path":"/p"},
        {"name":"fix","is_current":false,"is_remote":false,"worktree_path":"/w/fix"},
        {"name":"origin/main","is_current":false,"is_remote":true},
        {"name":"origin/feat/x","is_current":false,"is_remote":true}]"#;

    fn sheet(draft: DraftBranch, refs: Option<&str>, query: &str) -> DraftBranches {
        draft_branches(
            draft,
            refs.map(Into::into),
            Some("main".into()),
            "/p".into(),
            None,
            query.into(),
        )
    }

    #[test]
    fn the_branches_of_a_draft() {
        let here = sheet(DraftBranch::default(), Some(REFS), "");
        let rows: Vec<_> = here
            .rows
            .iter()
            .map(|r| (r.name.as_str(), r.badge.as_deref(), r.selected))
            .collect();
        assert_eq!(
            rows,
            [
                ("main", Some("current"), true),
                ("fix", Some("worktree"), false)
            ]
        );
        assert_eq!((here.label.as_str(), here.base_branch), ("main", None));

        let tree = DraftBranch {
            worktree: true,
            ..Default::default()
        };
        let t = sheet(tree.clone(), Some(REFS), "X");
        assert_eq!(
            t.rows.iter().map(|r| r.name.as_str()).collect::<Vec<_>>(),
            ["fix", "origin/feat/x"]
        );
        assert_eq!(
            (t.label.as_str(), t.base_branch.as_deref()),
            ("From main", Some("main"))
        );

        let picked = draft_pick_branch(tree.clone(), REFS.into(), "origin/feat/x".into());
        assert_eq!(
            (picked.branch.as_deref(), picked.start_from_remote),
            (Some("feat/x"), true)
        );
        let p = sheet(picked, Some(REFS), "");
        assert_eq!(
            (p.label.as_str(), p.base_branch.as_deref()),
            ("From feat/x (remote)", Some("origin/feat/x"))
        );
        // "feat/x" as a local name is not a remote one.
        assert!(!draft_pick_branch(tree.clone(), "[]".into(), "feat/x".into()).start_from_remote);

        assert_eq!(
            sheet(DraftBranch::default(), None, "").label,
            "Loading branches…"
        );
        let none = draft_branches(
            tree,
            Some("[]".into()),
            None,
            "/p".into(),
            None,
            String::new(),
        );
        assert!(none.needs_branch && none.rows.is_empty());
    }

    #[test]
    fn a_switch_that_failed_says_why() {
        assert_eq!(draft_switch_failure(200, "{}".into()), None);
        let why = |s, b: &str| draft_switch_failure(s, b.into()).unwrap();
        assert_eq!(why(409, r#"{"error":"Local changes"}"#), "Local changes");
        assert_eq!(why(500, " plain "), "plain");
        assert_eq!(why(0, "x"), "The branch could not be checked out.");
    }

    #[test]
    fn a_clone_says_where_it_is() {
        let b = |s, j: &str| clone_banner(s, j.into(), "kiwi".into());
        let c = b(200, r#"{"phase":"cloning","message":null}"#).unwrap();
        assert_eq!(
            (c.title.as_str(), c.detail.as_deref()),
            ("Cloning kiwi", Some("Cloning repository"))
        );
        let f = b(200, r#"{"phase":"failed","message":"No access"}"#).unwrap();
        assert_eq!(
            (f.phase, f.detail.as_deref()),
            (ClonePhase::Failed, Some("No access"))
        );
        assert_eq!(
            b(200, r#"{"phase":"cancelled","message":" "}"#)
                .unwrap()
                .detail,
            None
        );
        assert_eq!(b(200, r#"{"phase":"done","message":null}"#), None);
        assert_eq!(b(404, ""), None);
    }
}
