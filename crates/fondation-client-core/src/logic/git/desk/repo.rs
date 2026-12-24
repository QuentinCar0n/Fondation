//! The git control of a thread: the main button, its menu, the commit, publish and pull request
//! dialogs (`GitActions.swift`, `PullRequestSheets.swift`).

use fondation_protocol::GitStatusInfo;
use serde::Deserialize;
use serde_json::json;

use crate::logic::git::GitAction;
use crate::logic::plan::{CallPlan, body_or_http, is_ok, read};
use crate::logic::swift_text::{is_number, last_path_component, trim};

/// What the control knows. The JSON texts are the answers of `GitAction::Status` and `Refs`.
#[derive(Debug, Clone, Default, uniffi::Record)]
pub struct RepoInput {
    pub status_json: Option<String>,
    pub refs_json: Option<String>,
    pub thread_open: bool,
    /// Branch the thread was opened on.
    pub thread_branch: Option<String>,
    /// Folder of its worktree; none for the main checkout.
    pub worktree_path: Option<String>,
    /// Live threads in that worktree, this one too.
    pub threads_in_checkout: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum RepoAction {
    Commit,
    CommitPush,
    CommitPushPr,
    CreatePr,
    Push,
    Pull,
    SyncRef,
    Publish,
    Init,
    CheckoutPr,
    LinkPr,
    RemoveCheckout,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RepoActionRow {
    pub action: RepoAction,
    pub title: String,
    /// Why it does not work now; none when it does.
    pub reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RepoControl {
    pub is_repo: bool,
    pub branch: String,
    pub detached: bool,
    /// A commit there asks first.
    pub on_default_branch: bool,
    pub primary: RepoActionRow,
    pub menu: Vec<RepoActionRow>,
    /// Orange line under the menu.
    pub other_branch: Option<String>,
    /// Red line under the menu.
    pub detached_note: Option<String>,
    /// Title of the question of "Remove checkout".
    pub remove_question: String,
}

const DETACHED: &str = "Create and checkout a ref before pushing or opening a pull request.";
const NO_ORIGIN: &str = "Add an \"origin\" remote before pushing.";
const UP_TO_DATE: &str = "Branch is up to date. No action needed.";

fn is_default(branch: &str) -> bool {
    matches!(branch, "main" | "master" | "trunk" | "develop")
}

fn full(text: &Option<String>) -> Option<&str> {
    text.as_deref().filter(|t| !t.is_empty())
}

fn row(action: RepoAction, title: &str, reason: Option<&str>) -> RepoActionRow {
    RepoActionRow {
        action,
        title: title.into(),
        reason: reason.map(Into::into),
    }
}

#[uniffi::export]
pub fn repo_control(input: RepoInput) -> RepoControl {
    #[derive(Deserialize)]
    struct Ref {
        #[serde(default)]
        is_remote: bool,
    }
    let status = input
        .status_json
        .as_deref()
        .and_then(|j| read::<GitStatusInfo>(j).ok());
    let refs: Vec<Ref> = input
        .refs_json
        .as_deref()
        .and_then(|j| read(j).ok())
        .unwrap_or_default();
    let has_remote = refs.iter().any(|r| r.is_remote);
    let is_repo = status.as_ref().is_none_or(|s| s.is_repo);
    let dirty = status.as_ref().is_some_and(|s| s.dirty_files > 0);
    let (ahead, behind) = status.as_ref().map_or((0, 0), |s| (s.ahead, s.behind));
    let current = status.as_ref().and_then(|s| s.branch.clone());
    let detached = status.is_some() && is_repo && full(&current).is_none();
    let branch = current
        .or(input.thread_branch.clone())
        .unwrap_or_else(|| "main".into());

    let primary = if !is_repo {
        row(RepoAction::Init, "Initialize Git", None)
    } else if !has_remote && dirty {
        row(RepoAction::Commit, "Commit", None)
    } else if !has_remote {
        row(RepoAction::Publish, "Publish repository", None)
    } else if ahead > 0 && behind > 0 {
        let why = "Branch has diverged from upstream. Rebase/merge first.";
        row(RepoAction::SyncRef, "Sync ref", Some(why))
    } else if dirty {
        row(RepoAction::CommitPush, "Commit & push", None)
    } else if behind > 0 {
        row(RepoAction::Pull, "Pull", None)
    } else if ahead > 0 {
        row(RepoAction::Push, "Push", None)
    } else {
        row(RepoAction::Commit, "Commit", Some(UP_TO_DATE))
    };

    let commit = (!dirty).then_some("Worktree is clean. Make changes before committing.");
    let unreachable = if detached {
        Some(DETACHED)
    } else {
        (!has_remote).then_some(NO_ORIGIN)
    };
    let push = unreachable.or(if behind > 0 {
        Some("Branch is behind upstream. Pull/rebase before pushing.")
    } else {
        (ahead == 0).then_some("No local commits to push.")
    });
    let on_default =
        format!("{branch} is the default branch. Create a feature ref to open a pull request.");
    let create = unreachable.or(is_default(&branch).then_some(on_default.as_str()));
    let mut menu = Vec::new();
    if !is_repo {
        menu.push(row(RepoAction::Init, "Initialize Git", None));
    } else {
        menu.push(row(RepoAction::Commit, "Commit", commit));
        if has_remote {
            let pull = (behind == 0).then_some(UP_TO_DATE);
            menu.push(row(RepoAction::CommitPush, "Commit & push", commit));
            menu.push(row(RepoAction::Push, "Push", push));
            menu.push(row(RepoAction::Pull, "Pull", pull));
        }
        menu.push(row(RepoAction::Publish, "Publish repository...", None));
        if has_remote {
            let all = "Commit, push & create PR";
            let link = (!input.thread_open).then_some("Open a thread first.");
            menu.push(row(RepoAction::CommitPushPr, all, commit.or(create)));
            menu.push(row(RepoAction::CreatePr, "Create PR", create));
            menu.push(row(RepoAction::CheckoutPr, "Checkout pull request", None));
            menu.push(row(RepoAction::LinkPr, "Link pull request to thread", link));
        }
        if input.worktree_path.is_some() {
            menu.push(row(RepoAction::RemoveCheckout, "Remove checkout", None));
        }
    }

    let elsewhere = is_repo
        && !detached
        && !branch.is_empty()
        && full(&input.thread_branch).is_some_and(|t| t != branch);
    let label = full(&input.thread_branch)
        .or(input.worktree_path.as_deref().map(last_path_component))
        .unwrap_or(&branch);
    let n = input.threads_in_checkout;
    let s = if n == 1 { "" } else { "s" };
    RepoControl {
        is_repo,
        detached,
        on_default_branch: is_default(&branch),
        primary,
        menu,
        other_branch: elsewhere.then(|| "You're currently checked out on another branch.".into()),
        detached_note: detached.then(|| {
            "Detached HEAD: create and check out a branch to enable push and pull request actions."
                .into()
        }),
        remove_question: format!("Remove checkout \"{label}\" and delete its {n} thread{s}?"),
        branch,
    }
}

/// The commit dialog of one of the three commit actions.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CommitDialogTexts {
    /// Title of the dialog and of its button.
    pub title: String,
    pub pushes: bool,
    pub creates_pull_request: bool,
    /// Name proposed for "Commit on new branch".
    pub new_branch: String,
    /// Asked before a commit on a default branch.
    pub guard_title: String,
    pub guard_message: String,
    pub guard_continue: String,
}

#[uniffi::export]
pub fn commit_dialog_texts(action: RepoAction, branch: String) -> CommitDialogTexts {
    let same =
        "You can continue on this ref or create a feature ref and run the same action there.";
    let (title, guard, message, go) = match action {
        RepoAction::CommitPushPr => (
            "Commit, push & create PR",
            "Commit, push & create PR from default ref?",
            format!(
                "This action will commit, push, and create a pull request on \"{branch}\". {same}"
            ),
            format!("Continue on {branch}"),
        ),
        RepoAction::CommitPush => (
            "Commit & push",
            "Commit & push to default ref?",
            format!("This action will commit and push changes on \"{branch}\". {same}"),
            format!("Commit & push to {branch}"),
        ),
        _ => (
            "Commit",
            "Run action on default branch?",
            format!("{branch} is the default branch."),
            "Continue".into(),
        ),
    };
    CommitDialogTexts {
        title: title.into(),
        pushes: matches!(action, RepoAction::CommitPush | RepoAction::CommitPushPr),
        creates_pull_request: action == RepoAction::CommitPushPr,
        new_branch: format!("fondation/{branch}-changes"),
        guard_title: guard.into(),
        guard_message: message,
        guard_continue: go,
    }
}

/// Title of the pull request that follows a commit: the first line of its message, else the
/// branch.
#[uniffi::export]
pub fn commit_pull_request_title(
    message: String,
    new_branch: Option<String>,
    branch: String,
) -> String {
    let first = message.split('\n').find(|l| !l.is_empty()).map_or("", trim);
    match first {
        "" => new_branch.unwrap_or(branch),
        line => line.into(),
    }
}

/// Title proposed by "Create PR": `feature/fix-login-bug` gives "Fix Login Bug".
#[uniffi::export]
pub fn branch_pull_request_title(branch: String) -> String {
    let last = branch.rsplit('/').find(|p| !p.is_empty()).unwrap_or("");
    let mut out = String::new();
    let mut start = true;
    for c in last.chars().map(|c| if c == '-' { ' ' } else { c }) {
        if start {
            out.extend(c.to_uppercase());
        } else {
            out.extend(c.to_lowercase());
        }
        start = c.is_whitespace();
    }
    out
}

/// `base` empty: the default branch of the host.
#[uniffi::export]
pub fn create_pull_request_plan(
    project_id: String,
    thread_id: Option<String>,
    title: String,
    body: String,
    draft: bool,
    base: String,
) -> CallPlan {
    let mut wire = json!({ "title": title, "body": body, "draft": draft });
    if !trim(&base).is_empty() {
        wire["base"] = json!(trim(&base));
    }
    CallPlan::post(format!("/api/projects/{project_id}/prs"), wire)
        .seconds(120)
        .maybe("thread_id", thread_id)
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum CreatedPullRequest {
    /// `url` opens in the browser; it may be empty.
    Created {
        url: String,
    },
    Failed {
        message: String,
    },
}

#[uniffi::export]
pub fn created_pull_request(status: u16, body: String) -> CreatedPullRequest {
    #[derive(Deserialize)]
    struct Answer {
        url: String,
    }
    if is_ok(status) {
        let url = read::<Answer>(&body).map(|a| a.url).unwrap_or_default();
        return CreatedPullRequest::Created { url };
    }
    CreatedPullRequest::Failed {
        message: match status {
            0 => "The environment did not answer.".into(),
            _ => body_or_http(status, &body),
        },
    }
}

/// What "Publish repository" sends, and what it says once done.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PublishRequest {
    pub action: GitAction,
    /// "web-shop is now live on Github".
    pub done: String,
}

/// `text`: a name, or an address (it holds `/` or `:`). `provider`: github, gitlab, other.
#[uniffi::export]
pub fn publish_request(
    text: String,
    project_name: String,
    provider: String,
    remote: String,
    is_public: bool,
    protocol: String,
) -> PublishRequest {
    let is_address = text.contains(['/', ':']);
    let place = if is_address {
        text.clone()
    } else {
        let mut c = provider.chars();
        c.next()
            .map(|f| f.to_uppercase().collect::<String>() + c.as_str())
            .unwrap_or_default()
    };
    let name = match (is_address, text.is_empty()) {
        (true, _) => String::new(),
        (_, true) => project_name.clone(),
        _ => text.clone(),
    };
    PublishRequest {
        done: format!("{project_name} is now live on {place}"),
        action: GitAction::Publish {
            repository: if is_address { text } else { String::new() },
            remote,
            provider,
            name,
            is_public,
            protocol,
        },
    }
}

/// `42`, `#42`, or an address of a pull or merge request.
#[uniffi::export]
pub fn pull_request_reference(text: String) -> Option<u64> {
    let t = trim(&text);
    if let Ok(n) = t.strip_prefix('#').unwrap_or(t).parse() {
        return Some(n);
    }
    let marks = ["/pull/", "/merge_requests/", "/pullrequest/"];
    let (_, rest) = marks.iter().find_map(|m| t.split_once(m))?;
    let end = rest.find(|c| !is_number(c)).unwrap_or(rest.len());
    rest[..end].parse().ok()
}

/// Whether a row answers the search of the sheet "Link pull request": a reference finds its
/// number, other words the title, the branch or the author.
#[uniffi::export]
pub fn pull_request_answers(
    query: String,
    number: u64,
    title: String,
    head_ref: String,
    author: String,
) -> bool {
    let q = trim(&query).to_lowercase();
    if q.is_empty() {
        return true;
    }
    if let Some(n) = pull_request_reference(query) {
        return n == number;
    }
    [title, head_ref, author]
        .iter()
        .any(|t| t.to_lowercase().contains(&q))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    fn status(branch: Value, is_repo: bool, dirty: u32, ahead: u32, behind: u32) -> String {
        json!({"is_repo": is_repo, "branch": branch, "dirty_files": dirty, "ahead": ahead,
            "behind": behind, "push_hooks": null})
        .to_string()
    }
    fn input(dirty: u32, ahead: u32, behind: u32, remote: bool) -> RepoInput {
        RepoInput {
            status_json: Some(status(json!("feature"), true, dirty, ahead, behind)),
            refs_json: Some(json!([{"name": "x", "is_remote": remote}]).to_string()),
            thread_open: true,
            thread_branch: Some("feature".into()),
            ..Default::default()
        }
    }
    fn on(branch: Value, is_repo: bool) -> RepoInput {
        RepoInput {
            status_json: Some(status(branch, is_repo, 1, 1, 0)),
            ..input(1, 1, 0, true)
        }
    }

    #[test]
    fn the_main_button_is_the_first_that_applies() {
        let of = |i: RepoInput| {
            let p = repo_control(i).primary;
            (p.action, p.reason.is_some())
        };
        for (dirty, ahead, behind, remote, expected) in [
            (1, 0, 0, false, (RepoAction::Commit, false)),
            (0, 3, 3, false, (RepoAction::Publish, false)),
            (1, 2, 1, true, (RepoAction::SyncRef, true)),
            (1, 0, 3, true, (RepoAction::CommitPush, false)),
            (0, 0, 3, true, (RepoAction::Pull, false)),
            (0, 2, 0, true, (RepoAction::Push, false)),
            (0, 0, 0, true, (RepoAction::Commit, true)),
        ] {
            assert_eq!(of(input(dirty, ahead, behind, remote)), expected);
        }
        assert_eq!(of(on(json!(null), false)).0, RepoAction::Init);
        // Before the first answer: a clean repository without a remote.
        assert_eq!(of(RepoInput::default()).0, RepoAction::Publish);
    }

    #[test]
    fn the_menu_says_why_not() {
        let reason = |i: RepoInput, a: RepoAction| {
            let c = repo_control(i);
            c.menu.into_iter().find(|r| r.action == a).unwrap().reason
        };
        use RepoAction::*;
        let clean = "Worktree is clean. Make changes before committing.";
        for (i, a, why) in [
            (input(0, 0, 0, true), Commit, Some(clean)),
            (input(0, 0, 0, true), CommitPushPr, Some(clean)),
            (
                input(1, 0, 1, true),
                Push,
                Some("Branch is behind upstream. Pull/rebase before pushing."),
            ),
            (
                input(1, 0, 0, true),
                Push,
                Some("No local commits to push."),
            ),
            (input(1, 1, 0, true), Push, None),
            (input(1, 1, 0, true), Pull, Some(UP_TO_DATE)),
            (on(json!(""), true), Push, Some(DETACHED)),
            (on(json!(""), true), CreatePr, Some(DETACHED)),
            (
                on(json!("trunk"), true),
                CreatePr,
                Some("trunk is the default branch. Create a feature ref to open a pull request."),
            ),
            (
                RepoInput {
                    thread_open: false,
                    ..input(0, 0, 0, true)
                },
                LinkPr,
                Some("Open a thread first."),
            ),
        ] {
            assert_eq!(reason(i, a).as_deref(), why);
        }
        let actions =
            |i| -> Vec<RepoAction> { repo_control(i).menu.into_iter().map(|r| r.action).collect() };
        assert_eq!(actions(input(0, 0, 0, false)), [Commit, Publish]);
        assert_eq!(actions(on(json!(null), false)), [Init]);
    }

    #[test]
    fn notes_and_the_question_of_a_checkout() {
        let c = repo_control(on(json!("other"), true));
        assert!(c.other_branch.is_some() && c.detached_note.is_none());
        let c = repo_control(on(json!(""), true));
        assert!(c.other_branch.is_none() && c.detached_note.is_some());
        let c = repo_control(RepoInput {
            worktree_path: Some("/w/tree-7".into()),
            thread_branch: None,
            threads_in_checkout: 1,
            ..input(0, 0, 0, true)
        });
        assert_eq!(
            c.remove_question,
            "Remove checkout \"tree-7\" and delete its 1 thread?"
        );
        assert_eq!(c.menu.last().unwrap().action, RepoAction::RemoveCheckout);
    }

    #[test]
    fn dialogs_have_their_texts() {
        let t = commit_dialog_texts(RepoAction::CommitPushPr, "main".into());
        assert!(t.pushes && t.creates_pull_request);
        assert_eq!(t.new_branch, "fondation/main-changes");
        assert_eq!(t.guard_continue, "Continue on main");
        let t = commit_dialog_texts(RepoAction::Commit, "main".into());
        assert_eq!(t.guard_message, "main is the default branch.");
        assert!(!t.pushes);
        let title = |m: &str, b: Option<&str>| {
            commit_pull_request_title(m.into(), b.map(Into::into), "work".into())
        };
        assert_eq!(title(" Fix it \nmore", None), "Fix it");
        assert_eq!(title("", Some("n")), "n");
        assert_eq!(title("  ", None), "work");
        assert_eq!(
            branch_pull_request_title("me/fix-login-BUG".into()),
            "Fix Login Bug"
        );
    }

    #[test]
    fn a_repository_is_published_by_name_or_address() {
        let of = |text: &str| {
            let s = |t: &str| t.to_string();
            let r = publish_request(
                s(text),
                s("shop"),
                s("github"),
                s("origin"),
                false,
                s("ssh"),
            );
            match r.action {
                GitAction::Publish {
                    repository, name, ..
                } => (repository, name, r.done),
                other => panic!("{other:?}"),
            }
        };
        assert_eq!(of("").1, "shop");
        assert_eq!(of("").2, "shop is now live on Github");
        assert_eq!(of("other").1, "other");
        let url = "git@h:o/r.git";
        assert_eq!(of(url).0, url);
        assert_eq!(of(url).2, format!("shop is now live on {url}"));
    }

    #[test]
    fn references_and_created_ones() {
        let of = |t: &str| pull_request_reference(t.into());
        for t in [
            "42",
            " #42 ",
            "https://x/o/r/pull/42/files",
            "https://x/g/-/merge_requests/42",
            "https://x/_git/r/pullrequest/42?a",
        ] {
            assert_eq!(of(t), Some(42), "{t}");
        }
        assert_eq!((of("x"), of("/pull/")), (None, None));
        let hit = |q: &str| {
            pull_request_answers(
                q.into(),
                7,
                "Fix Login".into(),
                "feat/a".into(),
                "bob".into(),
            )
        };
        assert!(hit("") && hit("#7") && hit("login") && hit("FEAT") && hit("bo"));
        assert!(!hit("8") && !hit("zzz"));
        let made = |s, b: &str| created_pull_request(s, b.into());
        let url = "u".to_string();
        assert_eq!(
            made(200, r#"{"url":"u"}"#),
            CreatedPullRequest::Created { url }
        );
        for (s, b, m) in [
            (0, "", "The environment did not answer."),
            (500, "", "HTTP 500"),
            (409, "no", "no"),
        ] {
            let message = m.to_string();
            assert_eq!(made(s, b), CreatedPullRequest::Failed { message });
        }
        let body = |base: &str| {
            let s = String::new;
            create_pull_request_plan(s(), None, s(), s(), true, base.into())
                .body
                .unwrap()
        };
        assert!(!body(" ").contains("base") && body("main").contains(r#""base":"main""#));
    }
}
