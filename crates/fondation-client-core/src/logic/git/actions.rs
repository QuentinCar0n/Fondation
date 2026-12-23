//! The git routes of a project, what their answers mean, and the text of a repository row
//! (`FondationAPI.swift`, `+GitScope`, `+GitActions`, `+GitSync`, `+RepositoryStatus`).

use serde::Deserialize;
use serde_json::json;

use crate::logic::failures::action_failure_text;
use crate::logic::plan::{CallPlan, counted, is_ok, refusal};
use crate::logic::swift;

/// The thread whose folder receives the git actions of `project_id`: the open one, when it
/// belongs to that project. Without it a commit of a worktree thread would land on the main
/// checkout.
#[uniffi::export]
pub fn git_scope_thread(
    open_thread_id: Option<String>,
    open_thread_project_id: Option<String>,
    project_id: String,
) -> Option<String> {
    open_thread_id.filter(|_| open_thread_project_id.as_ref() == Some(&project_id))
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum GitAction {
    Status,
    Refs,
    Commits,
    Worktrees,
    ChangedFiles,
    PullRequests,
    Issues,
    Switch {
        name: String,
    },
    CreateBranch {
        name: String,
    },
    Pull,
    /// Everything, with this message.
    Commit {
        message: String,
    },
    /// An empty message is written by the machine.
    CommitSelected {
        files: Vec<String>,
        message: String,
        new_branch: Option<String>,
    },
    Push,
    /// After `GitPushOutcome::NeedsApproval`; push again next.
    ApproveHooks {
        digest: String,
    },
    Init,
    Publish {
        repository: String,
        remote: String,
        provider: String,
        name: String,
        is_public: bool,
        /// "ssh" or "https", empty to keep the repository as typed.
        protocol: String,
    },
    /// Guarded: the machine refuses (409) without the head on screen, or when it moved.
    MergePullRequest {
        number: u64,
        /// "squash" by default.
        method: String,
        expected_head_sha: Option<String>,
    },
}

/// The call of an action. `thread_id`: `git_scope_thread`. Every write is followed by a new read
/// of the status, the refs, the commits and the worktrees, whether it worked or not; each of
/// them replaces the old value only when it could be read.
#[uniffi::export]
pub fn git_plan(project_id: String, thread_id: Option<String>, action: GitAction) -> CallPlan {
    use GitAction::*;
    let route = |what: &str| format!("/api/projects/{project_id}/{what}");
    let post = |what: &str, body| CallPlan::post(route(what), body).seconds(60);
    let scoped = !matches!(action, Init | Issues | MergePullRequest { .. });
    let plan = match action {
        Status => CallPlan::get(route("git/status")),
        Refs => CallPlan::get(route("git/refs")),
        Commits => CallPlan::get(route("git/commits")),
        Worktrees => CallPlan::get(route("git/worktrees")),
        ChangedFiles => CallPlan::get(route("git/changed-files")),
        PullRequests => CallPlan::get(route("prs")),
        Issues => CallPlan::get(route("issues")),
        Switch { name } => post("git/switch", json!({ "name": name })),
        CreateBranch { name } => post("git/branch", json!({ "name": name })),
        Pull => post("git/pull", json!({})),
        Commit { message } => post("git/commit", json!({ "message": message })),
        CommitSelected {
            files,
            message,
            new_branch,
        } => {
            let mut body = json!({ "files": files, "message": message });
            if let Some(branch) = new_branch {
                body["new_branch"] = json!(branch);
            }
            post("git/commit-selected", body)
        }
        Push => post("git/push", json!({})),
        ApproveHooks { digest } => post("git/approve-hooks", json!({ "digest": digest })),
        Init => post("git/init", json!({})),
        Publish {
            repository,
            remote,
            provider,
            name,
            is_public,
            protocol,
        } => post(
            "git/publish",
            json!({ "repository": repository, "remote": remote, "provider": provider,
                "name": name, "public": is_public, "protocol": protocol }),
        ),
        MergePullRequest {
            number,
            method,
            expected_head_sha,
        } => post(
            &format!("prs/{number}/merge"),
            json!({ "method": method,
                "expected_head_sha": expected_head_sha.unwrap_or_default() }),
        ),
    };
    plan.maybe("thread_id", thread_id.filter(|t| scoped && !t.is_empty()))
}

/// Why an action did not work; none when it did. Push and pull have their own functions.
#[uniffi::export]
pub fn git_action_failure(action: GitAction, status: u16, body: String) -> Option<String> {
    use GitAction::*;
    let done = match action {
        MergePullRequest { .. } => is_ok(status),
        _ => status == 200,
    };
    let fallback = match action {
        Init => "Git initialization failed",
        Switch { .. } => "git refused the switch",
        CreateBranch { .. } => "git refused the branch",
        MergePullRequest { .. } => "Couldn't complete the merge action",
        _ => "Action failed",
    };
    (!done).then(|| match action {
        MergePullRequest { .. } => refusal(&body, fallback),
        _ if body.is_empty() => fallback.into(),
        _ => body,
    })
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum GitPushOutcome {
    Pushed,
    /// The repository has hooks nobody approved yet. Show them; the answer is `ApproveHooks`,
    /// then a new push.
    NeedsApproval {
        digest: String,
        hooks: Vec<String>,
        message: String,
    },
    /// Shown under "Push failed". What follows a push (create a pull request) must not go on.
    Failed {
        message: String,
    },
}

#[uniffi::export]
pub fn git_push_outcome(status: u16, body: String) -> GitPushOutcome {
    #[derive(Deserialize)]
    struct Hooks {
        digest: String,
        hooks: Vec<String>,
    }
    if status == 428
        && let Ok(h) = serde_json::from_str::<Hooks>(&body)
    {
        return GitPushOutcome::NeedsApproval {
            digest: h.digest,
            hooks: h.hooks,
            message: "The push waits for your approval of the repository hooks.".into(),
        };
    }
    if is_ok(status) {
        GitPushOutcome::Pushed
    } else {
        GitPushOutcome::Failed {
            message: action_failure_text(status, body),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GitPullOutcome {
    pub ok: bool,
    /// "Updated main from origin/main", or what git said.
    pub text: String,
}

#[uniffi::export]
pub fn git_pull_outcome(status: u16, body: String) -> GitPullOutcome {
    #[derive(Deserialize)]
    struct Summary {
        status: String,
        ref_name: String,
        upstream_ref: Option<String>,
    }
    let summary = (status == 200).then(|| serde_json::from_str::<Summary>(&body));
    let (ok, text) = match summary {
        Some(Ok(s)) if s.status == "pulled" => {
            let from = s.upstream_ref.unwrap_or_else(|| "upstream".into());
            (true, format!("Updated {} from {from}", s.ref_name))
        }
        Some(Ok(s)) => (true, format!("{} is already synchronized.", s.ref_name)),
        _ if status == 0 => (false, "Pull failed: could not reach the server.".into()),
        _ if body.is_empty() => (false, "Pull failed".into()),
        _ => (false, body),
    };
    GitPullOutcome { ok, text }
}

/// Reads the state of one repository listed for a thread.
#[uniffi::export]
pub fn repository_status_plan(thread_id: String, path: String) -> CallPlan {
    CallPlan::get(format!("/api/threads/{thread_id}/repository-status")).query("path", path)
}

/// The line under a repository: "main · 2 files · +10 −3". `status` none: still loading.
#[uniffi::export]
pub fn repository_status_text(status: Option<u16>, body: String) -> String {
    #[derive(Deserialize)]
    struct Row {
        is_repository: bool,
        branch: Option<String>,
        changed_files: i64,
        insertions: i64,
        deletions: i64,
    }
    const UNREADABLE: &str = "Could not read the repository status.";
    let Some(status) = status else {
        return "Checking status".into();
    };
    if status != 200 {
        return refusal(&body, UNREADABLE);
    }
    let Ok(s) = serde_json::from_str::<Row>(&body) else {
        return UNREADABLE.into();
    };
    if !s.is_repository {
        return "Not a Git repository".into();
    }
    let branch = s.branch.unwrap_or_else(|| "Detached HEAD".into());
    if s.changed_files == 0 {
        return format!("{branch} · Clean");
    }
    let files = counted(s.changed_files.max(0) as usize, "file", "files");
    let (added, removed) = (diff_count(s.insertions), diff_count(s.deletions));
    format!("{branch} · {files} · +{added} \u{2212}{removed}")
}

/// Short count of lines: 999, 1.2K, 12K.
#[uniffi::export]
pub fn diff_count(n: i64) -> String {
    if n < 1000 {
        return n.to_string();
    }
    let k = n as f64 / 1000.0;
    if k >= 10.0 {
        format!("{}K", k as i64)
    } else {
        format!("{k:.1}K").replace(".0K", "K")
    }
}

/// Whether a thread is archived, which hides its composer: the live set, else the page on screen.
#[uniffi::export]
pub fn is_thread_archived(
    thread_id: Option<String>,
    archived_thread_ids: Vec<String>,
    page_thread_id: Option<String>,
    page_archived_at_ms: Option<i64>,
) -> bool {
    thread_id.is_some_and(|id| {
        archived_thread_ids.contains(&id)
            || (page_thread_id.as_ref() == Some(&id) && page_archived_at_ms.is_some())
    })
}

/// The red text under the bar when "Unarchive" did not work. `reason`: the one
/// `thread_bulk_result` gives for this thread. On success the thread is loaded again, without its
/// diff.
#[uniffi::export]
pub fn unarchive_failure(done: bool, reason: Option<String>) -> Option<String> {
    (!done).then(|| {
        reason
            .filter(|r| !swift::trim(r).is_empty())
            .unwrap_or_else(|| "The thread could not be unarchived. Try again.".into())
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::request::QueryItem;

    fn plan(thread: Option<&str>, action: GitAction) -> CallPlan {
        git_plan("prj_1".into(), thread.map(Into::into), action)
    }

    #[test]
    fn thread_id_is_added_as_query_item() {
        let p = plan(
            Some("thr_76a49973"),
            GitAction::Commit {
                message: "m".into(),
            },
        );
        assert_eq!(p.path, "/api/projects/prj_1/git/commit");
        assert_eq!(
            p.query,
            [QueryItem {
                name: "thread_id".into(),
                value: "thr_76a49973".into()
            }]
        );
        assert_eq!(p.body.as_deref(), Some(r#"{"message":"m"}"#));
    }

    #[test]
    fn no_thread_keeps_the_project_route() {
        assert!(plan(None, GitAction::Status).query.is_empty());
        assert!(plan(Some(""), GitAction::PullRequests).query.is_empty());
        // These routes have no thread scope.
        assert!(plan(Some("t"), GitAction::Init).query.is_empty());
        assert!(plan(Some("t"), GitAction::Issues).query.is_empty());
        let scope =
            |project: &str| git_scope_thread(Some("t".into()), Some(project.into()), "p".into());
        assert_eq!(scope("p").as_deref(), Some("t"));
        assert_eq!(scope("q"), None);
    }

    #[test]
    fn a_merge_carries_the_head_on_screen() {
        let merge = |head: Option<&str>| {
            plan(
                None,
                GitAction::MergePullRequest {
                    number: 4,
                    method: "squash".into(),
                    expected_head_sha: head.map(Into::into),
                },
            )
        };
        assert_eq!(merge(None).path, "/api/projects/prj_1/prs/4/merge");
        assert_eq!(
            merge(None).body.as_deref(),
            Some(r#"{"expected_head_sha":"","method":"squash"}"#)
        );
        assert!(merge(Some("abc")).body.unwrap().contains(r#""abc""#));
    }

    #[test]
    fn refusals_have_a_text() {
        let fail = |a: GitAction, status, body: &str| git_action_failure(a, status, body.into());
        assert_eq!(fail(GitAction::Init, 200, ""), None);
        assert_eq!(
            fail(GitAction::Init, 500, "no git").as_deref(),
            Some("no git")
        );
        assert_eq!(
            fail(GitAction::Init, 500, "").as_deref(),
            Some("Git initialization failed")
        );
        let switch = GitAction::Switch { name: "x".into() };
        assert_eq!(
            fail(switch, 409, "").as_deref(),
            Some("git refused the switch")
        );
        let merge = || GitAction::MergePullRequest {
            number: 1,
            method: "squash".into(),
            expected_head_sha: None,
        };
        let moved = "The pull request changed. Refresh before merging.";
        assert_eq!(
            fail(merge(), 409, &format!("{moved}\n")).as_deref(),
            Some(moved)
        );
        assert_eq!(
            fail(merge(), 500, " ").as_deref(),
            Some("Couldn't complete the merge action")
        );
        assert_eq!(fail(merge(), 204, ""), None);
    }

    #[test]
    fn a_push_may_wait_for_the_hooks() {
        let push = |status, body: &str| git_push_outcome(status, body.into());
        assert_eq!(push(200, "{}"), GitPushOutcome::Pushed);
        let waits = push(428, r#"{"digest":"d","hooks":["pre-push"]}"#);
        assert!(matches!(waits, GitPushOutcome::NeedsApproval { digest, .. } if digest == "d"));
        assert_eq!(
            push(428, "locked"),
            GitPushOutcome::Failed {
                message: "locked".into()
            }
        );
        assert!(matches!(push(0, ""), GitPushOutcome::Failed { .. }));
    }

    #[test]
    fn pull_summary_texts_are_stable() {
        let text = |body: &str| git_pull_outcome(200, body.into()).text;
        assert_eq!(
            text(r#"{"status":"pulled","ref_name":"main","upstream_ref":"origin/main"}"#),
            "Updated main from origin/main"
        );
        assert_eq!(
            text(r#"{"status":"pulled","ref_name":"main","upstream_ref":null}"#),
            "Updated main from upstream"
        );
        assert_eq!(
            text(r#"{"status":"up_to_date","ref_name":"main","upstream_ref":null}"#),
            "main is already synchronized."
        );
        let failed = git_pull_outcome(0, String::new());
        assert_eq!(
            (failed.ok, failed.text.as_str()),
            (false, "Pull failed: could not reach the server.")
        );
        assert_eq!(git_pull_outcome(409, "diverged".into()).text, "diverged");
    }

    #[test]
    fn repository_rows_say_their_state() {
        let row = |repo: bool, branch: &str, files, add, del| {
            let body = json!({"is_repository": repo, "changed_files": files, "insertions": add,
                "deletions": del, "branch": Some(branch).filter(|b| !b.is_empty())});
            repository_status_text(Some(200), body.to_string())
        };
        assert_eq!(
            repository_status_text(None, String::new()),
            "Checking status"
        );
        assert_eq!(row(false, "", 0, 0, 0), "Not a Git repository");
        assert_eq!(row(true, "", 0, 0, 0), "Detached HEAD · Clean");
        assert_eq!(row(true, "main", 1, 10, 3), "main · 1 file · +10 −3");
        assert_eq!(
            row(true, "main", 2, 1200, 12345),
            "main · 2 files · +1.2K −12K"
        );
        assert_eq!(repository_status_text(Some(404), " gone\n".into()), "gone");
        assert_eq!(
            repository_status_text(Some(500), String::new()),
            "Could not read the repository status."
        );
        let counts = [(999, "999"), (1000, "1K"), (1200, "1.2K"), (9999, "10K")];
        for (n, text) in counts {
            assert_eq!(diff_count(n), text);
        }
    }

    #[test]
    fn archived_threads_lock_everywhere() {
        let is = |id: Option<&str>, live: &[&str], page: Option<&str>, at| {
            let live = live.iter().map(|s| s.to_string()).collect();
            is_thread_archived(id.map(Into::into), live, page.map(Into::into), at)
        };
        assert!(!is(None, &["a"], None, None));
        assert!(is(Some("a"), &["a"], None, None));
        assert!(is(Some("a"), &[], Some("a"), Some(1)));
        assert!(!is(Some("a"), &[], Some("b"), Some(1)));
        assert!(!is(Some("a"), &[], Some("a"), None));
        assert_eq!(unarchive_failure(true, None), None);
        assert_eq!(
            unarchive_failure(false, Some("busy".into())).as_deref(),
            Some("busy")
        );
        assert_eq!(
            unarchive_failure(false, None).as_deref(),
            Some("The thread could not be unarchived. Try again.")
        );
    }
}
