//! The page of a pull request: checks, reviewers, branch, stack, merge button and what forbids it
//! (`MobilePRDetail.swift`, `MobilePRShared.swift`).

use std::collections::BTreeSet;

use super::pull_list::{PullAction, PullActionItem, PullStatus, PullStatusLook, pull_status};
use super::{FilterOption, ForgeTone, PullBadge, filter_options, short_age};
use crate::logic::error::LogicError;
use crate::logic::git::{ForgeLabel, ForgeReviewer, MobileCheck, MobilePullRequest};
use crate::logic::plan::counted;
use crate::logic::swift_text::{count, trim};

const NO_SCOPE: &str = "This device isn't allowed to change source control on this environment.";

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullDetailInput {
    /// `MobileForgeCall::Detail`.
    pub json: String,
    /// squash, merge or rebase.
    pub method: String,
    pub busy: bool,
    pub connected: bool,
    /// Scope `source-control:write` of this connection.
    pub can_write: bool,
    /// The last read failed: what shows is the one before.
    pub stale: bool,
    pub now_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullCheckRow {
    pub name: String,
    pub description: Option<String>,
    pub look: PullBadge,
    pub url: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullChecks {
    /// "All checks passed", "2 checks failing".
    pub look: PullBadge,
    /// "3 of 4", "2 pending".
    pub value: Option<String>,
    /// "Checks, 3 of 4 passed".
    pub spoken: String,
    /// Failures first.
    pub rows: Vec<PullCheckRow>,
    /// "Fix failing checks" shows.
    pub can_fix: bool,
    /// "2 waiting for approval"; none when no workflow waits.
    pub approvals: Option<String>,
    /// The runs "Approve workflows" approves. Empty with `approvals`: the forge cannot.
    pub approval_runs: Vec<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullReviewerRow {
    pub login: String,
    pub name: String,
    pub look: PullBadge,
    pub spoken: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullReviewers {
    pub look: PullBadge,
    pub value: Option<String>,
    pub rows: Vec<PullReviewerRow>,
    /// Asked and not answered: the sheet starts with them.
    pub requested: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullBranch {
    pub look: PullBadge,
    pub value: Option<String>,
    pub spoken: String,
    /// "Resolve conflicts" is in the menu.
    pub can_resolve: bool,
    /// "Update with merge" and "Update with rebase" are in the menu.
    pub can_update: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullStackLayer {
    pub number: u64,
    pub title: String,
    pub detail: String,
    /// "Current", else its status.
    pub value: String,
    pub is_current: bool,
    pub status: PullStatusLook,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullStack {
    /// "2 of 3".
    pub value: String,
    pub spoken: String,
    pub layers: Vec<PullStackLayer>,
    pub note: String,
}

/// The switch of auto-merge or of the merge queue, with its question.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PullAutoMerge {
    Enable,
    Disable,
    LeaveQueue,
}

/// An alert that asks before a write.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ForgeQuestion {
    pub title: String,
    pub text: String,
    pub button: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullMerge {
    /// What the button says, and what a screen reader says.
    pub label: String,
    pub spoken: String,
    /// SF Symbol of the Apple app.
    pub symbol: String,
    pub enabled: bool,
    /// Reopen or Ready; none: the button merges.
    pub action: Option<PullAction>,
    /// Drawn in the primary color; else a state, gray.
    pub prominent: bool,
    pub has_options: bool,
    /// The three methods; none in a merge queue.
    pub methods: Vec<FilterOption>,
    pub methods_enabled: bool,
    pub auto: Option<PullAutoMerge>,
    /// Why merging is not possible.
    pub reason: Option<String>,
    pub can_retry_stack: bool,
    pub question: ForgeQuestion,
    pub auto_question: Option<ForgeQuestion>,
}

/// The page, texts ready.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullDetailView {
    pub detail: MobilePullRequest,
    pub status: PullStatusLook,
    /// Menu of the status.
    pub actions: Vec<PullActionItem>,
    pub is_open: bool,
    pub is_private: bool,
    pub files: String,
    pub author: String,
    /// "Updated 3h ago"; none without a date.
    pub updated: Option<String>,
    pub labels: Vec<ForgeLabel>,
    pub description: Option<String>,
    /// The description folds.
    pub long_description: bool,
    pub checks: PullChecks,
    pub reviewers: PullReviewers,
    pub branch: PullBranch,
    pub stack: Option<PullStack>,
    pub merge: PullMerge,
    /// "Delete branch" is in the menu; its question.
    pub delete_branch: Option<ForgeQuestion>,
}

fn look(symbol: &str, label: impl AsRef<str>, tone: ForgeTone) -> PullBadge {
    PullBadge {
        symbol: symbol.into(),
        label: label.as_ref().into(),
        tone,
    }
}

fn check_look(status: &str) -> (u8, PullBadge) {
    use ForgeTone::*;
    let (rank, symbol, label, tone) = match status {
        "failure" => (0, "exclamationmark.circle", "Failed", Danger),
        "action-required" => (1, "exclamationmark.circle", "Action required", Warning),
        "pending" => (2, "clock", "Pending", Warning),
        "cancelled" => (3, "minus", "Cancelled", Muted),
        "neutral" => (4, "minus", "Neutral", Muted),
        "skipped" => (5, "slash.circle", "Skipped", Muted),
        "success" => (6, "checkmark.circle", "Passed", Success),
        _ => (9, "minus", "Neutral", Muted),
    };
    (rank, look(symbol, label, tone))
}

fn run_id(url: &str) -> Option<u64> {
    let (_, rest) = url.split_once("/actions/runs/")?;
    let digits = rest.split(|c: char| !c.is_ascii_digit()).next()?;
    digits.parse().ok()
}

fn checks(d: &MobilePullRequest) -> PullChecks {
    let with = |wanted: &[&str]| {
        d.checks
            .iter()
            .filter(|c| wanted.contains(&c.status.as_str()))
            .count()
    };
    let (failed, required) = (with(&["failure", "cancelled"]), with(&["action-required"]));
    let (pending, passed, total) = (with(&["pending"]), with(&["success"]), d.checks.len());
    let of_total = (total > 0).then(|| format!("{passed} of {total}"));
    let (look, value, spoken) = if failed > 0 {
        let label = format!("{} failing", counted(failed, "check", "checks"));
        let shown = look("exclamationmark.circle", &label, ForgeTone::Danger);
        (shown, of_total, label)
    } else if required > 0 {
        (
            look(
                "exclamationmark.circle",
                "Checks need attention",
                ForgeTone::Warning,
            ),
            Some(format!("{required} awaiting action")),
            match required {
                1 => "1 needs attention".into(),
                n => format!("{n} need attention"),
            },
        )
    } else if pending > 0 {
        let text = format!("{pending} pending");
        let shown = look("clock", "Checks running", ForgeTone::Warning);
        (shown, Some(text.clone()), text)
    } else if passed > 0 {
        let title = if passed == total {
            "All checks passed"
        } else {
            "Checks completed"
        };
        (
            look("checkmark.circle", title, ForgeTone::Success),
            of_total,
            format!("{passed} of {total} passed"),
        )
    } else if total > 0 {
        (
            look("minus", "Checks completed", ForgeTone::Muted),
            of_total,
            format!("{total} completed"),
        )
    } else {
        let none = "No checks reported";
        (look("minus", none, ForgeTone::Muted), None, none.into())
    };
    let mut rows: Vec<(u8, &MobileCheck, PullBadge)> = d
        .checks
        .iter()
        .map(|c| {
            let (rank, look) = check_look(&c.status);
            (rank, c, look)
        })
        .collect();
    rows.sort_by_key(|r| r.0);
    let runs: BTreeSet<u64> = d
        .checks
        .iter()
        .filter(|c| c.status == "action-required")
        .filter_map(|c| run_id(c.url.as_deref()?))
        .collect();
    PullChecks {
        look,
        value,
        spoken: format!("Checks, {spoken}"),
        rows: rows
            .into_iter()
            .map(|(_, c, look)| PullCheckRow {
                name: c.name.clone(),
                description: c.description.clone(),
                look,
                url: c.url.clone(),
            })
            .collect(),
        can_fix: d.state == "open" && failed > 0,
        approvals: (d.workflow_approvals_required > 0)
            .then(|| format!("{} waiting for approval", d.workflow_approvals_required)),
        approval_runs: runs.into_iter().collect(),
    }
}

fn reviewers(all: &[ForgeReviewer]) -> PullReviewers {
    let is = |state: &str| all.iter().filter(|r| r.state == state).collect::<Vec<_>>();
    let (approved, changes, asked) = (is("APPROVED"), is("CHANGES_REQUESTED"), is("PENDING"));
    let done: Vec<&ForgeReviewer> = all
        .iter()
        .filter(|r| r.state != "PENDING" && r.state != "DISMISSED")
        .collect();
    let title = if !changes.is_empty() {
        look("plusminus", "Changes requested", ForgeTone::Danger)
    } else if !approved.is_empty() {
        let label = match approved.as_slice() {
            [one] if !one.login.is_empty() => format!("Approved by {}", one.login),
            _ => "Approved".into(),
        };
        look("checkmark", label, ForgeTone::Success)
    } else if !asked.is_empty() {
        look("eye", "Review requested", ForgeTone::Warning)
    } else {
        look("bubble.left", "Reviews", ForgeTone::Muted)
    };
    let row = |r: &ForgeReviewer| {
        let name = if r.login.is_empty() {
            "Unknown reviewer".to_string()
        } else {
            r.login.clone()
        };
        let look = match r.state.as_str() {
            "APPROVED" if r.outdated => look(
                "checkmark",
                "Approved before the latest commit",
                ForgeTone::Success,
            ),
            "APPROVED" => look("checkmark", "Approved", ForgeTone::Success),
            "CHANGES_REQUESTED" => look("plusminus", "Changes requested", ForgeTone::Danger),
            "PENDING" => look("clock", "Review requested", ForgeTone::Warning),
            _ => look("bubble.left", "Commented", ForgeTone::Muted),
        };
        PullReviewerRow {
            login: r.login.clone(),
            spoken: format!("{name}, {}", look.label),
            name,
            look,
        }
    };
    let rows: Vec<PullReviewerRow> = done.iter().chain(&asked).map(|r| row(r)).collect();
    PullReviewers {
        look: title,
        value: (!rows.is_empty()).then(|| rows.len().to_string()),
        requested: asked.iter().map(|r| r.login.clone()).collect(),
        rows,
    }
}

fn branch(d: &MobilePullRequest, busy: bool) -> PullBranch {
    let base = &d.detail.pull_request.base_ref;
    let merge_state = d.detail.pull_request.merge_state_status.to_uppercase();
    let behind = merge_state == "BEHIND";
    let conflicting = d.mergeability == "conflicting";
    let clean = d.mergeability == "mergeable";
    let summary = if busy {
        "Updating…".to_string()
    } else if behind {
        format!("Behind {base}")
    } else {
        "Up to date".into()
    };
    PullBranch {
        look: if conflicting {
            look(
                "exclamationmark.triangle",
                format!("Conflicts with {base}"),
                ForgeTone::Danger,
            )
        } else if clean {
            look(
                "checkmark.circle",
                format!("No conflicts with {base}"),
                ForgeTone::Success,
            )
        } else {
            look("arrow.branch", "Branch", ForgeTone::Muted)
        },
        value: (!conflicting && (!clean || behind || busy)).then(|| summary.clone()),
        spoken: format!("Branch, {summary}"),
        can_resolve: conflicting && (behind || d.state == "open"),
        can_update: behind,
    }
}

fn stack(d: &MobilePullRequest, stale: bool) -> Option<PullStack> {
    let stack = d.stack.as_ref()?;
    let number = d.detail.pull_request.number;
    let at = stack.layers.iter().position(|l| l.number == number)? + 1;
    let total = stack.layers.len();
    let value = format!("{at} of {total}");
    Some(PullStack {
        spoken: if stale {
            format!("Stack, {value}, showing saved stack")
        } else {
            format!("Stack, {value}")
        },
        value,
        layers: stack
            .layers
            .iter()
            .enumerate()
            .map(|(i, l)| {
                let status = pull_status(l.state.clone(), l.is_draft);
                let is_current = l.number == number;
                PullStackLayer {
                    number: l.number,
                    title: l.title.clone().unwrap_or_else(|| l.head_branch.clone()),
                    detail: format!("#{} · {} of {total}", l.number, i + 1),
                    value: if is_current {
                        "Current".into()
                    } else {
                        status.label.clone()
                    },
                    is_current,
                    status,
                }
            })
            .collect(),
        note: format!(
            "Base: {}. Open a layer to review it or merge the stack through that layer.",
            stack.base
        ),
    })
}

const METHODS: [(&str, &str); 3] = [
    ("squash", "Squash and merge"),
    ("merge", "Create a merge commit"),
    ("rebase", "Rebase and merge"),
];

/// Connection, then the stack, then the rights.
fn blocked(d: &MobilePullRequest, input: &PullDetailInput) -> Option<&'static str> {
    if !input.connected {
        return Some("Reconnect to merge.");
    }
    match &d.stack {
        None if d.stack_error.is_some() => {
            return Some("Couldn't check stack membership. Refresh before merging.");
        }
        Some(s) => {
            let number = d.detail.pull_request.number;
            let Some(at) = s.layers.iter().position(|l| l.number == number) else {
                return Some("This pull request is no longer in the stack. Refresh it.");
            };
            let open =
                |l: &crate::logic::git::PullRequestStackLayer| l.state.eq_ignore_ascii_case("open");
            if !s.layers[..=at].iter().any(open) {
                return Some("There are no open layers to merge through this pull request.");
            }
        }
        None => {}
    }
    if d.detail.rights.write == Some(false) {
        return Some("Your account cannot merge this pull request.");
    }
    (!input.can_write).then_some(NO_SCOPE)
}

fn merge(d: &MobilePullRequest, input: &PullDetailInput) -> PullMerge {
    let pr = &d.detail.pull_request;
    let (n, method) = (pr.number, input.method.as_str());
    let title = METHODS
        .iter()
        .find(|(id, _)| *id == method)
        .map_or("Merge unavailable", |(_, t)| t);
    // The layers up to this one: merging it merges them all.
    let layers: Vec<u64> = d
        .stack
        .as_ref()
        .and_then(|s| {
            let at = s.layers.iter().position(|l| l.number == n)?;
            Some(s.layers[..=at].iter().map(|l| l.number).collect())
        })
        .unwrap_or_default();
    let label = match layers.len() {
        0 | 1 => title.to_string(),
        k => {
            let title = METHODS.iter().find(|(id, _)| *id == method);
            let title = title.map_or(METHODS[0].1, |(_, t)| t);
            format!("{title} stack ({k})")
        }
    };
    let queued = d.merge_queue_position.is_some();
    let auto_on = d.auto_merge_enabled == Some(true) || queued;
    // A state in the place of the merge: label, symbol, what a tap does.
    let state: Option<(String, &str, Option<PullAction>)> = match d.state.as_str() {
        "closed" => Some((
            "Reopen pull request".into(),
            "arrow.uturn.backward.circle",
            Some(PullAction::Reopen),
        )),
        "open" if pr.is_draft => Some((
            "Mark ready for review".into(),
            "eye",
            Some(PullAction::Ready),
        )),
        "merged" => Some(("Merged".into(), "arrow.triangle.merge", None)),
        _ => {
            if let Some(p) = d.merge_queue_position {
                Some((format!("Queued (#{p}, waiting)"), "clock", None))
            } else if d.mergeability == "conflicting" {
                Some((
                    "Resolve conflicts to merge".into(),
                    "exclamationmark.triangle",
                    None,
                ))
            } else if auto_on {
                let label = match &d.auto_merge_method {
                    Some(m) => format!("Auto-merge pending ({m})"),
                    None => "Auto-merge pending".into(),
                };
                Some((label, "clock", None))
            } else {
                None
            }
        }
    };
    let reason = blocked(d, input);
    let can_merge = input.connected && !input.busy && state.is_none() && reason.is_none();
    let action = state.as_ref().and_then(|s| s.2);
    let named = state.as_ref().map_or(label.clone(), |s| s.0.clone());
    let auto = (input.connected && d.state == "open" && !pr.is_draft).then_some(match auto_on {
        _ if queued => PullAutoMerge::LeaveQueue,
        true => PullAutoMerge::Disable,
        false => PullAutoMerge::Enable,
    });
    PullMerge {
        label: if input.busy {
            "Working…".into()
        } else if !input.connected {
            "Reconnect to merge".into()
        } else {
            named.clone()
        },
        spoken: named,
        symbol: state
            .as_ref()
            .map_or("arrow.triangle.merge", |s| s.1)
            .into(),
        enabled: can_merge || (action.is_some() && input.connected && !input.busy),
        prominent: state.is_none() || action.is_some(),
        has_options: !matches!(d.state.as_str(), "closed" | "merged"),
        methods: if queued {
            vec![]
        } else {
            filter_options(&METHODS, method)
        },
        methods_enabled: can_merge || auto_on,
        auto,
        reason: (input.connected && state.is_none())
            .then_some(reason)
            .flatten()
            .map(Into::into),
        can_retry_stack: d.stack_error.is_some(),
        question: if layers.len() > 1 {
            let path: Vec<String> = layers.iter().map(|l| format!("#{l}")).collect();
            ForgeQuestion {
                title: format!("Merge {} stack layers?", layers.len()),
                text: format!(
                    "Merge {} into {} using {method}. Layers above #{n} stay open.",
                    path.join(" → "),
                    d.stack.as_ref().map_or("", |s| &s.base)
                ),
                button: label,
            }
        } else {
            ForgeQuestion {
                title: "Merge pull request?".into(),
                text: format!("Merge #{n} into {} using {method}.", pr.base_ref),
                button: label,
            }
        },
        action,
        auto_question: auto.map(|a| {
            let stop =
                "Stop the provider from automatically merging this pull request.".to_string();
            let (title, text, button) = match a {
                PullAutoMerge::Enable => (
                    "Enable auto-merge?",
                    format!(
                        "Merge #{n} using {method} when its requirements are met. This may \
                         happen immediately."
                    ),
                    "Enable auto-merge",
                ),
                PullAutoMerge::Disable => ("Disable auto-merge?", stop, "Disable auto-merge"),
                PullAutoMerge::LeaveQueue => ("Remove from queue?", stop, "Remove from queue"),
            };
            ForgeQuestion {
                title: title.into(),
                text,
                button: button.into(),
            }
        }),
    }
}

fn status_actions(status: PullStatus) -> Vec<PullActionItem> {
    let item = |action, label: &str| PullActionItem {
        action,
        label: label.into(),
    };
    let close = item(PullAction::Close, "Close pull request");
    match status {
        PullStatus::Draft => vec![item(PullAction::Ready, "Mark ready for review"), close],
        PullStatus::Open => vec![item(PullAction::ConvertToDraft, "Convert to draft"), close],
        PullStatus::Closed => vec![item(PullAction::Reopen, "Reopen pull request")],
        PullStatus::Merged => vec![item(PullAction::Revert, "Create revert pull request")],
    }
}

#[uniffi::export]
pub fn pull_detail_view(input: PullDetailInput) -> Result<PullDetailView, LogicError> {
    let d = crate::logic::git::mobile_pull_request(input.json.clone())?;
    let pr = &d.detail.pull_request;
    let status = pull_status(d.state.clone(), pr.is_draft);
    let body = trim(&pr.body);
    let age = short_age(&pr.updated_at, input.now_ms);
    let is_open = d.state == "open";
    Ok(PullDetailView {
        actions: status_actions(status.status),
        status,
        is_open,
        is_private: d
            .visibility
            .as_deref()
            .is_some_and(|v| v.eq_ignore_ascii_case("private")),
        files: counted(pr.changed_files as usize, "file", "files"),
        author: match pr.author.as_str() {
            "" | "unknown" => "Unknown author".into(),
            a => a.into(),
        },
        updated: (!age.is_empty()).then(|| format!("Updated {age} ago")),
        labels: d.labels.clone(),
        description: (!body.is_empty()).then(|| pr.body.clone()),
        long_description: count(&pr.body) > 600,
        checks: checks(&d),
        reviewers: reviewers(&pr.reviewers),
        branch: branch(&d, input.busy),
        stack: stack(&d, input.stale),
        merge: merge(&d, &input),
        delete_branch: (!is_open).then(|| ForgeQuestion {
            title: "Delete branch".into(),
            text: format!(
                "Delete {} from {}? Local branches and worktrees are not changed.",
                pr.head_ref, d.repository
            ),
            button: "Delete branch".into(),
        }),
        detail: d,
    })
}

/// The first row of the checks, before the detail came.
#[uniffi::export]
pub fn pull_checks_placeholder(checks_state: Option<String>) -> PullBadge {
    match checks_state.as_deref() {
        Some("passing") => look("checkmark.circle", "Checks completed", ForgeTone::Success),
        Some("failing") => look(
            "exclamationmark.circle",
            "Checks failing",
            ForgeTone::Danger,
        ),
        Some("pending") => look("clock", "Checks running", ForgeTone::Muted),
        _ => look("clock", "Checks", ForgeTone::Muted),
    }
}

/// What an agent is asked about a pull request.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PullPrompt {
    Work,
    Ask,
    Explain,
    Feedback,
    Conflicts,
    Watch,
    FixChecks,
}

/// The draft of the thread: the request, then the address. Nothing is sent.
#[uniffi::export]
pub fn pull_prompt(prompt: PullPrompt, number: u64, title: String, url: String) -> String {
    let n = number;
    let request = match prompt {
        PullPrompt::Work => format!("Work on #{n}: {title}"),
        PullPrompt::Ask => format!("Ask about #{n}"),
        PullPrompt::Explain => format!("Explain this pull request: #{n}"),
        PullPrompt::Feedback => format!("Address the review feedback on #{n}"),
        PullPrompt::Conflicts => format!("Resolve the merge conflicts on #{n}"),
        PullPrompt::Watch => format!("Watch pull request #{n} and report changes"),
        PullPrompt::FixChecks => format!("Fix the failing checks on #{n}"),
    };
    format!("{request}\n{url}")
}

/// The page of the same repository for another number, or of a commit of the pull request.
#[uniffi::export]
pub fn pull_url_for_commit(url: String, number: u64, sha: String) -> String {
    url.replace(&format!("/pull/{number}"), &format!("/commit/{sha}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::git::PullRequestStack;
    use serde_json::{Value, json};

    fn detail(change: impl Fn(&mut Value)) -> String {
        let mut d = json!({ "number": 12, "title": "Add", "state": "OPEN", "body": "Text",
            "author": "ann", "head_ref": "topic", "base_ref": "main",
            "url": "https://github.com/a/app/pull/12", "is_draft": false, "review_decision": null,
            "additions": 3, "deletions": 1, "changed_files": 1, "created_at": "",
            "updated_at": "2026-03-01T12:00:00Z", "merged_at": null, "closed_at": null,
            "mergeable": "MERGEABLE", "merge_state_status": "CLEAN", "labels": [],
            "reviewers": [], "checks": [], "comments": [], "files": [], "timeline": [],
            "checkout_command": "", "head_oid": "abc", "auto_merge_method": null,
            "viewer_permission": "ADMIN" });
        let phone = json!({ "project_id": "p", "host": "github.com",
            "repository": "a/app", "mergeability": "mergeable", "mobile_checks": [],
            "stack": null, "viewer": "me", "visibility": "public", "head_sha": "abc",
            "maintainer_can_modify": true, "auto_merge_enabled": false,
            "merge_queue_position": null, "workflow_approvals_required": 0,
            "label_colors": {}, "stack_error": null });
        if let (Some(d), Some(phone)) = (d.as_object_mut(), phone.as_object()) {
            d.extend(phone.clone());
        }
        change(&mut d);
        d.to_string()
    }

    fn view(change: impl Fn(&mut Value)) -> PullDetailView {
        with(change, |_| {})
    }

    fn with(change: impl Fn(&mut Value), set: impl Fn(&mut PullDetailInput)) -> PullDetailView {
        let mut input = PullDetailInput {
            json: detail(change),
            method: "squash".into(),
            busy: false,
            connected: true,
            can_write: true,
            stale: false,
            now_ms: 0,
        };
        set(&mut input);
        pull_detail_view(input).unwrap()
    }

    fn check(status: &str, url: &str) -> Value {
        json!({ "name": status, "status": status, "description": null, "url": url })
    }

    #[test]
    fn check_lines() {
        let of = |all: &[&str]| {
            let list: Vec<Value> = all.iter().map(|s| check(s, "")).collect();
            let c = view(|d| d["mobile_checks"] = json!(list)).checks;
            (c.look.label, c.value.unwrap_or_default(), c.spoken)
        };
        let line = |a: &str, b: &str, c: &str| (a.to_string(), b.to_string(), c.to_string());
        assert_eq!(
            of(&["success", "failure"]),
            line("1 check failing", "1 of 2", "Checks, 1 check failing")
        );
        assert_eq!(
            of(&["action-required", "success"]),
            line(
                "Checks need attention",
                "1 awaiting action",
                "Checks, 1 needs attention"
            )
        );
        assert_eq!(
            of(&["pending"]),
            line("Checks running", "1 pending", "Checks, 1 pending")
        );
        assert_eq!(
            of(&["success"]),
            line("All checks passed", "1 of 1", "Checks, 1 of 1 passed")
        );
        assert_eq!(
            of(&["skipped"]),
            line("Checks completed", "0 of 1", "Checks, 1 completed")
        );
        assert_eq!(
            of(&[]),
            line("No checks reported", "", "Checks, No checks reported")
        );
        let c = view(|d| {
            d["workflow_approvals_required"] = json!(2);
            d["mobile_checks"] = json!([
                check("success", ""),
                check("action-required", "https://x/actions/runs/77/job/1"),
                check("action-required", "https://x/actions/runs/5"),
                check("failure", "")
            ]);
        })
        .checks;
        assert_eq!(c.approval_runs, [5, 77]);
        assert_eq!(c.approvals.as_deref(), Some("2 waiting for approval"));
        assert!(c.can_fix);
        assert_eq!(c.rows[0].look.label, "Failed");
        assert_eq!(c.rows[3].look.label, "Passed");
    }

    #[test]
    fn reviewer_lines() {
        let of = |all: Value| view(move |d| d["reviewers"] = all.clone()).reviewers;
        let r = of(
            json!([{ "login": "ann", "state": "APPROVED", "outdated": true },
            { "login": "bob", "state": "PENDING" }, { "login": "x", "state": "DISMISSED" }]),
        );
        assert_eq!(r.look.label, "Approved by ann");
        assert_eq!(r.value.as_deref(), Some("2"));
        assert_eq!(r.requested, ["bob"]);
        assert_eq!(r.rows[0].spoken, "ann, Approved before the latest commit");
        assert_eq!(r.rows[1].spoken, "bob, Review requested");
        let r = of(json!([{ "login": "", "state": "CHANGES_REQUESTED" },
            { "login": "a", "state": "APPROVED" }]));
        assert_eq!(r.look.label, "Changes requested");
        assert_eq!(r.rows[0].name, "Unknown reviewer");
        assert_eq!(of(json!([])).value, None);
    }

    #[test]
    fn branch_lines() {
        let b = view(|_| {}).branch;
        assert_eq!(
            (b.look.label.as_str(), b.value),
            ("No conflicts with main", None)
        );
        let b = view(|d| d["merge_state_status"] = json!("BEHIND")).branch;
        assert_eq!(b.value.as_deref(), Some("Behind main"));
        assert!(b.can_update && !b.can_resolve);
        let b = view(|d| d["mergeability"] = json!("conflicting")).branch;
        assert!(b.can_resolve && b.value.is_none());
        let b = view(|d| d["mergeability"] = json!("unknown")).branch;
        assert_eq!(b.value.as_deref(), Some("Up to date"));
    }

    #[test]
    fn merge_button() {
        let m = view(|_| {}).merge;
        assert_eq!((m.label.as_str(), m.enabled), ("Squash and merge", true));
        assert_eq!(m.question.text, "Merge #12 into main using squash.");
        assert_eq!(m.auto, Some(PullAutoMerge::Enable));
        let state = |change: fn(&mut Value)| {
            let m = view(change).merge;
            (m.label, m.enabled, m.has_options, m.prominent)
        };
        let is = |label: &str, a, b, c| (label.to_string(), a, b, c);
        assert_eq!(
            state(|d| d["state"] = json!("CLOSED")),
            is("Reopen pull request", true, false, true)
        );
        assert_eq!(
            state(|d| d["is_draft"] = json!(true)),
            is("Mark ready for review", true, true, true)
        );
        assert_eq!(
            state(|d| d["state"] = json!("MERGED")),
            is("Merged", false, false, false)
        );
        assert_eq!(
            state(|d| d["merge_queue_position"] = json!(3)),
            is("Queued (#3, waiting)", false, true, false)
        );
        assert_eq!(
            state(|d| d["mergeability"] = json!("conflicting")),
            is("Resolve conflicts to merge", false, true, false)
        );
        assert_eq!(
            state(|d| {
                d["auto_merge_enabled"] = json!(true);
                d["auto_merge_method"] = json!("rebase");
            }),
            is("Auto-merge pending (rebase)", false, true, false)
        );
        let queue = view(|d| d["merge_queue_position"] = json!(1)).merge;
        assert_eq!(queue.auto, Some(PullAutoMerge::LeaveQueue));
        assert!(queue.methods.is_empty());
        assert_eq!(queue.auto_question.unwrap().title, "Remove from queue?");
    }

    #[test]
    fn why_not_merge() {
        let reason = |change: fn(&mut Value)| view(change).merge.reason.unwrap_or_default();
        assert_eq!(
            reason(|d| d["viewer_permission"] = json!("READ")),
            "Your account cannot merge this pull request."
        );
        assert_eq!(
            reason(|d| d["stack_error"] = json!("x")),
            "Couldn't check stack membership. Refresh before merging."
        );
        assert_eq!(
            reason(|d| d["stack"] = json!({ "base": "main", "layers": [] })),
            "This pull request is no longer in the stack. Refresh it."
        );
        assert_eq!(
            with(|_| {}, |i| i.can_write = false)
                .merge
                .reason
                .as_deref(),
            Some(NO_SCOPE)
        );
        let offline = with(|_| {}, |i| i.connected = false).merge;
        assert_eq!(offline.label, "Reconnect to merge");
        assert_eq!((offline.reason, offline.enabled), (None, false));
        assert_eq!(with(|_| {}, |i| i.busy = true).merge.label, "Working…");
    }

    #[test]
    fn stacks() {
        let layer = |n: u64, state: &str| {
            json!({ "number": n, "title": null, "is_draft": false,
            "head_branch": format!("b{n}"), "state": state })
        };
        let change = |d: &mut Value| {
            d["stack"] = json!({ "base": "main",
                "layers": [layer(11, "open"), layer(12, "open"), layer(13, "closed")] })
        };
        let v = with(change, |i| i.stale = true);
        let s = v.stack.unwrap();
        assert_eq!(s.spoken, "Stack, 2 of 3, showing saved stack");
        assert_eq!(s.layers[1].value, "Current");
        assert_eq!(s.layers[2].value, "Closed");
        assert_eq!(s.layers[0].title, "b11");
        assert_eq!(v.merge.label, "Squash and merge stack (2)");
        assert_eq!(v.merge.question.title, "Merge 2 stack layers?");
        assert_eq!(
            v.merge.question.text,
            "Merge #11 → #12 into main using squash. Layers above #12 stay open."
        );
        let _: Option<PullRequestStack> = v.detail.stack;
    }

    #[test]
    fn prompts_and_head() {
        let v = view(|d| d["author"] = json!("unknown"));
        assert_eq!(
            (v.author.as_str(), v.files.as_str()),
            ("Unknown author", "1 file")
        );
        assert!(v.delete_branch.is_none());
        let closed = view(|d| d["state"] = json!("CLOSED"));
        assert_eq!(
            closed.delete_branch.unwrap().text,
            "Delete topic from a/app? Local branches and worktrees are not changed."
        );
        assert_eq!(
            pull_prompt(PullPrompt::Work, 1, "T".into(), "u".into()),
            "Work on #1: T\nu"
        );
        assert_eq!(
            pull_url_for_commit("https://x/pull/1".into(), 1, "ab".into()),
            "https://x/commit/ab"
        );
    }
}
