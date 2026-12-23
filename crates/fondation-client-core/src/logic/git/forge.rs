//! Pull requests and issues on their own pages: the wire records, what they allow, and the
//! actions sent to the git host (`FondationAPI+Activity.swift`, `FondationAPI+MobilePR.swift`).

use std::collections::HashMap;

use serde::Deserialize;
use serde_json::{Value, json};

use crate::logic::error::LogicError;
use crate::logic::plan::{CallPlan, read, segment};

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ForgeLabel {
    pub name: String,
    /// Hexadecimal without `#`, empty when unknown.
    #[serde(default, deserialize_with = "text_or_empty")]
    pub color: String,
}

fn text_or_empty<'de, D: serde::Deserializer<'de>>(d: D) -> Result<String, D::Error> {
    Ok(Option::<String>::deserialize(d)?.unwrap_or_default())
}

/// A value of another type than expected reads as absent (`try?`).
pub(super) fn lenient<'de, D, T>(d: D) -> Result<T, D::Error>
where
    D: serde::Deserializer<'de>,
    T: serde::de::DeserializeOwned + Default,
{
    let v = Value::deserialize(d)?;
    Ok(serde_json::from_value(v).unwrap_or_default())
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ForgeReviewer {
    pub login: String,
    /// APPROVED, CHANGES_REQUESTED, COMMENTED, DISMISSED or PENDING.
    pub state: String,
    /// Reviewed before the last commit.
    #[serde(default, deserialize_with = "lenient")]
    pub outdated: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ForgeFileStat {
    pub path: String,
    pub additions: u32,
    pub deletions: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ForgeComment {
    pub author: String,
    pub body: String,
    pub created_at: String,
    pub url: Option<String>,
    /// An internal note, on the trackers that have them.
    #[serde(rename = "internal", default, deserialize_with = "lenient")]
    pub is_internal: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ForgeTimelineEntry {
    /// opened, commit, comment, review, merged, closed.
    pub kind: String,
    pub author: String,
    pub at: String,
    pub text: String,
    pub detail: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ForgeCheckRun {
    pub name: String,
    pub status: String,
    pub conclusion: Option<String>,
    pub details_url: Option<String>,
}

/// What every client reads of a pull request.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ForgePullRequest {
    pub number: u64,
    pub title: String,
    pub state: String,
    pub body: String,
    pub author: String,
    pub head_ref: String,
    pub base_ref: String,
    pub url: String,
    pub is_draft: bool,
    pub review_decision: Option<String>,
    pub additions: u32,
    pub deletions: u32,
    pub changed_files: u32,
    pub created_at: String,
    pub updated_at: String,
    pub merged_at: Option<String>,
    pub closed_at: Option<String>,
    pub mergeable: String,
    pub merge_state_status: String,
    pub labels: Vec<ForgeLabel>,
    pub reviewers: Vec<ForgeReviewer>,
    pub checks: Vec<ForgeCheckRun>,
    pub comments: Vec<ForgeComment>,
    pub files: Vec<ForgeFileStat>,
    pub timeline: Vec<ForgeTimelineEntry>,
    pub checkout_command: String,
    /// The head on screen, sent back with a merge or an update of the branch.
    pub head_oid: Option<String>,
    /// MERGE, SQUASH or REBASE when the automatic merge is armed.
    pub auto_merge_method: Option<String>,
    pub viewer_permission: Option<String>,
}

/// What the account may do. None: unknown, let the user try.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct ForgeRights {
    /// Change labels: TRIAGE and above.
    pub triage: Option<bool>,
    /// Ask for a review: WRITE and above.
    pub write: Option<bool>,
}

fn rights(permission: Option<&str>) -> ForgeRights {
    let p = permission.map(str::to_uppercase);
    let among = |set: &[&str]| p.as_deref().map(|p| set.contains(&p));
    ForgeRights {
        triage: among(&["ADMIN", "MAINTAIN", "WRITE", "TRIAGE"]),
        write: among(&["ADMIN", "MAINTAIN", "WRITE"]),
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ForgePullRequestDetail {
    pub pull_request: ForgePullRequest,
    pub is_open: bool,
    pub rights: ForgeRights,
}

fn is_open(state: &str) -> bool {
    state.to_uppercase() == "OPEN"
}

/// `GET /api/activity/projects/<id>/prs/<n>`.
#[uniffi::export]
pub fn forge_pull_request(json: String) -> Result<ForgePullRequestDetail, LogicError> {
    let pull_request: ForgePullRequest = read(&json)?;
    Ok(ForgePullRequestDetail {
        is_open: is_open(&pull_request.state),
        rights: rights(pull_request.viewer_permission.as_deref()),
        pull_request,
    })
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ForgeIssue {
    pub number: u64,
    pub title: String,
    pub state: String,
    pub state_reason: Option<String>,
    pub body: String,
    pub author: String,
    pub url: String,
    pub labels: Vec<ForgeLabel>,
    pub assignees: Vec<String>,
    pub created_at: String,
    pub updated_at: String,
    pub comments: Vec<ForgeComment>,
    /// None: unknown, let the user try.
    pub viewer_can_triage: Option<bool>,
    pub viewer_can_comment: Option<bool>,
    /// `internal`, `public` on the trackers that have them.
    pub comment_audiences: Option<Vec<String>>,
    /// The tracker did not give the comments.
    pub comments_unavailable: Option<bool>,
    /// Older comments, read by page.
    pub older_comments: Option<u64>,
    pub closed_at: Option<String>,
    /// Computed by the core.
    #[serde(skip)]
    pub is_open: bool,
}

/// `GET /api/activity/projects/<id>/issues/<n>`.
#[uniffi::export]
pub fn forge_issue(json: String) -> Result<ForgeIssue, LogicError> {
    let mut issue: ForgeIssue = read(&json)?;
    issue.is_open = is_open(&issue.state);
    Ok(issue)
}

// ---- The list and the page of the phone ----

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct PullRequestStackMembership {
    pub number: u64,
    pub position: i64,
    pub size: i64,
    pub base: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct PullRequestListEntry {
    pub project_id: String,
    pub project_title: String,
    pub host: String,
    pub repository: String,
    pub number: u64,
    pub title: String,
    pub url: String,
    pub author: Option<String>,
    pub head_branch: String,
    pub base_branch: String,
    /// open, closed, merged.
    pub state: String,
    pub is_draft: bool,
    /// mergeable, conflicting, unknown.
    pub mergeability: String,
    pub additions: u32,
    pub deletions: u32,
    pub created_at: String,
    pub updated_at: String,
    pub viewer_review_requested: bool,
    pub labels: Vec<ForgeLabel>,
    /// approved, changes-requested, review-required.
    pub review_decision: Option<String>,
    /// passing, failing, pending.
    pub checks_state: Option<String>,
    pub visibility: Option<String>,
    pub stack: Option<PullRequestStackMembership>,
    /// `<project>#<number>`, computed by the core.
    #[serde(skip)]
    pub key: String,
}

/// A project whose list could not be read: shown, the others are kept.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct PullRequestListError {
    pub project_id: String,
    pub project_title: String,
    pub message: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct PullRequestList {
    pub items: Vec<PullRequestListEntry>,
    pub errors: Vec<PullRequestListError>,
    pub gh_available: bool,
    pub viewer: Option<String>,
    pub has_more: bool,
}

/// `GET /api/mobile/pull-requests`.
#[uniffi::export]
pub fn pull_request_list(json: String) -> Result<PullRequestList, LogicError> {
    let mut list: PullRequestList = read(&json)?;
    for e in &mut list.items {
        e.key = format!("{}#{}", e.project_id, e.number);
    }
    Ok(list)
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct MobileCheck {
    pub name: String,
    /// pending, action-required, success, failure, skipped, neutral, cancelled.
    pub status: String,
    pub description: Option<String>,
    pub url: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct PullRequestStackLayer {
    pub number: u64,
    pub title: Option<String>,
    pub is_draft: bool,
    pub head_branch: String,
    pub state: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct PullRequestStack {
    pub base: String,
    pub layers: Vec<PullRequestStackLayer>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MobilePullRequest {
    pub detail: ForgePullRequestDetail,
    pub project_id: String,
    pub host: String,
    pub repository: String,
    pub mergeability: String,
    /// open, closed, merged.
    pub state: String,
    /// With the color of the list when the detail has none.
    pub labels: Vec<ForgeLabel>,
    pub checks: Vec<MobileCheck>,
    pub stack: Option<PullRequestStack>,
    pub viewer: Option<String>,
    pub visibility: Option<String>,
    pub head_sha: Option<String>,
    pub maintainer_can_modify: Option<bool>,
    pub auto_merge_enabled: Option<bool>,
    pub auto_merge_method: Option<String>,
    pub merge_queue_position: Option<i64>,
    pub workflow_approvals_required: i64,
    /// "Couldn't check stack membership".
    pub stack_error: Option<String>,
}

#[derive(Deserialize)]
struct MobileFields {
    project_id: String,
    host: String,
    repository: String,
    mergeability: String,
    mobile_checks: Option<Vec<MobileCheck>>,
    /// The name of an older daemon.
    #[serde(rename = "t3_checks")]
    legacy_checks: Option<Vec<MobileCheck>>,
    stack: Option<PullRequestStack>,
    viewer: Option<String>,
    visibility: Option<String>,
    head_sha: Option<String>,
    maintainer_can_modify: Option<bool>,
    auto_merge_enabled: Option<bool>,
    auto_merge_method: Option<String>,
    merge_queue_position: Option<i64>,
    #[serde(default, deserialize_with = "lenient")]
    workflow_approvals_required: i64,
    #[serde(default, deserialize_with = "lenient")]
    label_colors: HashMap<String, String>,
    stack_error: Option<String>,
}

/// `GET /api/mobile/projects/<id>/prs/<n>`.
#[uniffi::export]
pub fn mobile_pull_request(json: String) -> Result<MobilePullRequest, LogicError> {
    let detail = forge_pull_request(json.clone())?;
    let m: MobileFields = read(&json)?;
    let checks = m.mobile_checks.or(m.legacy_checks);
    let missing = || LogicError::Json {
        detail: "missing field `mobile_checks`".into(),
    };
    let labels = detail.pull_request.labels.iter().cloned().map(|mut l| {
        if l.color.is_empty() {
            l.color = m.label_colors.get(&l.name).cloned().unwrap_or_default();
        }
        l
    });
    Ok(MobilePullRequest {
        state: match detail.pull_request.state.to_uppercase().as_str() {
            "MERGED" => "merged",
            "CLOSED" => "closed",
            _ => "open",
        }
        .into(),
        labels: labels.collect(),
        checks: checks.ok_or_else(missing)?,
        project_id: m.project_id,
        host: m.host,
        repository: m.repository,
        mergeability: m.mergeability,
        stack: m.stack,
        viewer: m.viewer,
        visibility: m.visibility,
        head_sha: m.head_sha,
        maintainer_can_modify: m.maintainer_can_modify,
        auto_merge_enabled: m.auto_merge_enabled,
        auto_merge_method: m.auto_merge_method,
        merge_queue_position: m.merge_queue_position,
        workflow_approvals_required: m.workflow_approvals_required,
        stack_error: m.stack_error,
        detail,
    })
}

/// A call of the phone's page. The writes say they were confirmed: ask the user first.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum MobileForgeCall {
    /// `state`: open, closed, merged, all. `fresh` waits for a new read of the host. Not named
    /// `List`: in Kotlin it would hide the type of the lists beside it.
    ListPullRequests {
        state: String,
        limit: u32,
        fresh: bool,
    },
    Detail {
        number: u64,
        fresh: bool,
    },
    ReviewerCandidates {
        number: u64,
    },
    SetReviewers {
        number: u64,
        add: Vec<String>,
        remove: Vec<String>,
    },
    /// The filter Author.
    SearchAuthors {
        query: String,
    },
    /// "Remove from queue".
    Dequeue {
        number: u64,
    },
    ReviewThreads {
        number: u64,
        comments: u32,
    },
    /// `action`: reply, resolve, unresolve.
    ReviewThreadAction {
        thread: String,
        action: String,
        body: String,
    },
    CommentMeta {
        number: u64,
    },
    /// `reaction`: thumbs-up, heart...
    ReactToComment {
        comment_id: u64,
        reaction: String,
    },
    /// On the description itself, never on a comment.
    ReactToPullRequest {
        number: u64,
        reaction: String,
    },
    EditComment {
        comment_id: u64,
        body: String,
    },
    EditReviewComment {
        comment_id: u64,
        body: String,
    },
}

/// `project_id` is not used by `ListPullRequests` and `SearchAuthors`.
#[uniffi::export]
pub fn mobile_forge_plan(project_id: String, call: MobileForgeCall) -> CallPlan {
    use MobileForgeCall::*;
    let mobile = |what: String| format!("/api/mobile/projects/{project_id}/prs/{what}");
    let activity = |what: String| format!("/api/activity/projects/{project_id}/{what}");
    match call {
        ListPullRequests {
            state,
            limit,
            fresh,
        } => CallPlan::get("/api/mobile/pull-requests")
            .query("state", state)
            .query("limit", limit.to_string())
            .maybe("fresh", fresh.then_some("true")),
        Detail { number, fresh } => {
            CallPlan::get(mobile(number.to_string())).maybe("fresh", fresh.then_some("true"))
        }
        ReviewerCandidates { number } => {
            CallPlan::get(mobile(format!("{number}/reviewer-candidates")))
        }
        SetReviewers {
            number,
            add,
            remove,
        } => CallPlan::post(
            mobile(format!("{number}/reviewers")),
            json!({ "add": add, "remove": remove, "confirm": true }),
        ),
        SearchAuthors { query } => CallPlan::get("/api/mobile/authors").query("q", query),
        Dequeue { number } => CallPlan::post(
            mobile(format!("{number}/dequeue")),
            json!({ "confirm": true }),
        ),
        ReviewThreads { number, comments } => {
            CallPlan::get(activity(format!("prs/{number}/review-threads")))
                .query("comments", comments.to_string())
        }
        ReviewThreadAction {
            thread,
            action,
            body,
        } => CallPlan::post(
            activity(format!("review-threads/{}/action", segment(&thread))),
            json!({ "action": action, "body": body, "confirmed": true }),
        ),
        CommentMeta { number } => CallPlan::get(activity(format!("prs/{number}/comment-meta"))),
        ReactToComment {
            comment_id,
            reaction,
        } => CallPlan::post(
            activity(format!("comments/{comment_id}/reactions")),
            json!({ "reaction": reaction, "confirmed": true }),
        ),
        ReactToPullRequest { number, reaction } => CallPlan::post(
            activity(format!("prs/{number}/reactions")),
            json!({ "reaction": reaction, "confirmed": true }),
        ),
        EditComment { comment_id, body } => CallPlan::post(
            activity(format!("comments/{comment_id}/edit")),
            json!({ "body": body, "confirmed": true }),
        ),
        EditReviewComment { comment_id, body } => CallPlan::post(
            activity(format!("review-comments/{comment_id}/edit")),
            json!({ "body": body, "confirmed": true }),
        ),
    }
    .seconds(90)
}

// ---- Actions ----

/// A line comment kept until the review is sent.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ForgeLineComment {
    pub path: String,
    pub line: u32,
    /// `RIGHT` for an added or unchanged line, `LEFT` for a deleted one.
    pub side: String,
    pub body: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ForgeAction {
    /// `expected_head_sha`: the head on screen. Without it, or when it moved, the machine refuses
    /// (409 "The pull request changed. Refresh before merging.").
    PrMerge {
        method: String,
        delete_branch: bool,
        expected_head_sha: Option<String>,
    },
    PrClose {
        comment: Option<String>,
    },
    PrReopen,
    PrReady,
    PrConvertToDraft,
    PrComment {
        body: String,
    },
    /// `event`: comment, approve, request_changes.
    PrReview {
        event: String,
        body: String,
        comments: Vec<ForgeLineComment>,
        expected_head_sha: Option<String>,
    },
    PrEditTitle {
        title: String,
    },
    PrCheckout,
    PrApproveWorkflow {
        run_id: u64,
    },
    PrEditBody {
        body: String,
    },
    PrAutoMerge {
        method: String,
        enable: bool,
    },
    PrUpdateBranch {
        rebase: bool,
        expected_head_sha: Option<String>,
    },
    PrEditMeta {
        add_labels: Vec<String>,
        remove_labels: Vec<String>,
        add_reviewers: Vec<String>,
    },
    /// Takes back a request for review.
    PrRemoveReviewers {
        reviewers: Vec<String>,
    },
    /// "Allow edits from maintainers".
    PrMaintainerEdits {
        allow: bool,
    },
    /// "Revert changes" of a merged one.
    PrRevert,
    /// The remote branch of the head.
    PrDeleteBranch {
        branch: String,
    },
    /// `reason`: "completed", "not planned".
    IssueClose {
        reason: Option<String>,
    },
    IssueReopen,
    IssueComment {
        body: String,
        internal: bool,
    },
    IssueEditTitle {
        title: String,
    },
    IssueEditLabels {
        add: Vec<String>,
        remove: Vec<String>,
    },
    IssueEditBody {
        body: String,
    },
    IssueEditAssignees {
        add: Vec<String>,
        remove: Vec<String>,
    },
}

fn payload(action: ForgeAction) -> (&'static str, Value) {
    use ForgeAction::*;
    match action {
        PrMerge {
            method,
            delete_branch,
            expected_head_sha,
        } => (
            "prs",
            json!({ "action": "pr_merge", "method": method, "delete_branch": delete_branch,
                "expected_head_sha": expected_head_sha.unwrap_or_default() }),
        ),
        PrClose { comment: None } => ("prs", json!({ "action": "pr_close" })),
        PrClose { comment } => ("prs", json!({ "action": "pr_close", "comment": comment })),
        PrReopen => ("prs", json!({ "action": "pr_reopen" })),
        PrReady => ("prs", json!({ "action": "pr_ready" })),
        PrConvertToDraft => ("prs", json!({ "action": "pr_convert_to_draft" })),
        PrComment { body } => ("prs", json!({ "action": "pr_comment", "body": body })),
        PrReview {
            event,
            body,
            comments,
            expected_head_sha,
        } => {
            let mut v = json!({ "action": "pr_review", "event": event, "body": body });
            if !comments.is_empty() {
                let line = |c: ForgeLineComment| json!({ "path": c.path, "line": c.line, "side": c.side, "body": c.body });
                v["comments"] = comments.into_iter().map(line).collect();
                v["expected_head_sha"] = json!(expected_head_sha.unwrap_or_default());
            }
            ("prs", v)
        }
        PrEditTitle { title } => ("prs", json!({ "action": "pr_edit_title", "title": title })),
        PrCheckout => ("prs", json!({ "action": "pr_checkout" })),
        PrApproveWorkflow { run_id } => (
            "prs",
            json!({ "action": "pr_approve_workflow", "run_id": run_id }),
        ),
        PrEditBody { body } => ("prs", json!({ "action": "pr_edit_body", "body": body })),
        PrAutoMerge { method, enable } => (
            "prs",
            json!({ "action": "pr_auto_merge", "method": method, "enable": enable }),
        ),
        PrUpdateBranch {
            rebase,
            expected_head_sha,
        } => (
            "prs",
            json!({ "action": "pr_update_branch", "rebase": rebase,
                "expected_head_sha": expected_head_sha.unwrap_or_default() }),
        ),
        PrEditMeta {
            add_labels,
            remove_labels,
            add_reviewers,
        } => (
            "prs",
            json!({ "action": "pr_edit_meta", "add_labels": add_labels,
                "remove_labels": remove_labels, "add_reviewers": add_reviewers }),
        ),
        PrRemoveReviewers { reviewers } => (
            "prs",
            json!({ "action": "pr_edit_meta", "remove_reviewers": reviewers }),
        ),
        PrMaintainerEdits { allow } => (
            "prs",
            json!({ "action": "pr_maintainer_edits", "allow": allow }),
        ),
        PrRevert => ("prs", json!({ "action": "pr_revert" })),
        PrDeleteBranch { branch } => (
            "prs",
            json!({ "action": "pr_delete_branch", "branch": branch }),
        ),
        IssueClose { reason: None } => ("issues", json!({ "action": "issue_close" })),
        IssueClose { reason } => (
            "issues",
            json!({ "action": "issue_close", "reason": reason }),
        ),
        IssueReopen => ("issues", json!({ "action": "issue_reopen" })),
        IssueComment { body, internal } => {
            let mut v = json!({ "action": "issue_comment", "body": body });
            if internal {
                v["internal"] = json!(true);
            }
            ("issues", v)
        }
        IssueEditTitle { title } => (
            "issues",
            json!({ "action": "issue_edit_title", "title": title }),
        ),
        IssueEditLabels { add, remove } => (
            "issues",
            json!({ "action": "issue_edit_labels", "add": add, "remove": remove }),
        ),
        IssueEditBody { body } => (
            "issues",
            json!({ "action": "issue_edit_body", "body": body }),
        ),
        IssueEditAssignees { add, remove } => (
            "issues",
            json!({ "action": "issue_edit_assignees", "add": add, "remove": remove }),
        ),
    }
}

/// The call of an action. `confirmed`: the user said yes, else the machine refuses. `dry_run`
/// answers the command without running it. A detail read ahead must not serve after a write.
#[uniffi::export]
pub fn forge_action_plan(
    project_id: String,
    number: u64,
    action: ForgeAction,
    confirmed: bool,
    dry_run: bool,
) -> CallPlan {
    let (kind, mut body) = payload(action);
    body["confirm"] = json!(confirmed);
    body["dry_run"] = json!(dry_run);
    CallPlan::post(
        format!("/api/activity/projects/{project_id}/{kind}/{number}/action"),
        body,
    )
    .seconds(240)
}

/// The answer of an action.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ForgeActionOutcome {
    pub ok: bool,
    pub dry_run: bool,
    pub command: Vec<String>,
    pub output: String,
}

#[uniffi::export]
pub fn forge_action_outcome(json: String) -> Result<ForgeActionOutcome, LogicError> {
    read(&json)
}

// ---- Adding projects and agents ----

/// A folder where an agent worked already ("Find my projects").
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct DiscoveredProject {
    pub path: String,
    pub name: String,
    pub sources: Vec<String>,
    pub session_count: u32,
    pub last_used_ms: i64,
    pub is_git: bool,
    pub already_added: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct GithubRepo {
    pub name_with_owner: String,
    pub description: Option<String>,
    pub url: String,
    pub is_private: bool,
    pub updated_at: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct AddedProject {
    pub project_id: String,
    pub root_path: String,
    pub name: String,
    pub already_existed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct SkippedProject {
    pub path: String,
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ProjectImport {
    pub imported: Vec<AddedProject>,
    pub skipped: Vec<SkippedProject>,
}

/// An agent the machine knows how to run.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct AgentEntry {
    pub id: String,
    pub label: String,
    pub tier: String,
    pub binary: String,
    pub installed: bool,
    pub binary_path: Option<String>,
    pub install_command: Option<Vec<String>>,
    pub docs_url: Option<String>,
    pub acp_instance_id: Option<String>,
    /// `install_command` on one line, computed by the core.
    #[serde(skip)]
    pub install_command_line: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct AgentInstallResult {
    pub ok: bool,
    pub command: String,
    pub stdout: String,
    pub stderr: String,
    pub installed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct AcpRegistryEntry {
    pub instance_id: String,
    pub label: String,
    pub binary_path: Option<String>,
    pub enabled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum SourceCall {
    Discover {
        limit: u32,
    },
    GithubRepos {
        limit: u32,
    },
    /// `parent/name`, with `git init`.
    NewProject {
        parent: String,
        name: String,
    },
    /// The name comes from the address when it is left out.
    // Not `Clone`: C# refuses a record of that name.
    CloneRepository {
        url: String,
        parent: String,
        name: Option<String>,
    },
    LocalFolder {
        path: String,
        name: Option<String>,
    },
    Import {
        paths: Vec<String>,
    },
    AgentCatalog,
    /// Refused unless the user confirmed.
    InstallAgent {
        id: String,
        confirmed: bool,
    },
    /// "Turn on".
    EnableAgent {
        id: String,
    },
    AcpRegistry,
}

/// Projects and agents to add. Read the shell again after a project, the providers after an agent.
#[uniffi::export]
pub fn source_plan(call: SourceCall) -> CallPlan {
    use SourceCall::*;
    let named = |mut body: Value, name: Option<String>| {
        if let Some(n) = name.filter(|n| !n.is_empty()) {
            body["name"] = json!(n);
        }
        body
    };
    let limit = |path: &str, n: u32| CallPlan::get(path).query("limit", n.to_string());
    let plan = match call {
        Discover { limit: n } => limit("/api/sources/discover", n),
        GithubRepos { limit: n } => limit("/api/sources/github-repos", n),
        NewProject { parent, name } => CallPlan::post(
            "/api/sources/new-project",
            json!({ "parent": parent, "name": name }),
        ),
        CloneRepository { url, parent, name } => {
            let body = named(json!({ "url": url, "parent": parent }), name);
            return CallPlan::post("/api/sources/clone", body).seconds(900);
        }
        LocalFolder { path, name } => {
            CallPlan::post("/api/sources/local", named(json!({ "path": path }), name))
        }
        Import { paths } => CallPlan::post("/api/sources/import", json!({ "paths": paths })),
        AgentCatalog => CallPlan::get("/api/agents/catalog"),
        InstallAgent { id, confirmed } => {
            let path = format!("/api/agents/{}/install", segment(&id));
            return CallPlan::post(path, json!({ "confirm": confirmed })).seconds(960);
        }
        EnableAgent { id } => {
            CallPlan::post(format!("/api/agents/{}/enable", segment(&id)), json!({}))
        }
        AcpRegistry => CallPlan::get("/api/providers/acp-registry"),
    };
    plan.seconds(60)
}

#[uniffi::export]
pub fn discovered_projects(json: String) -> Result<Vec<DiscoveredProject>, LogicError> {
    read(&json)
}

#[uniffi::export]
pub fn github_repos(json: String) -> Result<Vec<GithubRepo>, LogicError> {
    read(&json)
}

#[uniffi::export]
pub fn added_project(json: String) -> Result<AddedProject, LogicError> {
    read(&json)
}

#[uniffi::export]
pub fn project_import(json: String) -> Result<ProjectImport, LogicError> {
    read(&json)
}

#[uniffi::export]
pub fn agent_catalog(json: String) -> Result<Vec<AgentEntry>, LogicError> {
    let mut list: Vec<AgentEntry> = read(&json)?;
    for a in &mut list {
        a.install_command_line = a.install_command.as_ref().map(|c| c.join(" "));
    }
    Ok(list)
}

#[uniffi::export]
pub fn agent_install_result(json: String) -> Result<AgentInstallResult, LogicError> {
    read(&json)
}

#[uniffi::export]
pub fn acp_registry(json: String) -> Result<Vec<AcpRegistryEntry>, LogicError> {
    read(&json)
}

/// A list of the activity page replaces the copy kept on the device, unless every project failed
/// (the network was cut).
#[uniffi::export]
pub fn keeps_activity_list(json: String) -> bool {
    let Ok(v) = serde_json::from_str::<Value>(&json) else {
        return false;
    };
    let empty = |key: &str| v[key].as_array().is_none_or(Vec::is_empty);
    !empty("items") || empty("errors")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn detail() -> Value {
        json!({"number": 7, "title": "T", "state": "OPEN", "body": "b", "author": "a",
            "head_ref": "h", "base_ref": "m", "url": "u", "is_draft": false, "additions": 1,
            "deletions": 2, "changed_files": 1, "created_at": "c", "updated_at": "u",
            "mergeable": "MERGEABLE", "merge_state_status": "CLEAN",
            "labels": [{"name": "bug", "color": ""}, {"name": "ui", "color": "ff0000"}],
            "reviewers": [{"login": "r", "state": "APPROVED", "outdated": true}],
            "checks": [], "comments": [{"author": "a", "body": "x", "created_at": "c", "internal": true}],
            "files": [], "timeline": [], "checkout_command": "gh pr checkout 7"})
    }
    fn with(mut v: Value, extra: Value) -> String {
        v.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        v.to_string()
    }

    #[test]
    fn rights_come_from_the_permission() {
        let of = |extra| forge_pull_request(with(detail(), extra)).unwrap();
        let unknown = of(json!({}));
        assert_eq!((unknown.rights.triage, unknown.rights.write), (None, None));
        assert!(unknown.is_open && unknown.pull_request.comments[0].is_internal);
        assert!(unknown.pull_request.reviewers[0].outdated);
        for (p, triage, write) in [
            ("triage", true, false),
            ("ADMIN", true, true),
            ("READ", false, false),
        ] {
            let r = of(json!({"viewer_permission": p})).rights;
            assert_eq!((r.triage, r.write), (Some(triage), Some(write)), "{p}");
        }
        assert!(!of(json!({"state": "MERGED"})).is_open);
    }

    #[test]
    fn the_phone_page_reads_old_and_new_daemons() {
        let base = json!({"project_id": "p", "host": "github.com", "repository": "o/r",
            "mergeability": "mergeable", "label_colors": {"bug": "00ff00"},
            "workflow_approvals_required": "x"});
        let check = json!([{"name": "ci", "status": "success"}]);
        let parse = |extra: Value| {
            let whole: Value = serde_json::from_str(&with(detail(), base.clone())).unwrap();
            mobile_pull_request(with(whole, extra))
        };
        let old = parse(json!({"t3_checks": check, "state": "merged"})).unwrap();
        assert_eq!((old.state.as_str(), old.checks.len()), ("merged", 1));
        assert_eq!(old.workflow_approvals_required, 0);
        let colors: Vec<&str> = old.labels.iter().map(|l| l.color.as_str()).collect();
        assert_eq!(colors, ["00ff00", "ff0000"]);
        let new = parse(json!({"mobile_checks": [], "t3_checks": check})).unwrap();
        assert_eq!((new.state.as_str(), new.checks.len()), ("open", 0));
        assert!(parse(json!({})).is_err());
    }

    #[test]
    fn the_list_has_keys() {
        let item = json!({"project_id": "p", "project_title": "P", "host": "h", "repository": "r",
            "number": 3, "title": "t", "url": "u", "head_branch": "h", "base_branch": "b",
            "state": "open", "is_draft": false, "mergeability": "unknown", "additions": 0,
            "deletions": 0, "created_at": "", "updated_at": "", "viewer_review_requested": false,
            "labels": [{"name": "x"}], "stack": {"number": 3, "position": 1, "size": 2, "base": "m"}});
        let list = json!({"items": [item], "errors": [{"project_id": "q", "project_title": "Q",
            "message": "no"}], "gh_available": true, "has_more": false});
        let list = pull_request_list(list.to_string()).unwrap();
        assert_eq!(list.items[0].key, "p#3");
        assert_eq!(list.items[0].stack.as_ref().unwrap().size, 2);
        assert_eq!(list.errors.len(), 1);
    }

    #[test]
    fn issues_read_with_or_without_their_new_fields() {
        let issue = json!({"number": 1, "title": "t", "state": "open", "body": "", "author": "a",
            "url": "u", "labels": [], "assignees": [], "created_at": "", "updated_at": "", "comments": []});
        let i = forge_issue(issue.to_string()).unwrap();
        assert!(i.is_open && i.older_comments.is_none());
        let i = forge_issue(with(
            issue,
            json!({"state": "CLOSED", "older_comments": 12}),
        ))
        .unwrap();
        assert!(!i.is_open && i.older_comments == Some(12));
    }

    fn body(action: ForgeAction) -> (String, Value) {
        let p = forge_action_plan("p".into(), 7, action, true, false);
        assert_eq!(p.timeout_ms, 240_000);
        let mut v: Value = serde_json::from_str(&p.body.unwrap()).unwrap();
        let o = v.as_object_mut().unwrap();
        assert_eq!(o.remove("confirm"), Some(json!(true)));
        assert_eq!(o.remove("dry_run"), Some(json!(false)));
        (p.path, v)
    }

    #[test]
    fn every_action_has_its_payload() {
        use ForgeAction::*;
        let s = |t: &str| t.to_string();
        let v = |t: &str| vec![s(t)];
        let comment = ForgeLineComment {
            path: s("a.rs"),
            line: 3,
            side: s("RIGHT"),
            body: s("no"),
        };
        let review = |comments| PrReview {
            event: s("approve"),
            body: s("ok"),
            comments,
            expected_head_sha: Some(s("abc")),
        };
        let cases = [
            (
                PrMerge {
                    method: s("squash"),
                    delete_branch: true,
                    expected_head_sha: None,
                },
                json!({"action": "pr_merge", "method": "squash", "delete_branch": true, "expected_head_sha": ""}),
            ),
            (PrClose { comment: None }, json!({"action": "pr_close"})),
            (
                PrClose {
                    comment: Some(s("x")),
                },
                json!({"action": "pr_close", "comment": "x"}),
            ),
            (PrReopen, json!({"action": "pr_reopen"})),
            (PrReady, json!({"action": "pr_ready"})),
            (PrConvertToDraft, json!({"action": "pr_convert_to_draft"})),
            (
                PrComment { body: s("b") },
                json!({"action": "pr_comment", "body": "b"}),
            ),
            (
                review(vec![]),
                json!({"action": "pr_review", "event": "approve", "body": "ok"}),
            ),
            (
                review(vec![comment]),
                json!({"action": "pr_review", "event": "approve", "body": "ok",
                "comments": [{"path": "a.rs", "line": 3, "side": "RIGHT", "body": "no"}],
                "expected_head_sha": "abc"}),
            ),
            (
                PrEditTitle { title: s("t") },
                json!({"action": "pr_edit_title", "title": "t"}),
            ),
            (PrCheckout, json!({"action": "pr_checkout"})),
            (
                PrApproveWorkflow { run_id: 5 },
                json!({"action": "pr_approve_workflow", "run_id": 5}),
            ),
            (
                PrEditBody { body: s("b") },
                json!({"action": "pr_edit_body", "body": "b"}),
            ),
            (
                PrAutoMerge {
                    method: s("merge"),
                    enable: false,
                },
                json!({"action": "pr_auto_merge", "method": "merge", "enable": false}),
            ),
            (
                PrUpdateBranch {
                    rebase: true,
                    expected_head_sha: Some(s("h")),
                },
                json!({"action": "pr_update_branch", "rebase": true, "expected_head_sha": "h"}),
            ),
            (
                PrEditMeta {
                    add_labels: v("a"),
                    remove_labels: vec![],
                    add_reviewers: v("r"),
                },
                json!({"action": "pr_edit_meta", "add_labels": ["a"], "remove_labels": [], "add_reviewers": ["r"]}),
            ),
            (
                PrRemoveReviewers { reviewers: v("r") },
                json!({"action": "pr_edit_meta", "remove_reviewers": ["r"]}),
            ),
            (
                PrMaintainerEdits { allow: true },
                json!({"action": "pr_maintainer_edits", "allow": true}),
            ),
            (PrRevert, json!({"action": "pr_revert"})),
            (
                PrDeleteBranch { branch: s("f") },
                json!({"action": "pr_delete_branch", "branch": "f"}),
            ),
        ];
        for (action, expected) in cases {
            assert_eq!(
                body(action),
                (s("/api/activity/projects/p/prs/7/action"), expected)
            );
        }
        let cases = [
            (
                IssueClose { reason: None },
                json!({"action": "issue_close"}),
            ),
            (
                IssueClose {
                    reason: Some(s("not planned")),
                },
                json!({"action": "issue_close", "reason": "not planned"}),
            ),
            (IssueReopen, json!({"action": "issue_reopen"})),
            (
                IssueComment {
                    body: s("b"),
                    internal: false,
                },
                json!({"action": "issue_comment", "body": "b"}),
            ),
            (
                IssueComment {
                    body: s("b"),
                    internal: true,
                },
                json!({"action": "issue_comment", "body": "b", "internal": true}),
            ),
            (
                IssueEditTitle { title: s("t") },
                json!({"action": "issue_edit_title", "title": "t"}),
            ),
            (
                IssueEditLabels {
                    add: v("a"),
                    remove: v("b"),
                },
                json!({"action": "issue_edit_labels", "add": ["a"], "remove": ["b"]}),
            ),
            (
                IssueEditBody { body: s("b") },
                json!({"action": "issue_edit_body", "body": "b"}),
            ),
            (
                IssueEditAssignees {
                    add: v("a"),
                    remove: vec![],
                },
                json!({"action": "issue_edit_assignees", "add": ["a"], "remove": []}),
            ),
        ];
        for (action, expected) in cases {
            assert_eq!(
                body(action),
                (s("/api/activity/projects/p/issues/7/action"), expected)
            );
        }
    }

    #[test]
    fn phone_writes_are_confirmed() {
        let plan = |c| mobile_forge_plan("p".into(), c);
        let p = plan(MobileForgeCall::ReactToPullRequest {
            number: 7,
            reaction: "heart".into(),
        });
        assert_eq!(p.path, "/api/activity/projects/p/prs/7/reactions");
        assert_eq!(
            p.body.as_deref(),
            Some(r#"{"confirmed":true,"reaction":"heart"}"#)
        );
        let p = plan(MobileForgeCall::Dequeue { number: 7 });
        assert_eq!(p.body.as_deref(), Some(r#"{"confirm":true}"#));
        let p = plan(MobileForgeCall::Detail {
            number: 7,
            fresh: true,
        });
        assert_eq!(
            (p.path.as_str(), p.query.len()),
            ("/api/mobile/projects/p/prs/7", 1)
        );
        assert_eq!(p.timeout_ms, 90_000);
    }

    #[test]
    fn sources_and_agents() {
        let clone = |name: Option<&str>| {
            source_plan(SourceCall::CloneRepository {
                url: "u".into(),
                parent: "/p".into(),
                name: name.map(Into::into),
            })
        };
        assert_eq!(clone(Some("")).body, clone(None).body);
        assert_eq!(clone(None).timeout_ms, 900_000);
        assert!(clone(Some("n")).body.unwrap().contains(r#""name":"n""#));
        let agents = r#"[{"id":"x","label":"X","tier":"1","binary":"x","installed":false,
            "install_command":["npm","i","x"]}]"#;
        let list = agent_catalog(agents.into()).unwrap();
        assert_eq!(list[0].install_command_line.as_deref(), Some("npm i x"));
        assert!(keeps_activity_list(r#"{"items":[],"errors":[]}"#.into()));
        assert!(!keeps_activity_list(r#"{"items":[],"errors":[1]}"#.into()));
        assert!(keeps_activity_list(r#"{"items":[1],"errors":[1]}"#.into()));
    }
}
