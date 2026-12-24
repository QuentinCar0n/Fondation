//! Issues of every project: the list with its filters and saved views, and the page of an issue
//! (`MobileMiscIssues.swift`).

use std::collections::{BTreeSet, HashSet};
use std::sync::LazyLock;

use regex::Regex;
use serde::{Deserialize, Serialize};

use super::pull_list::{FilterOption, ForgePaging, ListErrors, list_errors};
use super::{ForgeTone, hex_color};
use crate::logic::dates::iso_ms;
use crate::logic::error::LogicError;
use crate::logic::git::{ActivityIssue, ForgeComment, ForgeIssue};
use crate::logic::plan::{CallPlan, counted, read};
use crate::logic::swift_text::{count, trim};
use crate::logic::text::format::relative_age;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase", default)]
pub struct IssueFilters {
    /// open, closed or all.
    pub state: String,
    /// all, assigned, authored or mentioned.
    pub involvement: String,
    pub project_id: Option<String>,
    pub labels: Vec<String>,
    pub assignee: Option<String>,
    /// updated or created.
    pub sort: String,
}

impl Default for IssueFilters {
    fn default() -> Self {
        Self {
            state: "open".into(),
            involvement: "all".into(),
            project_id: None,
            labels: vec![],
            assignee: None,
            sort: "updated".into(),
        }
    }
}

#[uniffi::export]
pub fn default_issue_filters() -> IssueFilters {
    IssueFilters::default()
}

/// Filters of "Issues Assigned to Me".
#[uniffi::export]
pub fn my_issue_filters() -> IssueFilters {
    IssueFilters {
        involvement: "assigned".into(),
        ..Default::default()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum IssueFilterKind {
    State,
    Involvement,
    Sort,
}

const STATES: [(&str, &str); 3] = [
    ("open", "Open"),
    ("closed", "Closed"),
    ("all", "All states"),
];
const INVOLVEMENTS: [(&str, &str); 4] = [
    ("all", "Everyone"),
    ("assigned", "Assigned to you"),
    ("authored", "Opened by you"),
    ("mentioned", "Mentioning you"),
];
const SORTS: [(&str, &str); 2] = [("updated", "Recently updated"), ("created", "Newest")];

#[uniffi::export]
pub fn issue_filter_options(filters: IssueFilters, kind: IssueFilterKind) -> Vec<FilterOption> {
    match kind {
        IssueFilterKind::State => super::filter_options(&STATES, &filters.state),
        IssueFilterKind::Involvement => super::filter_options(&INVOLVEMENTS, &filters.involvement),
        IssueFilterKind::Sort => super::filter_options(&SORTS, &filters.sort),
    }
}

/// Titles of the chips. A chip is on when its filter is not the default.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct IssueFilterTitles {
    pub customized: bool,
    pub state: String,
    pub involvement: String,
    pub sort: String,
    pub labels: String,
    pub assignee: String,
}

#[uniffi::export]
pub fn issue_filter_titles(filters: IssueFilters) -> IssueFilterTitles {
    let title = |all: &[(&str, &str)], id: &str| {
        let found = all.iter().find(|(i, _)| *i == id);
        found.map_or(id, |(_, t)| t).to_string()
    };
    IssueFilterTitles {
        customized: filters != IssueFilters::default(),
        state: title(&STATES, &filters.state),
        involvement: title(&INVOLVEMENTS, &filters.involvement),
        sort: title(&SORTS, &filters.sort),
        labels: match filters.labels.as_slice() {
            [] => "Labels".into(),
            [one] => one.clone(),
            many => format!("Labels {}", many.len()),
        },
        assignee: filters.assignee.unwrap_or_else(|| "Assignee".into()),
    }
}

/// Icon and color of a state. Closed as done is violet, for another reason gray.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct IssueStatusLook {
    pub is_open: bool,
    /// Open or Closed.
    pub label: String,
    /// SF Symbol of the Apple app.
    pub symbol: String,
    pub tone: ForgeTone,
}

#[uniffi::export]
pub fn issue_status(state: String, reason: Option<String>) -> IssueStatusLook {
    let other = reason
        .map(|r| r.to_lowercase())
        .is_some_and(|r| !r.is_empty() && r != "completed");
    let is_open = state.eq_ignore_ascii_case("open");
    let (label, symbol, tone) = match () {
        _ if is_open => ("Open", "smallcircle.filled.circle", ForgeTone::Success),
        _ if other => ("Closed", "slash.circle", ForgeTone::Muted),
        _ => ("Closed", "checkmark.circle", ForgeTone::Merged),
    };
    IssueStatusLook {
        is_open,
        label: label.into(),
        symbol: symbol.into(),
        tone,
    }
}

fn author(login: &str) -> String {
    match login {
        "" | "unknown" => "Unknown author".into(),
        a => a.into(),
    }
}

fn age(at: &str, now_ms: i64) -> String {
    iso_ms(at)
        .map(|at| relative_age(at, now_ms))
        .unwrap_or_default()
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct IssueListRow {
    pub issue: ActivityIssue,
    pub status: IssueStatusLook,
    /// "App #12".
    pub place: String,
    pub age: String,
    /// The first two labels.
    pub labels: Vec<String>,
    pub more_labels: u32,
    pub spoken: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct IssueListView {
    pub rows: Vec<IssueListRow>,
    /// Issues the machine sent.
    pub loaded: u32,
    pub errors: ListErrors,
    pub tracker_readable: bool,
    /// Of the loaded issues, sorted.
    pub labels: Vec<String>,
    pub assignees: Vec<String>,
}

pub(super) fn contains(text: &str, query: &str) -> bool {
    query.is_empty() || text.to_lowercase().contains(&query.to_lowercase())
}

fn matches(i: &ActivityIssue, f: &IssueFilters, viewer: Option<&str>, query: &str) -> bool {
    let has = |all: &[String], wanted: &String| {
        let wanted = wanted.to_lowercase();
        all.iter().any(|x| x.to_lowercase() == wanted)
    };
    f.project_id.as_ref().is_none_or(|p| *p == i.project_id)
        && (f.state == "all" || i.state.eq_ignore_ascii_case(&f.state))
        && f.labels.iter().all(|l| has(&i.labels, l))
        && f.assignee.as_ref().is_none_or(|a| has(&i.assignees, a))
        && match f.involvement.as_str() {
            "assigned" => viewer.is_some_and(|v| i.assignees.iter().any(|a| a == v)),
            "authored" => viewer == Some(i.author.as_str()),
            "mentioned" => i.mentions_viewer,
            _ => true,
        }
        && (query.is_empty()
            || i.title.to_lowercase().contains(query)
            || format!("#{}", i.number).contains(query))
}

/// `json`: the answer of `ActivityListKind::Issues`.
#[uniffi::export]
pub fn issue_list_view(
    json: String,
    filters: IssueFilters,
    query: String,
    now_ms: i64,
) -> Result<IssueListView, LogicError> {
    let list = crate::logic::git::activity_issues(json)?;
    let mut seen = HashSet::new();
    let all: Vec<ActivityIssue> = list
        .items
        .into_iter()
        .filter(|i| seen.insert(i.key.clone()))
        .collect();
    let sorted = |of: fn(&ActivityIssue) -> &Vec<String>| {
        let set: BTreeSet<&String> = all.iter().flat_map(of).collect();
        set.into_iter().cloned().collect::<Vec<_>>()
    };
    let (labels, assignees) = (sorted(|i| &i.labels), sorted(|i| &i.assignees));
    let loaded = all.len() as u32;
    let query = trim(&query).to_lowercase();
    let viewer = list.info.viewer.as_deref();
    let mut rows: Vec<ActivityIssue> = all
        .into_iter()
        .filter(|i| matches(i, &filters, viewer, &query))
        .collect();
    if filters.sort == "created" {
        rows.sort_by_key(|i| std::cmp::Reverse(i.number));
    } else {
        rows.sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
    }
    let row = |i: ActivityIssue| {
        let status = issue_status(i.state.clone(), None);
        let mut spoken = vec![
            format!("Issue #{}", i.number),
            i.title.clone(),
            status.label.clone(),
            format!("by {}", author(&i.author)),
        ];
        spoken.extend(i.labels.iter().cloned());
        IssueListRow {
            place: format!("{} #{}", i.project_name, i.number),
            age: age(&i.updated_at, now_ms),
            labels: i.labels.iter().take(2).cloned().collect(),
            more_labels: i.labels.len().saturating_sub(2) as u32,
            spoken: spoken.join(", "),
            status,
            issue: i,
        }
    };
    Ok(IssueListView {
        rows: rows.into_iter().map(row).collect(),
        loaded,
        tracker_readable: list.info.tracker_readable != Some(false),
        errors: list_errors(
            list.info
                .errors
                .into_iter()
                .map(|e| (e.project_name, e.message)),
        ),
        labels,
        assignees,
    })
}

#[uniffi::export]
pub fn issue_paging() -> ForgePaging {
    ForgePaging {
        page: 50,
        ahead: 8,
        in_menu: 0,
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct SavedIssueView {
    pub id: String,
    pub name: String,
    pub filters: IssueFilters,
}

/// The setting `mobile.issue.savedViews`. A value that cannot be read is an empty list.
#[uniffi::export]
pub fn saved_issue_views(setting: String) -> Vec<SavedIssueView> {
    read(&setting).unwrap_or_default()
}

#[uniffi::export]
pub fn saved_issue_views_setting(views: Vec<SavedIssueView>) -> String {
    serde_json::to_string(&views).unwrap_or_else(|_| "[]".into())
}

#[uniffi::export]
pub fn new_saved_issue_view(name: String, filters: IssueFilters) -> SavedIssueView {
    SavedIssueView {
        id: uuid::Uuid::new_v4().to_string(),
        name: trim(&name).into(),
        filters,
    }
}

/// Why this name cannot be given; none when it can. `id`: the view renamed.
#[uniffi::export]
pub fn saved_issue_view_problem(
    views: Vec<SavedIssueView>,
    name: String,
    id: Option<String>,
) -> Option<String> {
    let name = trim(&name);
    let lower = name.to_lowercase();
    let taken = views
        .iter()
        .any(|v| Some(&v.id) != id.as_ref() && v.name.to_lowercase() == lower);
    let problem = match () {
        _ if name.is_empty() => "Enter a name for this view.",
        _ if count(name) > 80 => "Use 80 characters or fewer.",
        _ if taken => "A view with this name already exists.",
        _ => return None,
    };
    Some(problem.into())
}

/// Reads of the page of an issue, besides `forge_action_plan` for the writes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum IssueCall {
    Detail,
    /// Comments before the `before` last ones.
    OlderComments {
        before: u32,
    },
    /// Who can be assigned. The labels: `forge_labels_plan`.
    Assignees,
    /// Threads linked to any issue.
    Links,
}

#[uniffi::export]
pub fn issue_plan(project_id: String, number: u64, call: IssueCall) -> CallPlan {
    let project = format!("/api/activity/projects/{project_id}");
    match call {
        IssueCall::Detail => CallPlan::get(format!("{project}/issues/{number}")),
        IssueCall::OlderComments { before } => {
            CallPlan::get(format!("{project}/issues/{number}/comments"))
                .query("before", before.to_string())
        }
        IssueCall::Assignees => CallPlan::get(format!("{project}/assignees")),
        IssueCall::Links => CallPlan::get("/api/thread-links").query("kind", "issue"),
    }
    .seconds(90)
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct IssueCommentRow {
    pub author: String,
    pub login: String,
    pub body: String,
    pub age: String,
    pub is_internal: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct IssueDetailView {
    pub issue: ForgeIssue,
    pub status: IssueStatusLook,
    pub author: String,
    /// "Opened 3d ago", "Closed 2h ago".
    pub when: String,
    /// "Activity · 3 comments".
    pub activity: String,
    /// The old ones first.
    pub comments: Vec<IssueCommentRow>,
    /// Older comments the machine still has.
    pub older_left: u64,
    /// In the place of the comments.
    pub no_comments: Option<String>,
    pub can_comment: bool,
    pub can_triage: bool,
    /// The tracker tells an internal note from an answer to the customer.
    pub has_audiences: bool,
}

/// A page of older comments.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct IssueCommentsPage {
    pub comments: Vec<ForgeComment>,
    /// How many are left before these.
    pub older: u64,
}

#[uniffi::export]
pub fn issue_comments_page(json: String) -> Result<IssueCommentsPage, LogicError> {
    read(&json)
}

/// `older`: the comments "Load older comments" read, the old ones first; `older_left`: what the
/// last of these answers said, none before the first.
#[uniffi::export]
pub fn issue_detail_view(
    json: String,
    older: Vec<ForgeComment>,
    older_left: Option<u64>,
    now_ms: i64,
) -> Result<IssueDetailView, LogicError> {
    let issue = crate::logic::git::forge_issue(json)?;
    let left = older_left.or(issue.older_comments).unwrap_or(0);
    let ago = |at: &str| match age(at, now_ms).as_str() {
        "" => String::new(),
        "now" => " now".into(),
        a => format!(" {a} ago"),
    };
    let row = |c: &ForgeComment| IssueCommentRow {
        author: author(&c.author),
        login: c.author.clone(),
        body: c.body.clone(),
        age: age(&c.created_at, now_ms),
        is_internal: c.is_internal,
    };
    let comments: Vec<IssueCommentRow> = older.iter().chain(&issue.comments).map(row).collect();
    let total = comments.len() + left as usize;
    let audiences = issue.comment_audiences.clone().unwrap_or_default();
    let has = |a: &str| audiences.iter().any(|x| x == a);
    Ok(IssueDetailView {
        status: issue_status(issue.state.clone(), issue.state_reason.clone()),
        author: author(&issue.author),
        when: match &issue.closed_at {
            Some(at) => format!("Closed{}", ago(at)),
            None => format!("Opened{}", ago(&issue.created_at)),
        },
        activity: match total {
            0 => "Activity".into(),
            n => format!("Activity · {}", counted(n, "comment", "comments")),
        },
        no_comments: if issue.comments_unavailable == Some(true) {
            Some("Comments could not be loaded.".into())
        } else if comments.is_empty() {
            Some("Nothing has happened here yet.".into())
        } else {
            None
        },
        comments,
        older_left: left,
        can_comment: issue.viewer_can_comment != Some(false),
        can_triage: issue.viewer_can_triage != Some(false),
        has_audiences: has("internal") && has("public"),
        issue,
    })
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct IssuePullRequest {
    pub number: u64,
    pub title: String,
    /// "#12 · closes".
    pub detail: String,
    pub spoken: String,
}

/// Pull requests of the project that name the issue in their title. `json`: the answer of
/// `ActivityListKind::PullRequests`, state all, limit 50.
#[uniffi::export]
pub fn issue_pull_requests(
    json: String,
    project_id: String,
    number: u64,
) -> Result<Vec<IssuePullRequest>, LogicError> {
    static CLOSES: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"(?i)\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\s*:?\s+#(\d+)\b").unwrap()
    });
    let named = format!("#{number}");
    let row = |p: crate::logic::git::ActivityPullRequest| {
        let closes = CLOSES.captures_iter(&p.title).any(|m| m[1] == named[1..]);
        let state = p.state.to_lowercase();
        let state = match state.as_str() {
            "merged" => "Merged",
            "closed" => "Closed",
            _ => "Open",
        };
        let end = if closes { ", closes" } else { "" };
        IssuePullRequest {
            detail: format!("#{}{}", p.number, if closes { " · closes" } else { "" }),
            spoken: format!("{state} pull request {}, {}{end}", p.number, p.title),
            number: p.number,
            title: p.title,
        }
    };
    Ok(crate::logic::git::activity_pull_requests(json)?
        .items
        .into_iter()
        .filter(|p| p.project_id == project_id && p.title.contains(&named))
        .map(row)
        .collect())
}

/// What the page knows of a thread.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct IssueThread {
    pub id: String,
    pub project_id: String,
    pub title: String,
    pub archived: bool,
}

/// Threads of the issue: linked by hand, or named "#12 ...". `links_json`: `IssueCall::Links`.
#[uniffi::export]
pub fn issue_threads(
    threads: Vec<IssueThread>,
    links_json: Option<String>,
    project_id: String,
    number: u64,
    url: String,
) -> Vec<IssueThread> {
    #[derive(Deserialize)]
    struct Link {
        thread_id: String,
        url: String,
        number: Option<u64>,
    }
    let links: Vec<Link> = links_json.and_then(|j| read(&j).ok()).unwrap_or_default();
    let start = format!("#{number} ");
    threads
        .into_iter()
        .filter(|t| {
            let mine = t.project_id == project_id;
            (mine && t.title.starts_with(&start))
                || links.iter().any(|l| {
                    l.thread_id == t.id && (l.url == url || (mine && l.number == Some(number)))
                })
        })
        .collect()
}

/// A color of a label, none when it cannot be read.
#[uniffi::export]
pub fn forge_label_color(hex: String) -> Option<u32> {
    hex_color(&hex)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn list() -> String {
        let issue = |n: u64, state: &str, by: &str, to: &[&str], labels: &[&str]| {
            json!({ "project_id": if n == 3 { "q" } else { "p" }, "project_name": "App",
                "number": n, "title": format!("Bug {n}"), "state": state, "author": by,
                "labels": labels, "url": format!("https://x/issues/{n}"),
                "updated_at": format!("2026-03-0{}T00:00:00Z", 9 - n), "assignees": to,
                "mentions_viewer": n == 2 })
        };
        json!({ "items": [issue(1, "OPEN", "me", &[], &["a", "b", "c"]),
            issue(2, "OPEN", "", &["Me", "ann"], &["B"]), issue(3, "CLOSED", "x", &["me"], &[]),
            issue(1, "OPEN", "me", &[], &[])],
            "errors": [], "projects_scanned": 2, "gh_available": true, "viewer": "me",
            "tracker_readable": false })
        .to_string()
    }

    #[test]
    fn filters() {
        let get = |query: &str, change: fn(&mut IssueFilters)| {
            let mut f = IssueFilters {
                state: "all".into(),
                ..Default::default()
            };
            change(&mut f);
            let v = issue_list_view(list(), f, query.into(), 0).unwrap();
            v.rows.iter().map(|r| r.issue.number).collect::<Vec<_>>()
        };
        assert_eq!(get("", |_| {}), [1, 2, 3]);
        assert_eq!(get("", |f| f.sort = "created".into()), [3, 2, 1]);
        assert_eq!(get("", |f| f.state = "closed".into()), [3]);
        assert_eq!(get("", |f| f.involvement = "assigned".into()), [3]);
        assert_eq!(get("", |f| f.involvement = "authored".into()), [1]);
        assert_eq!(get("", |f| f.involvement = "mentioned".into()), [2]);
        assert_eq!(get("", |f| f.assignee = Some("me".into())), [2, 3]);
        assert_eq!(get("", |f| f.labels = vec!["b".into()]), [1, 2]);
        assert_eq!(get("", |f| f.project_id = Some("q".into())), [3]);
        assert_eq!(get(" #2", |_| {}), [2]);
        let v = issue_list_view(list(), IssueFilters::default(), "".into(), 0).unwrap();
        assert_eq!((v.loaded, v.tracker_readable), (3, false));
        assert_eq!(v.assignees, ["Me", "ann", "me"]);
        assert_eq!(v.rows[0].more_labels, 1);
        assert_eq!(
            v.rows[1].spoken,
            "Issue #2, Bug 2, Open, by Unknown author, B"
        );
    }

    #[test]
    fn chips_and_views() {
        let mut f = my_issue_filters();
        f.labels = vec!["bug".into()];
        let t = issue_filter_titles(f.clone());
        assert!(t.customized);
        assert_eq!(
            (
                t.involvement.as_str(),
                t.labels.as_str(),
                t.assignee.as_str()
            ),
            ("Assigned to you", "bug", "Assignee")
        );
        let v = new_saved_issue_view(" Mine ".into(), f);
        assert_eq!(
            saved_issue_views(saved_issue_views_setting(vec![v.clone()])),
            std::slice::from_ref(&v)
        );
        let problem = |name: &str, id: Option<&str>| {
            saved_issue_view_problem(vec![v.clone()], name.into(), id.map(Into::into))
        };
        assert!(problem(" ", None).unwrap().starts_with("Enter"));
        assert!(problem("mine", None).unwrap().contains("already exists"));
        assert_eq!(problem("mine", Some(&v.id)), None);
        assert!(problem(&"x".repeat(81), None).unwrap().contains("80"));
    }

    #[test]
    fn detail() {
        let comment = |a: &str, internal: bool| {
            json!({ "author": a, "body": "Hi", "created_at": "2026-03-01T00:00:00Z", "url": null,
                "internal": internal })
        };
        let mut d = json!({ "number": 4, "title": "T", "state": "CLOSED",
            "state_reason": "NOT_PLANNED", "body": "", "author": "", "url": "u", "labels": [],
            "assignees": [], "created_at": "2026-03-01T00:00:00Z", "updated_at": "",
            "comments": [comment("ann", true)], "viewer_can_triage": false,
            "viewer_can_comment": null, "comment_audiences": ["internal", "public"],
            "comments_unavailable": null, "older_comments": 2,
            "closed_at": "2026-03-02T00:00:00Z" });
        let now = iso_ms("2026-03-02T05:00:00Z").unwrap();
        let v = issue_detail_view(d.to_string(), vec![], None, now).unwrap();
        assert_eq!(
            (v.when.as_str(), v.author.as_str()),
            ("Closed 5h ago", "Unknown author")
        );
        assert_eq!(v.status.symbol, "slash.circle");
        assert_eq!(v.activity, "Activity · 3 comments");
        assert!(v.has_audiences && v.can_comment && !v.can_triage);
        assert!(v.comments[0].is_internal && v.no_comments.is_none());
        let old: ForgeComment = serde_json::from_value(comment("bob", false)).unwrap();
        let v = issue_detail_view(d.to_string(), vec![old], Some(1), now).unwrap();
        assert_eq!((v.comments[0].author.as_str(), v.older_left), ("bob", 1));
        d["comments"] = json!([]);
        d["older_comments"] = json!(0);
        d["closed_at"] = json!(null);
        let v = issue_detail_view(d.to_string(), vec![], None, now).unwrap();
        assert_eq!(
            (v.activity.as_str(), v.when.as_str()),
            ("Activity", "Opened 1d ago")
        );
        assert_eq!(
            v.no_comments.as_deref(),
            Some("Nothing has happened here yet.")
        );
    }

    #[test]
    fn links_of_an_issue() {
        let pr = |n: u64, title: &str| {
            json!({ "project_id": "p", "project_name": "App", "number": n, "title": title,
                "state": "OPEN", "author": "a", "head_ref": "h", "base_ref": "m", "url": "u",
                "is_draft": false, "review_decision": null, "additions": 0, "deletions": 0,
                "updated_at": "", "labels": [], "checks": "", "review_requests": [] })
        };
        let json = json!({ "items": [pr(1, "Fixes: #4 at last"), pr(2, "See #4"), pr(3, "Other")],
            "errors": [], "projects_scanned": 1, "gh_available": true, "viewer": null,
            "tracker_readable": null })
        .to_string();
        let got = issue_pull_requests(json, "p".into(), 4).unwrap();
        assert_eq!(got.len(), 2);
        assert_eq!(got[0].detail, "#1 · closes");
        assert_eq!(got[1].spoken, "Open pull request 2, See #4");
        let thread = |id: &str, project: &str, title: &str| IssueThread {
            id: id.into(),
            project_id: project.into(),
            title: title.into(),
            archived: false,
        };
        let got = issue_threads(
            vec![
                thread("a", "p", "#4 fix it"),
                thread("b", "q", "Linked by address"),
                thread("c", "q", "Same number elsewhere"),
                thread("d", "p", "Linked by number"),
            ],
            Some(
                r#"[{"thread_id":"b","url":"u","number":4},{"thread_id":"c","url":"z","number":4},
                {"thread_id":"d","url":"z","number":4}]"#
                    .into(),
            ),
            "p".into(),
            4,
            "u".into(),
        );
        let ids: Vec<_> = got.iter().map(|t| t.id.as_str()).collect();
        assert_eq!(ids, ["a", "b", "d"]);
    }
}
