//! The pull request panel of a thread: which ones it lists, watched and dismissed ones, and the
//! texts of the page (`SurfaceViews.swift`, `PullRequestsSurfaceView`).

use std::collections::{HashMap, HashSet};

use fondation_protocol::{IssueSummary, PullRequestDetail, PullRequestSummary};
use serde::Deserialize;

use crate::logic::error::LogicError;
use crate::logic::plan::read;
use crate::logic::swift;
use crate::logic::swift_text::prefix;

/// Color role of an icon: the theme gives the first two, the third is `0xA074C4`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ForgeTint {
    Added,
    Removed,
    Merged,
}

pub(crate) fn pull_request_icon(state: &str, is_draft: bool) -> (&'static str, ForgeTint) {
    match state.to_uppercase().as_str() {
        "MERGED" => ("arrow.triangle.merge", ForgeTint::Merged),
        "CLOSED" => ("xmark.circle", ForgeTint::Removed),
        _ if is_draft => ("circle.dashed", ForgeTint::Added),
        _ => ("arrow.triangle.pull", ForgeTint::Added),
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullRequestRow {
    pub number: u64,
    pub title: String,
    pub author: String,
    pub head_ref: String,
    pub base_ref: String,
    pub url: String,
    pub additions: u32,
    pub deletions: u32,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    pub tint: ForgeTint,
    pub is_open: bool,
    pub approved: bool,
    /// The day of the last change, `2026-12-23`.
    pub updated_day: String,
    /// Linked by hand: it can be unlinked.
    pub linked_by_hand: bool,
    pub watched: bool,
    /// Watched, and changed since it was opened last.
    pub has_update: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct IssueRow {
    pub number: u64,
    pub title: String,
    pub author: String,
    pub url: String,
    pub symbol: String,
    pub tint: ForgeTint,
    /// Three at most.
    pub labels: Vec<String>,
    pub updated_day: String,
    /// Linked to this thread: it can be unlinked.
    pub linked: bool,
}

/// The lists as the machine sent them, and what the device keeps, as JSON.
#[derive(Debug, Clone, Default, uniffi::Record)]
pub struct PullRequestPanelInput {
    /// `GET /api/projects/<id>/prs`.
    pub pull_requests_json: String,
    /// `GET /api/projects/<id>/issues`.
    pub issues_json: String,
    /// The details of the ones linked by hand (setting `fondation.linkedPRs.<thread>`), read one
    /// by one with `GET /api/projects/<id>/prs/<n>`; leave out the ones that failed.
    pub linked_details_json: Vec<String>,
    /// Setting `fondation.dismissedPRs.<thread>`.
    pub dismissed: Vec<u64>,
    /// Setting `fondation.watchedPRs.<project>`.
    pub watched: HashMap<String, String>,
    /// Setting `fondation.linkedIssues.<thread>`.
    pub linked_issues: Vec<u64>,
    /// Branch of the thread, else the one of the checkout.
    pub branch: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullRequestPanel {
    pub pull_requests: Vec<PullRequestRow>,
    /// Those linked to the thread, else every one of the repository.
    pub issues: Vec<IssueRow>,
    /// The pull request of the branch, else the first of the repository.
    pub current: Option<u64>,
    /// "2 open · 5 linked".
    pub footer: String,
    /// "3 dismissed · Restore", none when nothing is hidden.
    pub restore: Option<String>,
    /// While something is watched: read the lists again after this time.
    pub refresh_after_ms: Option<u64>,
}

fn signature(pr: &PullRequestSummary) -> String {
    format!("{}|{}", pr.state, pr.updated_at)
}

/// The lists of the panel. A list that cannot be read counts as empty.
#[uniffi::export]
pub fn pull_request_panel(input: PullRequestPanelInput) -> PullRequestPanel {
    let listed: Vec<PullRequestSummary> =
        serde_json::from_str(&input.pull_requests_json).unwrap_or_default();
    let issues: Vec<IssueSummary> = serde_json::from_str(&input.issues_json).unwrap_or_default();
    let by_hand: Vec<PullRequestSummary> = input
        .linked_details_json
        .iter()
        .filter_map(|d| serde_json::from_str::<PullRequestDetail>(d).ok())
        .map(|d| d.summary)
        .collect();

    let current = listed
        .iter()
        .find(|p| Some(&p.head_ref) == input.branch.as_ref())
        .or(listed.first())
        .map(|p| p.number);
    let manual: HashSet<u64> = by_hand.iter().map(|p| p.number).collect();
    let known: HashSet<u64> = listed.iter().map(|p| p.number).collect();
    let row = |p: &PullRequestSummary| {
        let (symbol, tint) = pull_request_icon(&p.state, p.is_draft);
        let seen = input.watched.get(&p.number.to_string());
        PullRequestRow {
            number: p.number,
            title: p.title.clone(),
            author: p.author.clone(),
            head_ref: p.head_ref.clone(),
            base_ref: p.base_ref.clone(),
            url: p.url.clone(),
            additions: p.additions,
            deletions: p.deletions,
            symbol: symbol.into(),
            tint,
            is_open: p.state.to_uppercase() == "OPEN",
            approved: is_approved(p.review_decision.as_deref()),
            updated_day: prefix(&p.updated_at, 10).into(),
            linked_by_hand: manual.contains(&p.number),
            watched: seen.is_some(),
            has_update: seen.is_some_and(|s| *s != signature(p)),
        }
    };
    let pull_requests: Vec<PullRequestRow> = by_hand
        .iter()
        .filter(|p| !known.contains(&p.number))
        .chain(&listed)
        .filter(|p| !input.dismissed.contains(&p.number))
        .map(row)
        .collect();

    let is_linked = |i: &&IssueSummary| input.linked_issues.contains(&i.number);
    let any_linked = issues.iter().any(|i| is_linked(&i));
    let issues = issues
        .iter()
        .filter(|i| !any_linked || is_linked(i))
        .map(|i| {
            let open = i.state.to_uppercase() == "OPEN";
            IssueRow {
                number: i.number,
                title: i.title.clone(),
                author: i.author.clone(),
                url: i.url.clone(),
                symbol: if open {
                    "smallcircle.filled.circle"
                } else {
                    "checkmark.circle"
                }
                .into(),
                tint: if open {
                    ForgeTint::Added
                } else {
                    ForgeTint::Merged
                },
                labels: i.labels.iter().take(3).cloned().collect(),
                updated_day: prefix(&i.updated_at, 10).into(),
                linked: is_linked(&i),
            }
        })
        .collect();

    let open = pull_requests.iter().filter(|p| p.is_open).count();
    let dismissed: HashSet<u64> = input.dismissed.iter().copied().collect();
    PullRequestPanel {
        footer: format!("{open} open · {} linked", pull_requests.len()),
        restore: (!dismissed.is_empty())
            .then(|| format!("{} dismissed · Restore", dismissed.len())),
        refresh_after_ms: (!input.watched.is_empty()).then_some(60_000),
        pull_requests,
        issues,
        current,
    }
}

fn is_approved(decision: Option<&str>) -> bool {
    decision.is_some_and(|d| d.to_uppercase() == "APPROVED")
}

/// The setting `fondation.watchedPRs.<project>` after "Watch for changes" (`watch` true), "Stop
/// watching" (false), or opening the pull request (none: only a watched one is marked as seen).
#[uniffi::export]
pub fn watch_pull_request(
    watched: HashMap<String, String>,
    detail_or_summary_json: String,
    watch: Option<bool>,
) -> Result<HashMap<String, String>, LogicError> {
    #[derive(Deserialize)]
    #[serde(untagged)]
    enum Any {
        Detail { summary: PullRequestSummary },
        Summary(PullRequestSummary),
    }
    let pr = match read(&detail_or_summary_json)? {
        Any::Detail { summary } => summary,
        Any::Summary(s) => s,
    };
    let mut watched = watched;
    let key = pr.number.to_string();
    if watch.unwrap_or(watched.contains_key(&key)) {
        watched.insert(key, signature(&pr));
    } else {
        watched.remove(&key);
    }
    Ok(watched)
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum PullRequestLink {
    /// Read it, and add the number to the setting if it is there.
    Number { number: u64 },
    /// Keep the dialog open with this text.
    Invalid { message: String },
}

/// The field of "Link pull request": `123`, `#123` or an address with `/pull/123`.
#[uniffi::export]
pub fn parse_pull_request_link(text: String) -> PullRequestLink {
    let s = swift::trim(&text);
    let number = match s.split_once("/pull/") {
        Some((_, rest)) => {
            let digits = rest.find(|c| !swift::is_number(c)).unwrap_or(rest.len());
            rest[..digits].parse().ok()
        }
        None => s.strip_prefix('#').unwrap_or(s).parse().ok(),
    };
    match number {
        Some(number) => PullRequestLink::Number { number },
        None => PullRequestLink::Invalid {
            message: if s.is_empty() {
                "Paste a pull request URL or enter 123 / #123."
            } else {
                "Use a pull request URL, 123, or #123."
            }
            .into(),
        },
    }
}

/// The dialog's text when the repository has no such pull request.
#[uniffi::export]
pub fn pull_request_not_found(number: u64) -> String {
    format!("Pull request #{number} was not found in this repository.")
}

/// A check of a pull request.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullRequestCheck {
    pub name: String,
    pub passed: bool,
    /// None: the row opens nothing.
    pub url: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullRequestComment {
    pub author: String,
    /// Markdown.
    pub body: String,
    pub created_at: String,
}

/// The page of a pull request in the panel, texts ready.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullRequestPage {
    pub summary: PullRequestRow,
    /// Repository, "owner/name".
    pub repository: String,
    pub reviewers: String,
    pub labels: String,
    /// Markdown.
    pub description: String,
    pub all_checks_passed: bool,
    pub checks: Vec<PullRequestCheck>,
    pub comments: Vec<PullRequestComment>,
    /// "No activity yet" when there is neither a comment nor a check.
    pub empty_timeline: Option<String>,
    pub checkout_command: String,
    /// "15 changed lines (+12 -3)".
    pub changed_lines: String,
    pub files_url: String,
    /// The head to send back with a merge (`GitAction::MergePullRequest`).
    pub head_sha: Option<String>,
}

/// `repoName`: owner and name from an address of github.com.
fn repository_name(url: &str, project_name: Option<&str>) -> String {
    let parts: Vec<&str> = url.split('/').filter(|p| !p.is_empty()).collect();
    let host = parts.iter().position(|p| p.contains("github.com"));
    match host.and_then(|i| parts.get(i + 1).zip(parts.get(i + 2))) {
        Some((owner, name)) => format!("{owner}/{name}"),
        None => project_name.unwrap_or_default().into(),
    }
}

/// `GET /api/projects/<id>/prs/<n>` as a page.
#[uniffi::export]
pub fn pull_request_page(
    json: String,
    watched: HashMap<String, String>,
    project_name: Option<String>,
) -> Result<PullRequestPage, LogicError> {
    #[derive(Deserialize)]
    struct Detail {
        #[serde(flatten)]
        detail: PullRequestDetail,
        reviewers: Option<Vec<String>>,
        labels: Option<Vec<String>>,
    }
    let Detail {
        detail: d,
        reviewers,
        labels,
    } = read(&json)?;
    let s = &d.summary;
    let summary = pull_request_panel(PullRequestPanelInput {
        pull_requests_json: serde_json::json!([s]).to_string(),
        watched,
        ..Default::default()
    })
    .pull_requests
    .remove(0);
    let passed = |c: &Option<String>| c.as_deref().unwrap_or("").to_uppercase() == "SUCCESS";
    let or_none = |t: String| if t.is_empty() { "None".into() } else { t };
    let reviewers = reviewers.unwrap_or_default().join(", ");
    Ok(PullRequestPage {
        repository: repository_name(&s.url, project_name.as_deref()),
        reviewers: if reviewers.is_empty() {
            s.review_decision.clone().unwrap_or_else(|| "None".into())
        } else {
            reviewers
        },
        labels: or_none(labels.unwrap_or_default().join(", ")),
        description: if d.body.is_empty() {
            "_No description._".into()
        } else {
            d.body.clone()
        },
        all_checks_passed: !d.checks.is_empty() && d.checks.iter().all(|c| passed(&c.conclusion)),
        checks: d
            .checks
            .iter()
            .map(|c| PullRequestCheck {
                name: c.name.clone(),
                passed: passed(&c.conclusion),
                url: c.details_url.clone(),
            })
            .collect(),
        comments: d
            .comments
            .iter()
            .map(|c| PullRequestComment {
                author: c.author.clone(),
                body: c.body.clone(),
                created_at: c.created_at.clone(),
            })
            .collect(),
        empty_timeline: (d.comments.is_empty() && d.checks.is_empty())
            .then(|| "No activity yet".into()),
        checkout_command: format!("gh pr checkout {}", s.number),
        changed_lines: format!(
            "{} changed lines (+{} -{})",
            u64::from(s.additions) + u64::from(s.deletions),
            s.additions,
            s.deletions
        ),
        files_url: format!("{}/files", s.url),
        head_sha: d.head_sha.clone(),
        summary,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn pr(number: u64, state: &str, head: &str) -> serde_json::Value {
        json!({"number": number, "title": "T", "state": state, "author": "a", "head_ref": head,
            "base_ref": "main", "url": format!("https://github.com/o/r/pull/{number}"),
            "is_draft": number == 2, "review_decision": "approved", "additions": 12,
            "deletions": 3, "updated_at": "2026-12-23T10:00:00Z"})
    }
    fn input() -> PullRequestPanelInput {
        PullRequestPanelInput {
            pull_requests_json: json!([
                pr(1, "OPEN", "x"),
                pr(2, "open", "feature"),
                pr(3, "MERGED", "y")
            ])
            .to_string(),
            branch: Some("feature".into()),
            ..Default::default()
        }
    }

    #[test]
    fn the_panel_lists_linked_ones_first_without_the_dismissed() {
        let detail = |n| {
            json!({"summary": pr(n, "CLOSED", "z"), "body": "", "checks": [], "comments": []})
                .to_string()
        };
        let p = pull_request_panel(PullRequestPanelInput {
            linked_details_json: vec![detail(9), detail(1), "broken".into()],
            dismissed: vec![3],
            ..input()
        });
        let numbers: Vec<u64> = p.pull_requests.iter().map(|r| r.number).collect();
        assert_eq!(numbers, [9, 1, 2]);
        assert_eq!(p.current, Some(2));
        assert_eq!(p.footer, "2 open · 3 linked");
        assert_eq!(p.restore.as_deref(), Some("1 dismissed · Restore"));
        assert_eq!(p.refresh_after_ms, None);
        let hand: Vec<bool> = p.pull_requests.iter().map(|r| r.linked_by_hand).collect();
        assert_eq!(hand, [true, true, false]);
        let icons: Vec<(&str, ForgeTint)> = p
            .pull_requests
            .iter()
            .map(|r| (r.symbol.as_str(), r.tint))
            .collect();
        assert_eq!(
            icons,
            [
                ("xmark.circle", ForgeTint::Removed),
                ("arrow.triangle.pull", ForgeTint::Added),
                ("circle.dashed", ForgeTint::Added)
            ]
        );
        assert!(p.pull_requests[0].approved);
        assert_eq!(p.pull_requests[0].updated_day, "2026-12-23");
        let other = pull_request_panel(PullRequestPanelInput {
            branch: None,
            ..input()
        });
        assert_eq!(other.current, Some(1));
    }

    #[test]
    fn a_watched_one_says_when_it_changed() {
        let watched =
            watch_pull_request(HashMap::new(), pr(1, "OPEN", "x").to_string(), Some(true)).unwrap();
        assert_eq!(watched["1"], "OPEN|2026-12-23T10:00:00Z");
        let row = |watched: &HashMap<String, String>| {
            let p = pull_request_panel(PullRequestPanelInput {
                watched: watched.clone(),
                ..input()
            });
            assert_eq!(p.refresh_after_ms, (!watched.is_empty()).then_some(60_000));
            (p.pull_requests[0].watched, p.pull_requests[0].has_update)
        };
        assert_eq!(row(&watched), (true, false));
        let old = HashMap::from([("1".to_string(), "OPEN|before".to_string())]);
        assert_eq!(row(&old), (true, true));
        let seen = watch_pull_request(old, pr(1, "OPEN", "x").to_string(), None).unwrap();
        assert_eq!(seen, watched);
        // Opening one that is not watched changes nothing.
        let two = watch_pull_request(watched.clone(), pr(2, "OPEN", "x").to_string(), None);
        assert_eq!(two.unwrap(), watched);
        let stopped = watch_pull_request(watched, pr(1, "OPEN", "x").to_string(), Some(false));
        assert_eq!(row(&stopped.unwrap()), (false, false));
    }

    #[test]
    fn issues_are_the_linked_ones_or_all() {
        let issue = |n: u64, state: &str| {
            json!({"number": n, "title": "I", "state": state, "author": "a", "url": "u",
                "labels": ["1", "2", "3", "4"], "updated_at": "2026-12-23"})
        };
        let list = json!([issue(1, "OPEN"), issue(2, "CLOSED")]).to_string();
        let shown = |linked: Vec<u64>| {
            pull_request_panel(PullRequestPanelInput {
                issues_json: list.clone(),
                linked_issues: linked,
                ..Default::default()
            })
            .issues
        };
        assert_eq!(shown(vec![]).len(), 2);
        assert_eq!(shown(vec![7]).len(), 2);
        let one = shown(vec![2]);
        assert_eq!((one.len(), one[0].symbol.as_str()), (1, "checkmark.circle"));
        assert_eq!(one[0].labels.len(), 3);
    }

    #[test]
    fn the_link_field_takes_three_forms() {
        let parse = |s: &str| parse_pull_request_link(s.into());
        for s in ["123", " #123\n", "https://github.com/o/r/pull/123/files"] {
            assert_eq!(parse(s), PullRequestLink::Number { number: 123 }, "{s}");
        }
        let invalid = |s: &str| match parse(s) {
            PullRequestLink::Invalid { message } => message,
            other => panic!("{other:?}"),
        };
        assert!(invalid("  ").starts_with("Paste a pull request URL"));
        assert!(invalid("abc").starts_with("Use a pull request URL"));
        assert!(invalid("https://github.com/o/r/pull/x").starts_with("Use"));
    }

    #[test]
    fn the_page_has_its_texts() {
        let page = |checks: serde_json::Value, extra: serde_json::Value| {
            let mut d = json!({"summary": pr(4, "OPEN", "f"), "body": "", "checks": checks,
                "comments": [], "head_sha": "abc"});
            d.as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            pull_request_page(d.to_string(), HashMap::new(), Some("proj".into())).unwrap()
        };
        let p = page(json!([]), json!({}));
        assert_eq!(p.repository, "o/r");
        assert_eq!(
            (p.reviewers.as_str(), p.labels.as_str()),
            ("approved", "None")
        );
        assert_eq!(p.description, "_No description._");
        assert_eq!(p.empty_timeline.as_deref(), Some("No activity yet"));
        assert_eq!(p.changed_lines, "15 changed lines (+12 -3)");
        assert_eq!(p.checkout_command, "gh pr checkout 4");
        assert_eq!(p.head_sha.as_deref(), Some("abc"));
        assert!(!p.all_checks_passed);
        let check = |c: &str| json!({"name": "ci", "status": "completed", "conclusion": c, "details_url": null});
        let p = page(
            json!([check("success")]),
            json!({"reviewers": ["x", "y"], "labels": ["l"]}),
        );
        assert!(p.all_checks_passed && p.empty_timeline.is_none());
        assert_eq!((p.reviewers.as_str(), p.labels.as_str()), ("x, y", "l"));
        assert!(!page(json!([check("success"), check("failure")]), json!({})).all_checks_passed);
        assert_eq!(
            repository_name("https://gitlab.com/a/b", Some("proj")),
            "proj"
        );
    }
}
