//! The page of a pull request (`PullRequestDetailPage.swift`): state, checks, reviewers,
//! mergeability, comments and timeline.

use std::collections::BTreeSet;

use serde::Deserialize;

use crate::logic::error::LogicError;
use crate::logic::git::{
    ForgeCheckRun, ForgeComment, ForgeFileStat, ForgePullRequest, ForgeReviewer, ForgeRights,
    ForgeTimelineEntry, PullStatus, forge_pull_request,
};
use crate::logic::plan::{counted, read};
use crate::logic::swift::is_number;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DeskCheckLook {
    /// Green.
    Passed,
    /// Neutral or skipped: the same mark, muted.
    Quiet,
    /// Red.
    Failed,
    /// A yellow clock.
    Waiting,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeskCheck {
    pub name: String,
    pub look: DeskCheckLook,
    /// "Details".
    pub url: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DeskReviewLook {
    Approved,
    ChangesRequested,
    Requested,
    Other,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeskReviewer {
    pub login: String,
    pub label: String,
    pub look: DeskReviewLook,
    /// "Take back the review request".
    pub can_take_back: bool,
}

/// The files with the most changed lines, behind "+12 -3".
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeskBreakdown {
    /// "14 files changed".
    pub title: String,
    pub files: Vec<ForgeFileStat>,
    /// "2 more".
    pub more: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeskPull {
    pub pull: ForgePullRequest,
    pub is_open: bool,
    pub rights: ForgeRights,
    /// Merged also when the host says closed with a merge date.
    pub status: PullStatus,
    pub checks: Vec<DeskCheck>,
    /// "2 failing", "1 pending", "All passed"; none without checks.
    pub checks_summary: Option<String>,
    pub checks_failing: bool,
    pub reviewers: Vec<DeskReviewer>,
    pub mergeability: String,
    /// "Resolve conflicts" shows.
    pub conflicts: bool,
    /// Label of the automatic merge, when it is armed.
    pub auto_merge: Option<String>,
    /// Workflow runs that wait for an approval.
    pub approval_runs: Vec<u64>,
    /// `owner/name`, else "the repository".
    pub repository: String,
    /// The address of the repository.
    pub repository_url: String,
    pub breakdown: DeskBreakdown,
}

fn check_look(c: &ForgeCheckRun) -> DeskCheckLook {
    let state = c.conclusion.as_ref().unwrap_or(&c.status).to_uppercase();
    match state.as_str() {
        "SUCCESS" => DeskCheckLook::Passed,
        "NEUTRAL" | "SKIPPED" => DeskCheckLook::Quiet,
        "FAILURE" | "ERROR" | "TIMED_OUT" | "CANCELLED" | "ACTION_REQUIRED" => {
            DeskCheckLook::Failed
        }
        _ => DeskCheckLook::Waiting,
    }
}

fn checks_summary(checks: &[ForgeCheckRun]) -> Option<String> {
    let pending = |c: &&ForgeCheckRun| {
        let s = c.status.to_uppercase();
        c.conclusion.is_none() && s != "COMPLETED" && s != "SUCCESS"
    };
    let failed = |c: &&ForgeCheckRun| check_look(c) == DeskCheckLook::Failed;
    let (failing, waiting) = (
        checks.iter().filter(failed).count(),
        checks.iter().filter(pending).count(),
    );
    match (failing, waiting) {
        _ if checks.is_empty() => None,
        (0, 0) => Some("All passed".into()),
        (0, n) => Some(format!("{n} pending")),
        (n, _) => Some(format!("{n} failing")),
    }
}

fn reviewer(r: &ForgeReviewer, can_write: bool) -> DeskReviewer {
    let (label, look) = match r.state.as_str() {
        "APPROVED" => ("Approved", DeskReviewLook::Approved),
        "CHANGES_REQUESTED" => ("Changes requested", DeskReviewLook::ChangesRequested),
        "PENDING" => ("Requested", DeskReviewLook::Requested),
        "DISMISSED" => ("Review dismissed", DeskReviewLook::Other),
        _ => ("Commented", DeskReviewLook::Other),
    };
    DeskReviewer {
        login: r.login.clone(),
        label: label.into(),
        look,
        can_take_back: can_write && look == DeskReviewLook::Requested,
    }
}

fn mergeability(p: &ForgePullRequest, is_open: bool) -> String {
    match p.mergeable.to_uppercase().as_str() {
        _ if p.merged_at.is_some() => "Merged.".into(),
        _ if !is_open => "Closed.".into(),
        "CONFLICTING" => format!("Merge conflicts with {}", p.base_ref),
        "MERGEABLE" if p.merge_state_status.to_uppercase() == "BLOCKED" => {
            "Merging is blocked (reviews or checks).".into()
        }
        "MERGEABLE" => "No conflicts with the base branch.".into(),
        _ => "Mergeability is still being computed.".into(),
    }
}

fn auto_merge_label(method: &str) -> &'static str {
    match method.to_uppercase().as_str() {
        "SQUASH" => "Auto-merge (squash and merge)",
        "REBASE" => "Auto-merge (rebase and merge)",
        "MERGE" => "Auto-merge (merge)",
        _ => "Auto-merge",
    }
}

fn approval_runs(checks: &[ForgeCheckRun]) -> Vec<u64> {
    let run = |c: &ForgeCheckRun| -> Option<u64> {
        let state = c.conclusion.as_ref().unwrap_or(&c.status);
        if state.to_uppercase() != "ACTION_REQUIRED" {
            return None;
        }
        let (_, rest) = c.details_url.as_deref()?.split_once("/actions/runs/")?;
        let end = rest.find(|c| !is_number(c)).unwrap_or(rest.len());
        rest[..end].parse().ok()
    };
    let runs: BTreeSet<u64> = checks.iter().filter_map(run).collect();
    runs.into_iter().collect()
}

/// `https://github.com/owner/name/pull/7` gives `owner/name`.
fn repository(url: &str) -> String {
    let path = url.split_once("://").map_or("", |(_, rest)| rest);
    let parts: Vec<&str> = path.split('/').skip(1).filter(|p| !p.is_empty()).collect();
    match parts[..] {
        [owner, name, ..] => format!("{owner}/{name}"),
        _ => "the repository".into(),
    }
}

fn breakdown(p: &ForgePullRequest) -> DeskBreakdown {
    const SHOWN: usize = 12;
    let mut files = p.files.clone();
    files.sort_by_key(|f| std::cmp::Reverse(u64::from(f.additions) + u64::from(f.deletions)));
    let more = files.len().saturating_sub(SHOWN);
    files.truncate(SHOWN);
    DeskBreakdown {
        title: format!(
            "{} changed",
            counted(p.changed_files as usize, "file", "files")
        ),
        files,
        more: (more > 0).then(|| format!("{more} more")),
    }
}

/// `GET /api/activity/projects/<id>/prs/<n>` as the page shows it.
#[uniffi::export]
pub fn desk_pull(json: String) -> Result<DeskPull, LogicError> {
    let d = forge_pull_request(json)?;
    let p = d.pull_request;
    let state = p.state.to_uppercase();
    let checks: Vec<DeskCheck> = p
        .checks
        .iter()
        .map(|c| DeskCheck {
            name: c.name.clone(),
            look: check_look(c),
            url: c.details_url.clone().filter(|u| !u.is_empty()),
        })
        .collect();
    // Unknown rights: let the person try.
    let can_write = d.is_open && d.rights.write != Some(false);
    Ok(DeskPull {
        status: if state == "MERGED" || p.merged_at.is_some() {
            PullStatus::Merged
        } else if state == "CLOSED" {
            PullStatus::Closed
        } else if p.is_draft {
            PullStatus::Draft
        } else {
            PullStatus::Open
        },
        checks_summary: checks_summary(&p.checks),
        checks_failing: checks.iter().any(|c| c.look == DeskCheckLook::Failed),
        checks,
        reviewers: p.reviewers.iter().map(|r| reviewer(r, can_write)).collect(),
        mergeability: mergeability(&p, d.is_open),
        conflicts: p.mergeable.to_uppercase() == "CONFLICTING",
        auto_merge: p
            .auto_merge_method
            .as_deref()
            .map(|m| auto_merge_label(m).into()),
        approval_runs: approval_runs(&p.checks),
        repository: repository(&p.url),
        repository_url: p.url.split("/pull/").next().unwrap_or("").into(),
        breakdown: breakdown(&p),
        is_open: d.is_open,
        rights: d.rights,
        pull: p,
    })
}

#[derive(Deserialize)]
struct MetaItem {
    url: String,
    comment_id: Option<u64>,
    author: String,
    created_at: String,
    minimized: bool,
}

/// `MobileForgeCall::CommentMeta`: ids, the account of the machine, what is hidden.
#[derive(Default, Deserialize)]
struct Meta {
    viewer: Option<String>,
    comments: Vec<MetaItem>,
}

impl Meta {
    fn new(json: Option<String>) -> Self {
        json.and_then(|j| read(&j).ok()).unwrap_or_default()
    }
    fn of(&self, author: &str, at: &str, url: &str) -> Option<&MetaItem> {
        self.comments.iter().find(|m| {
            (!m.url.is_empty() && m.url == url) || (m.author == author && m.created_at == at)
        })
    }
    fn is_mine(&self, item: Option<&MetaItem>) -> bool {
        item.is_some_and(|m| m.comment_id.is_some() && self.viewer.as_ref() == Some(&m.author))
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeskComment {
    pub author: String,
    pub body: String,
    pub created_at: String,
    pub url: Option<String>,
    /// To react to it or change it; none when the host gives no id.
    pub comment_id: Option<u64>,
    pub can_edit: bool,
}

/// Bots by the end of their name, and four that are named.
#[uniffi::export]
pub fn is_forge_bot(login: String) -> bool {
    let l = login.to_lowercase();
    l.ends_with("[bot]")
        || l.ends_with("-bot")
        || matches!(
            l.as_str(),
            "dependabot" | "github-actions" | "renovate" | "codecov"
        )
}

/// The comments the filter keeps. `meta_json`: `MobileForgeCall::CommentMeta`, none when it
/// failed. `resolved`: those hidden on the host show too.
#[uniffi::export]
pub fn desk_comments(
    comments: Vec<ForgeComment>,
    meta_json: Option<String>,
    bots: bool,
    resolved: bool,
    newest_first: bool,
) -> Vec<DeskComment> {
    let meta = Meta::new(meta_json);
    let mut rows: Vec<DeskComment> = comments
        .into_iter()
        .filter(|c| bots || !is_forge_bot(c.author.clone()))
        .filter_map(|c| {
            let item = meta.of(&c.author, &c.created_at, c.url.as_deref().unwrap_or(""));
            let shown = resolved || !item.is_some_and(|m| m.minimized);
            shown.then(|| DeskComment {
                comment_id: item.and_then(|m| m.comment_id),
                can_edit: meta.is_mine(item),
                author: c.author,
                body: c.body,
                created_at: c.created_at,
                url: c.url,
            })
        })
        .collect();
    rows.sort_by(|a, b| a.created_at.cmp(&b.created_at));
    if newest_first {
        rows.sort_by(|a, b| b.created_at.cmp(&a.created_at));
    }
    rows
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DeskTimelineLook {
    Commit,
    Comment,
    Review,
    Approved,
    ChangesRequested,
    Merged,
    Closed,
    Opened,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeskTimelineRow {
    pub look: DeskTimelineLook,
    pub author: String,
    /// "committed", "approved these changes".
    pub verb: String,
    pub at: String,
    pub text: String,
    /// Of a commit: the scope of the diff.
    pub sha: Option<String>,
    pub url: Option<String>,
    pub comment_id: Option<u64>,
    pub can_edit: bool,
}

#[uniffi::export]
pub fn desk_timeline(
    entries: Vec<ForgeTimelineEntry>,
    meta_json: Option<String>,
    newest_first: bool,
) -> Vec<DeskTimelineRow> {
    use DeskTimelineLook::*;
    let meta = Meta::new(meta_json);
    let mut rows: Vec<DeskTimelineRow> = entries
        .into_iter()
        .map(|e| {
            let (look, verb) = match (e.kind.as_str(), e.detail.as_deref()) {
                ("commit", _) => (Commit, "committed"),
                ("comment", _) => (Comment, "commented"),
                ("review", Some("APPROVED")) => (Approved, "approved these changes"),
                ("review", Some("CHANGES_REQUESTED")) => (ChangesRequested, "requested changes"),
                ("review", _) => (Review, "reviewed"),
                ("merged", _) => (Merged, "merged this pull request"),
                ("closed", _) => (Closed, "closed this pull request"),
                _ => (Opened, "opened this pull request"),
            };
            let item = (look == Comment)
                .then(|| meta.of(&e.author, &e.at, ""))
                .flatten();
            DeskTimelineRow {
                sha: e.detail.filter(|_| look == Commit),
                url: item.map(|m| m.url.clone()).filter(|u| !u.is_empty()),
                comment_id: item.and_then(|m| m.comment_id),
                can_edit: meta.is_mine(item),
                look,
                verb: verb.into(),
                author: e.author,
                at: e.at,
                text: e.text,
            }
        })
        .collect();
    if newest_first {
        rows.reverse();
    }
    rows
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    fn detail(extra: Value) -> DeskPull {
        let mut v = json!({"number": 7, "title": "T", "state": "OPEN", "body": "b", "author": "a",
            "head_ref": "h", "base_ref": "main", "url": "https://github.com/o/r/pull/7",
            "is_draft": false, "additions": 1, "deletions": 2, "changed_files": 1,
            "created_at": "c", "updated_at": "u", "mergeable": "MERGEABLE",
            "merge_state_status": "CLEAN", "labels": [], "reviewers": [], "checks": [],
            "comments": [], "files": [], "timeline": [], "checkout_command": "gh pr checkout 7"});
        v.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        desk_pull(v.to_string()).unwrap()
    }
    fn check(status: &str, conclusion: Value) -> Value {
        json!({"name": "ci", "status": status, "conclusion": conclusion,
            "details_url": "https://x/actions/runs/42/job/1"})
    }

    #[test]
    fn checks_sum_up() {
        let of = |all: Vec<Value>| detail(json!({ "checks": all }));
        assert_eq!(of(vec![]).checks_summary, None);
        let ok = || check("COMPLETED", json!("SUCCESS"));
        let quiet = check("COMPLETED", json!("SKIPPED"));
        let p = of(vec![ok(), quiet]);
        assert_eq!(p.checks_summary.as_deref(), Some("All passed"));
        assert_eq!(p.checks[1].look, DeskCheckLook::Quiet);
        let p = of(vec![ok(), check("IN_PROGRESS", json!(null))]);
        assert_eq!(p.checks_summary.as_deref(), Some("1 pending"));
        assert!(!p.checks_failing);
        let p = of(vec![
            check("COMPLETED", json!("failure")),
            check("QUEUED", json!(null)),
            check("COMPLETED", json!("ACTION_REQUIRED")),
        ]);
        assert_eq!(p.checks_summary.as_deref(), Some("2 failing"));
        assert_eq!((p.checks_failing, p.approval_runs), (true, vec![42]));
    }

    #[test]
    fn the_state_and_the_merge() {
        let of = |extra| {
            let p = detail(extra);
            (p.status, p.mergeability)
        };
        assert_eq!(of(json!({"state": "CLOSED", "merged_at": "x"})).0, {
            PullStatus::Merged
        });
        assert_eq!(of(json!({"state": "CLOSED"})).1, "Closed.");
        assert_eq!(of(json!({"is_draft": true})).0, PullStatus::Draft);
        assert_eq!(of(json!({})).1, "No conflicts with the base branch.");
        assert_eq!(
            of(json!({"merge_state_status": "BLOCKED"})).1,
            "Merging is blocked (reviews or checks)."
        );
        assert_eq!(
            of(json!({"mergeable": "CONFLICTING"})).1,
            "Merge conflicts with main"
        );
        assert_eq!(
            of(json!({"mergeable": "UNKNOWN"})).1,
            "Mergeability is still being computed."
        );
        let p = detail(json!({"auto_merge_method": "squash"}));
        assert_eq!(
            p.auto_merge.as_deref(),
            Some("Auto-merge (squash and merge)")
        );
        assert_eq!(
            (p.repository.as_str(), p.repository_url.as_str()),
            ("o/r", "https://github.com/o/r")
        );
        assert_eq!(detail(json!({"url": ""})).repository, "the repository");
    }

    #[test]
    fn reviewers_and_files() {
        let people = json!([{"login": "a", "state": "APPROVED"}, {"login": "p", "state": "PENDING"},
            {"login": "x", "state": "DISMISSED"}]);
        let p = detail(json!({"reviewers": people, "viewer_permission": "WRITE"}));
        let labels: Vec<&str> = p.reviewers.iter().map(|r| r.label.as_str()).collect();
        assert_eq!(labels, ["Approved", "Requested", "Review dismissed"]);
        assert!(p.reviewers[1].can_take_back && !p.reviewers[0].can_take_back);
        let p = detail(json!({"reviewers": people, "viewer_permission": "READ"}));
        assert!(!p.reviewers[1].can_take_back);
        let files: Vec<Value> = (0..14)
            .map(|i| json!({"path": format!("f{i}"), "additions": i, "deletions": 0}))
            .collect();
        let b = detail(json!({"files": files, "changed_files": 14})).breakdown;
        assert_eq!((b.title.as_str(), b.files.len()), ("14 files changed", 12));
        assert_eq!(b.files[0].path, "f13");
        assert_eq!(b.more.as_deref(), Some("2 more"));
        assert_eq!(detail(json!({})).breakdown.title, "1 file changed");
    }

    #[test]
    fn comments_follow_the_filter() {
        let c = |author: &str, at: &str, url: Option<&str>| ForgeComment {
            author: author.into(),
            body: "b".into(),
            created_at: at.into(),
            url: url.map(Into::into),
            is_internal: false,
        };
        let all = vec![
            c("me", "2", Some("u2")),
            c("dependabot", "1", None),
            c("bob", "3", None),
        ];
        let meta = json!({"viewer": "me", "comments": [
            {"url": "u2", "comment_id": 5, "author": "me", "created_at": "x", "minimized": false},
            {"url": "", "comment_id": 6, "author": "bob", "created_at": "3", "minimized": true}]})
        .to_string();
        let of = |bots, resolved, newest| -> Vec<String> {
            desk_comments(all.clone(), Some(meta.clone()), bots, resolved, newest)
                .into_iter()
                .map(|c| c.author)
                .collect()
        };
        assert_eq!(of(true, false, false), ["dependabot", "me"]);
        assert_eq!(of(false, true, true), ["bob", "me"]);
        let rows = desk_comments(all.clone(), Some(meta), true, true, false);
        assert_eq!((rows[1].comment_id, rows[1].can_edit), (Some(5), true));
        assert_eq!((rows[2].comment_id, rows[2].can_edit), (Some(6), false));
        assert_eq!(desk_comments(all, None, true, false, false).len(), 3);
        for (login, bot) in [("x[bot]", true), ("my-bot", true), ("robot", false)] {
            assert_eq!(is_forge_bot(login.into()), bot, "{login}");
        }
    }

    #[test]
    fn the_timeline_has_its_verbs() {
        let e = |kind: &str, detail: Option<&str>| ForgeTimelineEntry {
            kind: kind.into(),
            author: "me".into(),
            at: "1".into(),
            text: String::new(),
            detail: detail.map(Into::into),
        };
        let meta = json!({"viewer": "me", "comments": [
            {"url": "u", "comment_id": 5, "author": "me", "created_at": "1", "minimized": false}]});
        let rows = desk_timeline(
            vec![
                e("opened", None),
                e("commit", Some("abc")),
                e("comment", None),
                e("review", Some("APPROVED")),
                e("review", None),
            ],
            Some(meta.to_string()),
            true,
        );
        let verbs: Vec<&str> = rows.iter().map(|r| r.verb.as_str()).collect();
        assert_eq!(
            verbs,
            [
                "reviewed",
                "approved these changes",
                "commented",
                "committed",
                "opened this pull request"
            ]
        );
        assert_eq!(rows[3].sha.as_deref(), Some("abc"));
        assert!(rows[2].can_edit && rows[2].url.is_some() && !rows[0].can_edit);
        assert_eq!(rows[1].sha, None);
    }
}
