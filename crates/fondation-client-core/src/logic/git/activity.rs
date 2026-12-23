//! Pull requests and issues of every project in one list (`FondationAPI+Activity.swift`). A
//! project that could not be read is an error beside the others.

use fondation_protocol::{IssueSummary, PullRequestSummary};
use serde::Deserialize;
use serde::de::DeserializeOwned;

use super::pull_requests::{ForgeTint, pull_request_icon};
use crate::logic::error::LogicError;
use crate::logic::plan::{CallPlan, read};

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ActivityError {
    pub project_id: String,
    pub project_name: String,
    pub message: String,
}

/// What is said about a list as a whole.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ActivityInfo {
    pub errors: Vec<ActivityError>,
    pub projects_scanned: i64,
    pub gh_available: bool,
    pub viewer: Option<String>,
    pub tracker_readable: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ActivityPullRequest {
    /// `<project>#<number>`.
    pub key: String,
    pub project_id: String,
    pub project_name: String,
    pub number: u64,
    pub title: String,
    pub state: String,
    pub author: String,
    pub head_ref: String,
    pub base_ref: String,
    pub url: String,
    pub is_draft: bool,
    pub review_decision: Option<String>,
    pub additions: u32,
    pub deletions: u32,
    pub updated_at: String,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    pub tint: ForgeTint,
    pub labels: Vec<String>,
    /// Empty when the host says nothing.
    pub checks: String,
    pub review_requests: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ActivityIssue {
    /// `<project>#<number>`.
    pub key: String,
    pub project_id: String,
    pub project_name: String,
    pub number: u64,
    pub title: String,
    pub state: String,
    pub author: String,
    pub labels: Vec<String>,
    pub url: String,
    pub updated_at: String,
    pub assignees: Vec<String>,
    pub mentions_viewer: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ActivityPullRequests {
    pub items: Vec<ActivityPullRequest>,
    pub info: ActivityInfo,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ActivityIssues {
    pub items: Vec<ActivityIssue>,
    pub info: ActivityInfo,
}

#[derive(Deserialize)]
struct List<T> {
    items: Vec<T>,
    errors: Vec<ActivityError>,
    projects_scanned: i64,
    gh_available: bool,
    viewer: Option<String>,
    tracker_readable: Option<bool>,
}

fn list<T: DeserializeOwned>(json: &str) -> Result<(Vec<T>, ActivityInfo), LogicError> {
    let l: List<T> = read(json)?;
    let info = ActivityInfo {
        errors: l.errors,
        projects_scanned: l.projects_scanned,
        gh_available: l.gh_available,
        viewer: l.viewer,
        tracker_readable: l.tracker_readable,
    };
    Ok((l.items, info))
}

/// The answer of `ActivityListKind::PullRequests`.
#[uniffi::export]
pub fn activity_pull_requests(json: String) -> Result<ActivityPullRequests, LogicError> {
    #[derive(Deserialize)]
    struct Item {
        project_id: String,
        project_name: String,
        #[serde(flatten)]
        pr: PullRequestSummary,
        #[serde(default, deserialize_with = "super::forge::lenient")]
        labels: Vec<String>,
        #[serde(default, deserialize_with = "super::forge::lenient")]
        checks: String,
        #[serde(default, deserialize_with = "super::forge::lenient")]
        review_requests: Vec<String>,
    }
    let (items, info) = list::<Item>(&json)?;
    let row = |i: Item| {
        let (symbol, tint) = pull_request_icon(&i.pr.state, i.pr.is_draft);
        ActivityPullRequest {
            key: format!("{}#{}", i.project_id, i.pr.number),
            project_id: i.project_id,
            project_name: i.project_name,
            symbol: symbol.into(),
            tint,
            number: i.pr.number,
            title: i.pr.title,
            state: i.pr.state,
            author: i.pr.author,
            head_ref: i.pr.head_ref,
            base_ref: i.pr.base_ref,
            url: i.pr.url,
            is_draft: i.pr.is_draft,
            review_decision: i.pr.review_decision,
            additions: i.pr.additions,
            deletions: i.pr.deletions,
            updated_at: i.pr.updated_at,
            labels: i.labels,
            checks: i.checks,
            review_requests: i.review_requests,
        }
    };
    Ok(ActivityPullRequests {
        items: items.into_iter().map(row).collect(),
        info,
    })
}

/// The answer of `ActivityListKind::Issues`.
#[uniffi::export]
pub fn activity_issues(json: String) -> Result<ActivityIssues, LogicError> {
    #[derive(Deserialize)]
    struct Item {
        project_id: String,
        project_name: String,
        #[serde(flatten)]
        issue: IssueSummary,
        #[serde(default, deserialize_with = "super::forge::lenient")]
        assignees: Vec<String>,
        #[serde(default, deserialize_with = "super::forge::lenient")]
        mentions_viewer: bool,
    }
    let (items, info) = list::<Item>(&json)?;
    let row = |i: Item| ActivityIssue {
        key: format!("{}#{}", i.project_id, i.issue.number),
        project_id: i.project_id,
        project_name: i.project_name,
        number: i.issue.number,
        title: i.issue.title,
        state: i.issue.state,
        author: i.issue.author,
        labels: i.issue.labels,
        url: i.issue.url,
        updated_at: i.issue.updated_at,
        assignees: i.assignees,
        mentions_viewer: i.mentions_viewer,
    };
    Ok(ActivityIssues {
        items: items.into_iter().map(row).collect(),
        info,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ActivityListKind {
    PullRequests,
    Issues,
}

/// `state`: open, closed, merged (pull requests), all. The body of the answer is kept on the
/// device for the next first drawing when `keeps_activity_list` says so.
#[uniffi::export]
pub fn activity_list_plan(kind: ActivityListKind, state: String, limit: u32) -> CallPlan {
    CallPlan::get(match kind {
        ActivityListKind::PullRequests => "/api/activity/pull-requests",
        ActivityListKind::Issues => "/api/activity/issues",
    })
    .query("state", state)
    .query("limit", limit.to_string())
    .seconds(90)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn lists_read_what_an_older_machine_leaves_out() {
        let list = |item: serde_json::Value| {
            json!({"items": [item], "errors": [{"project_id": "q", "project_name": "Q", "message": "no"}],
                "projects_scanned": 2, "gh_available": true})
            .to_string()
        };
        let mut pr = json!({"project_id": "p", "project_name": "P", "number": 4, "title": "t",
            "state": "MERGED", "author": "a", "head_ref": "h", "base_ref": "b", "url": "u",
            "is_draft": false, "review_decision": null, "additions": 1, "deletions": 2,
            "updated_at": "d", "labels": null, "checks": 5});
        let l = activity_pull_requests(list(pr.clone())).unwrap();
        let row = &l.items[0];
        assert_eq!(
            (row.key.as_str(), row.symbol.as_str()),
            ("p#4", "arrow.triangle.merge")
        );
        assert!(row.labels.is_empty() && row.checks.is_empty() && row.review_requests.is_empty());
        assert_eq!((l.info.errors.len(), l.info.projects_scanned), (1, 2));
        pr["labels"] = json!(["bug"]);
        pr["checks"] = json!("passing");
        let l = activity_pull_requests(list(pr)).unwrap();
        assert_eq!(
            (l.items[0].labels.len(), l.items[0].checks.as_str()),
            (1, "passing")
        );
        let issue = json!({"project_id": "p", "project_name": "P", "number": 9, "title": "t",
            "state": "OPEN", "author": "a", "labels": ["x"], "url": "u", "updated_at": "d",
            "mentions_viewer": true});
        let l = activity_issues(list(issue)).unwrap();
        assert!(l.items[0].mentions_viewer && l.items[0].labels == ["x"]);
        let plan = activity_list_plan(ActivityListKind::Issues, "open".into(), 30);
        assert_eq!(
            (plan.path.as_str(), plan.timeout_ms),
            ("/api/activity/issues", 90_000)
        );
    }
}
