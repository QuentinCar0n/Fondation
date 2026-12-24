//! The Git controls of a thread: what the quick action does, the rows of the sheet, their hints.

use std::collections::{HashMap, HashSet};

use serde::Deserialize;
use serde_json::json;

use crate::logic::error::LogicError;
use crate::logic::plan::{CallPlan, counted, read};
use crate::logic::swift_text::{count, trim};

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ThreadGitInput {
    /// `GitAction::Status`, none while it was not read.
    pub status_json: Option<String>,
    /// `GitAction::PullRequests`.
    pub pull_requests_json: Option<String>,
    pub thread_branch: Option<String>,
    /// The thread has its own worktree: its branch wins over the one of the checkout.
    pub has_worktree: bool,
    /// A git action runs.
    pub busy: bool,
    /// Scope `source-control:write` of this connection.
    pub can_write: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum GitRun {
    Commit,
    Push,
    CommitPush,
    CommitPushPr,
    CreatePr,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum GitQuickKind {
    /// Does nothing: the hint says why.
    Hint,
    Pull,
    ViewPr,
    Run {
        run: GitRun,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GitQuickAction {
    pub label: String,
    pub enabled: bool,
    pub kind: GitQuickKind,
    pub hint: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum GitRowKind {
    Commit,
    Push,
    ViewPr,
    CreatePr,
    PullLatest,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GitRow {
    pub kind: GitRowKind,
    pub label: String,
    pub enabled: bool,
    pub detail: Option<String>,
}

/// The git state of a thread, ready to draw.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThreadGit {
    pub known: bool,
    pub is_repo: bool,
    /// None: detached HEAD.
    pub branch: Option<String>,
    /// main, master, trunk or develop.
    pub on_default_branch: bool,
    pub pull_request: Option<u64>,
    pub pull_request_url: Option<String>,
    /// Row of the menu: the branch cut to 18 characters, and "2 changed · 1 ahead".
    pub menu_branch: String,
    pub menu_status: String,
    /// Under the title of the sheet.
    pub summary: String,
    pub quick: GitQuickAction,
    pub rows: Vec<GitRow>,
}

struct State {
    known: bool,
    is_repo: bool,
    branch: Option<String>,
    changed: usize,
    ahead: u32,
    behind: u32,
    has_upstream: bool,
    has_remote: bool,
    pr: Option<(u64, String)>,
    busy: bool,
}

#[derive(Deserialize)]
struct Status {
    is_repo: bool,
    branch: Option<String>,
    dirty_files: usize,
    ahead: u32,
    behind: u32,
    has_upstream: Option<bool>,
    has_remote: Option<bool>,
}

#[derive(Deserialize)]
struct Pull {
    number: u64,
    state: String,
    head_ref: String,
    url: String,
}

fn is_default(branch: &str) -> bool {
    matches!(branch, "main" | "master" | "trunk" | "develop")
}

fn state(input: &ThreadGitInput) -> State {
    let status = input
        .status_json
        .as_deref()
        .and_then(|j| read::<Status>(j).ok());
    let Some(s) = status else {
        return State {
            known: false,
            is_repo: true,
            branch: input.thread_branch.clone(),
            changed: 0,
            ahead: 0,
            behind: 0,
            has_upstream: false,
            has_remote: false,
            pr: None,
            busy: input.busy,
        };
    };
    let branch = if input.has_worktree {
        input.thread_branch.clone().or(s.branch)
    } else if s.is_repo {
        s.branch
    } else {
        input.thread_branch.clone()
    };
    let has_upstream = s.has_upstream.unwrap_or(s.ahead > 0 || s.behind > 0);
    let pulls: Vec<Pull> = input
        .pull_requests_json
        .as_deref()
        .and_then(|j| read(j).ok())
        .unwrap_or_default();
    State {
        known: true,
        is_repo: s.is_repo,
        pr: pulls
            .into_iter()
            .find(|p| p.state.eq_ignore_ascii_case("open") && Some(&p.head_ref) == branch.as_ref())
            .map(|p| (p.number, p.url)),
        branch,
        changed: s.dirty_files,
        ahead: s.ahead,
        behind: s.behind,
        has_upstream,
        has_remote: s.has_remote.unwrap_or(has_upstream),
        busy: input.busy,
    }
}

const IN_PROGRESS: &str = "Git action in progress.";

fn quick(s: &State) -> GitQuickAction {
    let hint = |label: &str, hint: &str| GitQuickAction {
        label: label.into(),
        enabled: false,
        kind: GitQuickKind::Hint,
        hint: Some(hint.into()),
    };
    let does = |label: &str, kind| GitQuickAction {
        label: label.into(),
        enabled: true,
        kind,
        hint: None,
    };
    let run = |label: &str, run| does(label, GitQuickKind::Run { run });
    let view = || does("View PR", GitQuickKind::ViewPr);
    if !s.is_repo {
        return hint("Git unavailable", "This workspace is not a git repository.");
    }
    if s.busy {
        return hint("Commit", IN_PROGRESS);
    }
    if !s.known {
        return hint("Commit", "Git status is unavailable.");
    }
    let Some(branch) = &s.branch else {
        return hint(
            "Commit",
            "Create and checkout a branch before pushing or opening a PR.",
        );
    };
    let (has_pr, ahead, behind) = (s.pr.is_some(), s.ahead > 0, s.behind > 0);
    // On these, a new pull request makes no sense.
    let push_only = has_pr || is_default(branch);
    let push = || {
        if push_only {
            run("Push", GitRun::Push)
        } else {
            run("Push & create PR", GitRun::CreatePr)
        }
    };
    if s.changed > 0 {
        return if behind || (!s.has_upstream && !s.has_remote) {
            run("Commit", GitRun::Commit)
        } else if push_only {
            run("Commit & push", GitRun::CommitPush)
        } else {
            run("Commit, push & PR", GitRun::CommitPushPr)
        };
    }
    if !s.has_upstream {
        return if has_pr && !ahead {
            view()
        } else if !s.has_remote {
            hint(
                "Push",
                "Add an \"origin\" remote before pushing or creating a PR.",
            )
        } else if !ahead {
            hint("Push", "No local commits to push.")
        } else {
            push()
        };
    }
    match (ahead, behind) {
        (true, true) => hint(
            "Sync branch",
            "Branch has diverged from upstream. Rebase/merge first.",
        ),
        (false, true) => does("Pull", GitQuickKind::Pull),
        (true, false) => push(),
        _ if has_pr => view(),
        _ => hint("Commit", "Branch is up to date. No action needed."),
    }
}

fn rows(s: &State) -> Vec<GitRow> {
    if !s.is_repo || !s.known {
        return vec![];
    }
    let free = !s.busy && s.branch.is_some();
    let target = s.has_upstream || s.has_remote;
    let ready = free && s.ahead > 0 && s.behind == 0 && target;
    let row = |kind, label: &str, enabled: bool, on: Option<String>, why: &str| GitRow {
        kind,
        label: label.into(),
        enabled,
        detail: if enabled {
            on
        } else if s.busy {
            Some(IN_PROGRESS.into())
        } else {
            Some(why.into())
        },
    };
    let mut out = vec![
        row(
            GitRowKind::Commit,
            "Commit",
            !s.busy && s.changed > 0,
            Some(format!("{} changed", counted(s.changed, "file", "files"))),
            "Worktree is clean. Make changes before committing.",
        ),
        row(
            GitRowKind::Push,
            "Push",
            ready && s.changed == 0,
            Some(format!(
                "{} ahead",
                counted(s.ahead as usize, "commit", "commits")
            )),
            if s.changed > 0 {
                "Commit or stash local changes before pushing."
            } else if s.behind > 0 {
                "Branch is behind upstream. Pull/rebase before pushing."
            } else if !target {
                "Add an \"origin\" remote before pushing."
            } else {
                "No local commits to push."
            },
        ),
    ];
    out.push(match &s.pr {
        Some((number, _)) => GitRow {
            kind: GitRowKind::ViewPr,
            label: "View PR".into(),
            enabled: !s.busy,
            detail: Some(format!("PR #{number} open")),
        },
        None => row(
            GitRowKind::CreatePr,
            "Create PR",
            ready,
            None,
            if s.ahead == 0 {
                "No local commits to include in a PR."
            } else if s.behind > 0 {
                "Branch is behind upstream. Pull/rebase before creating a PR."
            } else {
                "Add an \"origin\" remote before creating a PR."
            },
        ),
    });
    if s.behind > 0 {
        out.push(GitRow {
            kind: GitRowKind::PullLatest,
            label: "Pull latest".into(),
            enabled: !s.busy,
            detail: Some(format!(
                "{} behind upstream",
                counted(s.behind as usize, "commit", "commits")
            )),
        });
    }
    out
}

fn status_line(s: &State, changed: String) -> String {
    let mut parts = Vec::new();
    if s.changed > 0 {
        parts.push(changed);
    } else if s.ahead == 0 && s.behind == 0 {
        parts.push("Clean".into());
    }
    if s.ahead > 0 {
        parts.push(format!("{} ahead", s.ahead));
    }
    if s.behind > 0 {
        parts.push(format!("{} behind", s.behind));
    }
    parts.join(" · ")
}

/// Over 18 characters: the first 9, an ellipsis, the last 8.
fn menu_branch(branch: &str) -> String {
    if count(branch) <= 18 {
        return branch.into();
    }
    let chars: Vec<char> = branch.chars().collect();
    let head: String = chars[..9].iter().collect();
    let tail: String = chars[chars.len() - 8..].iter().collect();
    format!("{head}…{tail}")
}

#[uniffi::export]
pub fn thread_git(input: ThreadGitInput) -> ThreadGit {
    let s = state(&input);
    let mut quick = quick(&s);
    if !input.can_write && matches!(quick.kind, GitQuickKind::Pull | GitQuickKind::Run { .. }) {
        quick.enabled = false;
        quick.hint = Some("This connection cannot change source control.".into());
    }
    let (menu_status, summary) = if !s.known {
        ("Checking status".into(), "Loading branch status…".into())
    } else if !s.is_repo {
        ("Not a repo".into(), "Not a git repository".into())
    } else {
        let files = format!("{} changed", counted(s.changed, "file", "files"));
        let mut long = status_line(&s, files);
        if let Some((number, _)) = &s.pr {
            if !long.is_empty() {
                long.push_str(" · ");
            }
            long.push_str(&format!("PR #{number} open"));
        }
        (status_line(&s, format!("{} changed", s.changed)), long)
    };
    ThreadGit {
        known: s.known,
        is_repo: s.is_repo,
        on_default_branch: s.branch.as_deref().is_some_and(is_default),
        pull_request: s.pr.as_ref().map(|p| p.0),
        pull_request_url: s.pr.as_ref().map(|p| p.1.clone()),
        menu_branch: menu_branch(s.branch.as_deref().unwrap_or("Detached HEAD")),
        menu_status,
        summary,
        quick,
        rows: rows(&s),
        branch: s.branch,
    }
}

/// Whether the action asks first: everything that leaves the machine, on a default branch.
#[uniffi::export]
pub fn git_run_asks_first(run: GitRun, on_default_branch: bool) -> bool {
    run != GitRun::Commit && on_default_branch
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GitConfirmTexts {
    pub title: String,
    pub description: String,
    /// Goes on with the default branch.
    pub proceed: String,
}

#[uniffi::export]
pub fn git_confirm_texts(run: GitRun, branch: String) -> GitConfirmTexts {
    let (title, does, proceed) = match run {
        GitRun::CommitPush => (
            "Commit & push to default branch?",
            "commit and push changes",
            format!("Commit & push to {branch}"),
        ),
        GitRun::Push => (
            "Push to default branch?",
            "push local commits",
            format!("Push to {branch}"),
        ),
        GitRun::CommitPushPr => (
            "Commit, push & create PR from default branch?",
            "commit, push, and create a PR",
            "Commit, push & create PR".into(),
        ),
        GitRun::CreatePr | GitRun::Commit => (
            "Push & create PR from default branch?",
            "push local commits and create a PR",
            "Push & create PR".into(),
        ),
    };
    GitConfirmTexts {
        title: title.into(),
        description: format!(
            "This action will {does} on \"{branch}\". You can continue on this branch or create \
             a feature branch and run the same action there."
        ),
        proceed,
    }
}

/// One call of a run. They go in order and the first refusal stops them.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum GitRunStep {
    /// `GitAction::CreateBranch` with `git_feature_branch`.
    CreateBranch,
    /// Every changed file, with a message written by the machine; on a new branch when asked.
    Commit {
        new_branch: bool,
    },
    Push,
    /// `git_create_pull_request_plan`.
    CreatePullRequest,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GitRunPlan {
    /// "Committing…", for the pill.
    pub label: String,
    pub steps: Vec<GitRunStep>,
}

#[uniffi::export]
pub fn git_run_plan(run: GitRun, feature_branch: bool) -> GitRunPlan {
    use GitRunStep::*;
    let commits = matches!(
        run,
        GitRun::Commit | GitRun::CommitPush | GitRun::CommitPushPr
    );
    let mut steps = Vec::new();
    if commits {
        steps.push(Commit {
            new_branch: feature_branch,
        });
    } else if feature_branch {
        steps.push(CreateBranch);
    }
    if run != GitRun::Commit {
        steps.push(Push);
    }
    if matches!(run, GitRun::CommitPushPr | GitRun::CreatePr) {
        steps.push(CreatePullRequest);
    }
    let label = match run {
        _ if commits => "Committing…",
        GitRun::Push => "Pushing…",
        _ => "Creating PR…",
    };
    GitRunPlan {
        label: label.into(),
        steps,
    }
}

#[derive(Deserialize)]
struct Ref {
    name: String,
    is_current: bool,
    is_remote: bool,
}

fn refs(json: &str) -> Vec<Ref> {
    read(json).unwrap_or_default()
}

/// The first free `feature/update-<n>`. `refs_json`: `GitAction::Refs`.
#[uniffi::export]
pub fn git_feature_branch(refs_json: String) -> String {
    let taken: HashSet<String> = refs(&refs_json).into_iter().map(|r| r.name).collect();
    (1..)
        .map(|n| format!("feature/update-{n}"))
        .find(|name| !taken.contains(name))
        .unwrap_or_default()
}

/// What was typed as a branch name: trimmed, spaces turned into dashes; none when empty.
#[uniffi::export]
pub fn git_branch_name(text: String) -> Option<String> {
    let name = trim(&text).replace(' ', "-");
    (!name.is_empty()).then_some(name)
}

/// Title of a new pull request: the message of the last commit, else the thread, else "Update".
#[uniffi::export]
pub fn git_pull_request_title(
    commits_json: Option<String>,
    thread_title: Option<String>,
) -> String {
    #[derive(Deserialize)]
    struct Commit {
        message: String,
    }
    let last = commits_json
        .and_then(|j| read::<Vec<Commit>>(&j).ok())
        .and_then(|c| c.into_iter().next())
        .map(|c| c.message);
    let filled = |t: &String| !trim(t).is_empty();
    last.filter(filled)
        .or(thread_title.filter(filled))
        .unwrap_or_else(|| "Update".into())
}

#[uniffi::export]
pub fn git_create_pull_request_plan(
    project_id: String,
    thread_id: Option<String>,
    title: String,
) -> CallPlan {
    CallPlan::post(
        format!("/api/projects/{project_id}/prs"),
        json!({ "title": title, "body": "" }),
    )
    .seconds(60)
    .maybe("thread_id", thread_id)
}

/// Moves the thread into a new worktree. Read the shell again after it.
#[uniffi::export]
pub fn git_create_worktree_plan(
    thread_id: String,
    base_branch: String,
    branch: String,
) -> CallPlan {
    CallPlan::post(
        format!("/api/threads/{thread_id}/worktree"),
        json!({ "base_branch": base_branch, "branch": branch }),
    )
    .seconds(60)
}

/// The body of a refusal, else "The host did not answer.".
#[uniffi::export]
pub fn git_refusal(body: String) -> String {
    if body.is_empty() {
        "The host did not answer.".into()
    } else {
        body
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GitBranchRow {
    pub name: String,
    pub caption: String,
    pub is_current: bool,
    /// Checked out in another worktree: git refuses to switch to it.
    pub elsewhere: bool,
}

/// The local branches of "Existing branches". `worktrees_json`: `GitAction::Worktrees`.
#[uniffi::export]
pub fn git_branch_rows(
    refs_json: String,
    worktrees_json: Option<String>,
    thread_worktree: Option<String>,
) -> Vec<GitBranchRow> {
    #[derive(Deserialize)]
    struct Worktree {
        path: String,
        branch: Option<String>,
    }
    let mut by_branch: HashMap<String, String> = HashMap::new();
    let list: Vec<Worktree> = worktrees_json
        .and_then(|j| read(&j).ok())
        .unwrap_or_default();
    for w in list {
        if let Some(branch) = w.branch {
            by_branch.entry(branch).or_insert(w.path);
        }
    }
    let row = |r: Ref| {
        let worktree = by_branch.get(&r.name);
        let here = r.is_current || (worktree.is_some() && worktree == thread_worktree.as_ref());
        let caption = match worktree {
            Some(_) if here => "Checked out in this thread",
            Some(_) => "Checked out in another worktree",
            None if matches!(r.name.as_str(), "main" | "master") => "Default branch",
            None => "Local branch",
        };
        GitBranchRow {
            caption: caption.into(),
            is_current: r.is_current,
            elsewhere: worktree.is_some() && !here,
            name: r.name,
        }
    };
    let local = refs(&refs_json).into_iter().filter(|r| !r.is_remote);
    local.map(row).collect()
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GitCommitFile {
    pub path: String,
    pub name: String,
    pub folder: String,
    pub added: u32,
    pub removed: u32,
}

/// The files of the commit sheet. `diff_json`: `GET /api/threads/<id>/diff?scope=uncommitted`,
/// for the counts of lines.
#[uniffi::export]
pub fn git_commit_files(
    changed_json: String,
    diff_json: Option<String>,
) -> Result<Vec<GitCommitFile>, LogicError> {
    #[derive(Deserialize)]
    struct Changed {
        path: String,
    }
    #[derive(Deserialize)]
    struct Lines {
        path: String,
        added: u32,
        removed: u32,
    }
    let mut lines: HashMap<String, (u32, u32)> = HashMap::new();
    let diff: Vec<Lines> = diff_json.and_then(|j| read(&j).ok()).unwrap_or_default();
    for d in diff {
        lines.entry(d.path).or_insert((d.added, d.removed));
    }
    let file = |c: Changed| {
        let (name, folder) = super::name_and_folder(&c.path);
        let (added, removed) = lines.get(&c.path).copied().unwrap_or_default();
        GitCommitFile {
            path: c.path,
            name,
            folder,
            added,
            removed,
        }
    };
    let changed: Vec<Changed> = read(&changed_json)?;
    Ok(changed.into_iter().map(file).collect())
}

/// "2 of 3 selected · +10 −4".
#[uniffi::export]
pub fn git_commit_selection(files: Vec<GitCommitFile>, excluded: Vec<String>) -> String {
    let excluded: HashSet<&str> = excluded.iter().map(String::as_str).collect();
    let taken: Vec<_> = files
        .iter()
        .filter(|f| !excluded.contains(f.path.as_str()))
        .collect();
    format!(
        "{} of {} selected · +{} −{}",
        taken.len(),
        files.len(),
        taken.iter().map(|f| f.added).sum::<u32>(),
        taken.iter().map(|f| f.removed).sum::<u32>(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn git(status: &str, change: impl Fn(&mut ThreadGitInput)) -> ThreadGit {
        let mut input = ThreadGitInput {
            status_json: Some(status.into()),
            pull_requests_json: Some(
                r#"[{"number":7,"state":"OPEN","head_ref":"topic","url":"https://x/pull/7"}]"#
                    .into(),
            ),
            can_write: true,
            ..Default::default()
        };
        change(&mut input);
        thread_git(input)
    }

    fn status(
        branch: &str,
        changed: u32,
        ahead: u32,
        behind: u32,
        up: bool,
        remote: bool,
    ) -> String {
        json!({ "is_repo": true, "branch": branch, "dirty_files": changed, "ahead": ahead,
            "behind": behind, "has_upstream": up, "has_remote": remote })
        .to_string()
    }

    #[test]
    fn quick_action_of_each_state() {
        // branch, changed, ahead, behind, upstream, remote: label, enabled
        for (s, label, enabled) in [
            (status("wip", 2, 0, 1, true, true), "Commit", true),
            (status("wip", 2, 0, 0, false, false), "Commit", true),
            (status("main", 2, 0, 0, true, true), "Commit & push", true),
            (status("topic", 2, 0, 0, true, true), "Commit & push", true),
            (
                status("wip", 2, 0, 0, true, true),
                "Commit, push & PR",
                true,
            ),
            (status("topic", 0, 0, 0, false, false), "View PR", true),
            (status("wip", 0, 1, 0, false, false), "Push", false),
            (status("wip", 0, 0, 0, false, true), "Push", false),
            (
                status("wip", 0, 1, 0, false, true),
                "Push & create PR",
                true,
            ),
            (status("main", 0, 1, 0, false, true), "Push", true),
            (status("wip", 0, 1, 1, true, true), "Sync branch", false),
            (status("wip", 0, 0, 3, true, true), "Pull", true),
            (status("wip", 0, 1, 0, true, true), "Push & create PR", true),
            (status("topic", 0, 0, 0, true, true), "View PR", true),
            (status("wip", 0, 0, 0, true, true), "Commit", false),
        ] {
            let q = git(&s, |_| {}).quick;
            assert_eq!((q.label.as_str(), q.enabled), (label, enabled), "{s}");
            assert_eq!(q.hint.is_some(), !enabled);
        }
    }

    #[test]
    fn blocked_states() {
        let s = status("wip", 2, 0, 0, true, true);
        let busy = git(&s, |i| i.busy = true);
        assert_eq!(busy.quick.hint.as_deref(), Some(IN_PROGRESS));
        assert!(busy.rows.iter().all(|r| !r.enabled));
        let read_only = git(&s, |i| i.can_write = false).quick;
        assert!(!read_only.enabled);
        assert_eq!(
            read_only.hint.as_deref(),
            Some("This connection cannot change source control.")
        );
        let view = git(&status("topic", 0, 0, 0, true, true), |i| {
            i.can_write = false
        });
        assert!(view.quick.enabled);
        let unknown = thread_git(ThreadGitInput {
            thread_branch: Some("wip".into()),
            ..Default::default()
        });
        assert_eq!(unknown.menu_status, "Checking status");
        assert_eq!(unknown.summary, "Loading branch status…");
        assert!(unknown.rows.is_empty() && unknown.is_repo);
        let none = git(
            r#"{"is_repo":false,"branch":null,"dirty_files":0,"ahead":0,"behind":0}"#,
            |_| {},
        );
        assert_eq!(none.quick.label, "Git unavailable");
        assert_eq!(none.menu_status, "Not a repo");
        let detached = git(
            r#"{"is_repo":true,"branch":null,"dirty_files":1,"ahead":0,"behind":0}"#,
            |_| {},
        );
        assert_eq!(detached.menu_branch, "Detached HEAD");
        assert!(!detached.quick.enabled);
    }

    #[test]
    fn rows_and_lines() {
        let g = git(&status("wip", 1, 2, 0, true, true), |_| {});
        assert_eq!(g.menu_status, "1 changed · 2 ahead");
        assert_eq!(g.summary, "1 file changed · 2 ahead");
        let details: Vec<_> = g
            .rows
            .iter()
            .map(|r| (r.enabled, r.detail.clone()))
            .collect();
        assert_eq!(
            details,
            [
                (true, Some("1 file changed".into())),
                (
                    false,
                    Some("Commit or stash local changes before pushing.".into())
                ),
                (true, None),
            ]
        );
        let behind = git(&status("topic", 0, 0, 2, true, true), |_| {});
        assert_eq!(behind.rows[2].kind, GitRowKind::ViewPr);
        assert_eq!(behind.rows[2].detail.as_deref(), Some("PR #7 open"));
        assert_eq!(
            behind.rows[3].detail.as_deref(),
            Some("2 commits behind upstream")
        );
        assert_eq!(behind.summary, "2 behind · PR #7 open");
        // A worktree keeps its own branch.
        let worktree = git(&status("main", 0, 0, 0, true, true), |i| {
            i.thread_branch = Some("topic".into());
            i.has_worktree = true;
        });
        assert_eq!(worktree.pull_request, Some(7));
        assert_eq!(
            menu_branch("feature/a-very-long-name"),
            "feature/a…ong-name"
        );
        assert_eq!(menu_branch("exactly-18-letters"), "exactly-18-letters");
    }

    #[test]
    fn runs() {
        use GitRunStep::*;
        let steps = |run, feature| git_run_plan(run, feature).steps;
        assert_eq!(steps(GitRun::Commit, false), [Commit { new_branch: false }]);
        assert_eq!(
            steps(GitRun::CommitPushPr, true),
            [Commit { new_branch: true }, Push, CreatePullRequest]
        );
        assert_eq!(
            steps(GitRun::CreatePr, true),
            [CreateBranch, Push, CreatePullRequest]
        );
        assert_eq!(git_run_plan(GitRun::CreatePr, false).label, "Creating PR…");
        assert!(git_run_asks_first(GitRun::Push, true));
        assert!(!git_run_asks_first(GitRun::Commit, true));
        let texts = git_confirm_texts(GitRun::Push, "main".into());
        assert_eq!(texts.proceed, "Push to main");
        assert_eq!(
            texts.description,
            "This action will push local commits on \"main\". You can continue on this branch or \
             create a feature branch and run the same action there."
        );
    }

    #[test]
    fn branches_and_files() {
        let refs = r#"[{"name":"main","is_current":false,"is_remote":false},
            {"name":"feature/update-1","is_current":true,"is_remote":false},
            {"name":"other","is_current":false,"is_remote":false},
            {"name":"origin/main","is_current":false,"is_remote":true}]"#;
        assert_eq!(git_feature_branch(refs.into()), "feature/update-2");
        let rows = git_branch_rows(
            refs.into(),
            Some(
                r#"[{"path":"/w","branch":"other"},{"path":"/r","branch":"feature/update-1"}]"#
                    .into(),
            ),
            None,
        );
        let captions: Vec<_> = rows
            .iter()
            .map(|r| (r.caption.as_str(), r.elsewhere))
            .collect();
        assert_eq!(
            captions,
            [
                ("Default branch", false),
                ("Checked out in this thread", false),
                ("Checked out in another worktree", true)
            ]
        );
        assert_eq!(
            git_branch_name("  my branch ".into()).as_deref(),
            Some("my-branch")
        );
        assert_eq!(git_branch_name("  ".into()), None);
        let files = git_commit_files(
            r#"[{"path":"src/a.rs","status":"M"},{"path":"b","status":"A"}]"#.into(),
            Some(r#"[{"path":"src/a.rs","added":3,"removed":1}]"#.into()),
        )
        .unwrap();
        assert_eq!(
            (files[0].name.as_str(), files[0].folder.as_str()),
            ("a.rs", "src")
        );
        assert_eq!(
            git_commit_selection(files, vec!["b".into()]),
            "1 of 2 selected · +3 −1"
        );
        assert_eq!(git_pull_request_title(Some("[]".into()), None), "Update");
        assert_eq!(
            git_pull_request_title(Some(r#"[{"message":"Fix"}]"#.into()), Some("T".into())),
            "Fix"
        );
    }
}
