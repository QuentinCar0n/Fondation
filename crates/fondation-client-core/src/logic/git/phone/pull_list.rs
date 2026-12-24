//! The list of pull requests of every project: filters, sort, saved views, and the texts of a row
//! (`MobilePRList.swift`, `MobilePRShared.swift`).

use std::collections::HashSet;

use serde::{Deserialize, Serialize};

use super::{ForgeTone, short_age};
use crate::logic::error::LogicError;
use crate::logic::git::{ForgeLabel, PullRequestList, PullRequestListEntry};
use crate::logic::plan::read;
use crate::logic::swift_text::{count, trim};

/// Rows of a page; the next one asks for so many more.
const PAGE: u32 = 30;
/// Rows from the end that ask for the next page.
const AHEAD: u32 = 8;
/// Labels and authors in a menu; the search shows them all.
const IN_MENU: usize = 60;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase", default)]
pub struct PullFilters {
    /// open, closed, merged or all: asked to the machine.
    pub state: String,
    /// all, reviewing or authored.
    pub involvement: String,
    pub labels: Vec<String>,
    /// "me", a login, or none.
    pub author: Option<String>,
    /// only or hide.
    pub draft: Option<String>,
    /// approved, changes-requested, review-required or none.
    pub review: Option<String>,
    /// passing or failing.
    pub checks: Option<String>,
    pub project_id: Option<String>,
    /// updated, created or oldest.
    pub sort: String,
}

impl Default for PullFilters {
    fn default() -> Self {
        Self {
            state: "open".into(),
            involvement: "all".into(),
            labels: vec![],
            author: None,
            draft: None,
            review: None,
            checks: None,
            project_id: None,
            sort: "updated".into(),
        }
    }
}

#[uniffi::export]
pub fn default_pull_filters() -> PullFilters {
    PullFilters::default()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PullFilterKind {
    State,
    Involvement,
    Draft,
    Review,
    Checks,
    Sort,
}

/// One choice of a filter. `id` "all" clears the optional filters.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FilterOption {
    pub id: String,
    pub title: String,
    pub selected: bool,
}

fn options(kind: PullFilterKind) -> &'static [(&'static str, &'static str)] {
    match kind {
        PullFilterKind::State => &[
            ("open", "Open"),
            ("closed", "Closed"),
            ("merged", "Merged"),
            ("all", "All states"),
        ],
        PullFilterKind::Involvement => &[
            ("all", "All pull requests"),
            ("reviewing", "Your review"),
            ("authored", "By you"),
        ],
        PullFilterKind::Draft => &[
            ("all", "All drafts"),
            ("only", "Drafts only"),
            ("hide", "Hide drafts"),
        ],
        PullFilterKind::Review => &[
            ("all", "All reviews"),
            ("approved", "Approved"),
            ("changes-requested", "Changes requested"),
            ("review-required", "Review required"),
            ("none", "No reviews"),
        ],
        PullFilterKind::Checks => &[
            ("all", "All checks"),
            ("passing", "Passing"),
            ("failing", "Failing"),
        ],
        PullFilterKind::Sort => &[
            ("updated", "Recently updated"),
            ("created", "Newest created"),
            ("oldest", "Oldest updated"),
        ],
    }
}

fn current(f: &PullFilters, kind: PullFilterKind) -> &str {
    match kind {
        PullFilterKind::State => &f.state,
        PullFilterKind::Involvement => &f.involvement,
        PullFilterKind::Sort => &f.sort,
        PullFilterKind::Draft => f.draft.as_deref().unwrap_or("all"),
        PullFilterKind::Review => f.review.as_deref().unwrap_or("all"),
        PullFilterKind::Checks => f.checks.as_deref().unwrap_or("all"),
    }
}

/// The choices of a filter, in menu order.
#[uniffi::export]
pub fn pull_filter_options(filters: PullFilters, kind: PullFilterKind) -> Vec<FilterOption> {
    let now = current(&filters, kind);
    super::filter_options(options(kind), now)
}

#[uniffi::export]
pub fn choose_pull_filter(filters: PullFilters, kind: PullFilterKind, id: String) -> PullFilters {
    let mut f = filters;
    let optional = (id != "all").then(|| id.clone());
    match kind {
        PullFilterKind::State => f.state = id,
        PullFilterKind::Involvement => f.involvement = id,
        PullFilterKind::Sort => f.sort = id,
        PullFilterKind::Draft => f.draft = optional,
        PullFilterKind::Review => f.review = optional,
        PullFilterKind::Checks => f.checks = optional,
    }
    f
}

/// Titles of the chips and of the menus of filters.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullFilterTitles {
    /// Filters that differ from the default; the sort does not count.
    pub count: u32,
    /// "Reset filters" has something to do.
    pub can_reset: bool,
    pub state: String,
    pub involvement: String,
    pub labels: String,
    pub author: String,
    pub drafts: String,
    pub reviews: String,
    pub checks: String,
    pub sort: String,
}

#[uniffi::export]
pub fn pull_filter_titles(filters: PullFilters) -> PullFilterTitles {
    let f = &filters;
    let title = |kind| {
        let id = current(f, kind);
        let found = options(kind).iter().find(|(i, _)| *i == id);
        found.map_or(id, |(_, t)| t).to_string()
    };
    let named = |kind, none: &str| match current(f, kind) {
        "all" => none.to_string(),
        _ => title(kind),
    };
    let count = [
        f.state != "open",
        f.involvement != "all",
        f.author.is_some(),
        f.draft.is_some(),
        f.review.is_some(),
        f.checks.is_some(),
        f.project_id.is_some(),
    ];
    let count = count.iter().filter(|on| **on).count() + f.labels.len();
    PullFilterTitles {
        count: count as u32,
        can_reset: count > 0 || f.sort != "updated",
        state: title(PullFilterKind::State),
        involvement: title(PullFilterKind::Involvement),
        labels: match f.labels.len() {
            0 => "Labels".into(),
            n => format!("Labels {n}"),
        },
        author: match f.author.as_deref() {
            None => "Author".into(),
            Some("me") => "By you".into(),
            Some(login) => login.into(),
        },
        drafts: named(PullFilterKind::Draft, "Drafts"),
        reviews: named(PullFilterKind::Review, "Reviews"),
        checks: match f.checks.as_deref() {
            None => "Checks".into(),
            Some(_) => format!("{} checks", title(PullFilterKind::Checks)),
        },
        sort: title(PullFilterKind::Sort),
    }
}

/// What a filter does to the labels: chosen, or taken out when it was.
#[uniffi::export]
pub fn toggle_filter_label(labels: Vec<String>, label: String) -> Vec<String> {
    let without: Vec<String> = labels
        .iter()
        .filter(|l| !l.eq_ignore_ascii_case(&label))
        .cloned()
        .collect();
    if without.len() < labels.len() {
        return without;
    }
    [labels, vec![label]].concat()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PullStatus {
    Open,
    Draft,
    Merged,
    Closed,
}

pub(super) fn status(state: &str, is_draft: bool) -> PullStatus {
    match state {
        "merged" => PullStatus::Merged,
        "closed" => PullStatus::Closed,
        "open" if is_draft => PullStatus::Draft,
        _ => PullStatus::Open,
    }
}

/// A status with its words and its color.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullStatusLook {
    pub status: PullStatus,
    pub label: String,
    pub tone: ForgeTone,
}

/// `state`: open, closed or merged.
#[uniffi::export]
pub fn pull_status(state: String, is_draft: bool) -> PullStatusLook {
    let status = status(&state, is_draft);
    let (label, tone) = match status {
        PullStatus::Open => ("Open", ForgeTone::Success),
        PullStatus::Draft => ("Draft", ForgeTone::Muted),
        PullStatus::Merged => ("Merged", ForgeTone::Merged),
        PullStatus::Closed => ("Closed", ForgeTone::Danger),
    };
    PullStatusLook {
        status,
        label: label.into(),
        tone,
    }
}

/// The small icon of the checks or of the review of a row, with its spoken name.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullBadge {
    /// SF Symbol of the Apple app.
    pub symbol: String,
    pub label: String,
    pub tone: ForgeTone,
}

fn badge(symbol: &str, label: &str, tone: ForgeTone) -> Option<PullBadge> {
    Some(PullBadge {
        symbol: symbol.into(),
        label: label.into(),
        tone,
    })
}

fn checks(state: Option<&str>) -> Option<PullBadge> {
    match state? {
        "passing" => badge("checkmark.circle", "Checks passing", ForgeTone::Success),
        "failing" => badge(
            "exclamationmark.circle",
            "Checks failing",
            ForgeTone::Danger,
        ),
        "pending" => badge("clock", "Checks pending", ForgeTone::Warning),
        _ => None,
    }
}

fn review(decision: Option<&str>, requested: bool) -> Option<PullBadge> {
    if requested {
        return badge("eye", "Review requested", ForgeTone::Warning);
    }
    match decision? {
        "approved" => badge("checkmark", "Approved", ForgeTone::Success),
        "changes-requested" => badge("plusminus", "Changes requested", ForgeTone::Danger),
        "review-required" => badge("bubble.left", "Review required", ForgeTone::Muted),
        _ => None,
    }
}

/// What a long press offers, besides open, share and copy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PullAction {
    RequestReview,
    Ready,
    ConvertToDraft,
    Close,
    Reopen,
    Revert,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullActionItem {
    pub action: PullAction,
    /// "Close pull request"; "Close merge request" on GitLab.
    pub label: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullRow {
    pub entry: PullRequestListEntry,
    pub status: PullStatusLook,
    /// Open, not a draft, and it cannot be merged as it is.
    pub conflicts: bool,
    pub is_private: bool,
    /// "2/3" of its stack.
    pub stack: Option<String>,
    pub age: String,
    pub checks: Option<PullBadge>,
    pub review: Option<PullBadge>,
    pub labels: Vec<ForgeLabel>,
    /// Labels that do not fit: "+2".
    pub more_labels: u32,
    /// "pull request" or "merge request".
    pub term: String,
    pub actions: Vec<PullActionItem>,
    pub spoken: String,
}

/// "merge request" on a GitLab host, else "pull request".
pub(super) fn term(host: &str) -> &'static str {
    if host.to_lowercase().contains("gitlab") {
        "merge request"
    } else {
        "pull request"
    }
}

fn row_actions(status: PullStatus, term: &str) -> Vec<PullActionItem> {
    let item = |action, label: String| PullActionItem { action, label };
    match status {
        PullStatus::Merged => vec![],
        PullStatus::Closed => vec![item(PullAction::Reopen, format!("Reopen {term}"))],
        PullStatus::Open | PullStatus::Draft => vec![
            item(PullAction::RequestReview, "Request review".into()),
            if status == PullStatus::Draft {
                item(PullAction::Ready, "Mark ready for review".into())
            } else {
                item(PullAction::ConvertToDraft, "Convert to draft".into())
            },
            item(PullAction::Close, format!("Close {term}")),
        ],
    }
}

/// Whether the action still makes sense for the state read again before it is sent.
#[uniffi::export]
pub fn pull_action_applies(action: PullAction, state: String, is_draft: bool) -> bool {
    let status = status(&state, is_draft);
    match action {
        PullAction::Ready => status == PullStatus::Draft,
        PullAction::ConvertToDraft => status == PullStatus::Open,
        PullAction::RequestReview | PullAction::Close => {
            matches!(status, PullStatus::Open | PullStatus::Draft)
        }
        PullAction::Reopen => status == PullStatus::Closed,
        PullAction::Revert => status == PullStatus::Merged,
    }
}

pub(super) fn pull_row(entry: PullRequestListEntry, now_ms: i64) -> PullRow {
    let look = pull_status(entry.state.clone(), entry.is_draft);
    let conflicting = entry.mergeability == "conflicting";
    let is_private = entry
        .visibility
        .as_deref()
        .is_some_and(|v| v.eq_ignore_ascii_case("private"));
    let checks = checks(entry.checks_state.as_deref());
    let review = review(
        entry.review_decision.as_deref(),
        entry.viewer_review_requested,
    );
    let author = entry.author.as_deref().unwrap_or("unknown author");
    let mut spoken = vec![
        format!("Pull request {}", entry.number),
        entry.title.clone(),
        look.label.clone(),
    ];
    if is_private {
        spoken.push("Private".into());
    }
    if conflicting {
        spoken.push(format!("conflicts with {}", entry.base_branch));
    }
    spoken.push(format!("by {author}"));
    spoken.extend(review.as_ref().map(|r| r.label.clone()));
    spoken.extend(checks.as_ref().map(|c| c.label.to_lowercase()));
    if let Some(s) = &entry.stack {
        spoken.push(format!("stack {} of {}", s.position, s.size));
    }
    spoken.extend(entry.labels.iter().map(|l| l.name.clone()));
    spoken.push(format!(
        "{} additions, {} deletions",
        entry.additions, entry.deletions
    ));
    let term = term(&entry.host);
    PullRow {
        conflicts: conflicting && look.status == PullStatus::Open,
        is_private,
        stack: entry
            .stack
            .as_ref()
            .map(|s| format!("{}/{}", s.position, s.size)),
        age: short_age(&entry.updated_at, now_ms),
        checks,
        review,
        labels: entry.labels.iter().take(2).cloned().collect(),
        more_labels: entry.labels.len().saturating_sub(2) as u32,
        term: term.into(),
        actions: row_actions(look.status, term),
        spoken: spoken.join(", "),
        status: look,
        entry,
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FilterProject {
    pub id: String,
    pub title: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ListError {
    pub project: String,
    pub message: String,
}

/// What could not be read, folded in one line; a project without a git remote is not a failure.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ListErrors {
    /// "3 projects couldn't load"; none when all is well.
    pub title: Option<String>,
    pub errors: Vec<ListError>,
}

pub(super) fn list_errors(all: impl Iterator<Item = (String, String)>) -> ListErrors {
    let errors: Vec<ListError> = all
        .filter(|(_, message)| {
            let m = message.to_lowercase();
            !m.contains("no git remotes found") && !m.contains("none of the git remotes configured")
        })
        .map(|(project, message)| ListError { project, message })
        .collect();
    ListErrors {
        title: match errors.as_slice() {
            [] => None,
            [one] => Some(format!("{} couldn't load", one.project)),
            many => Some(format!("{} projects couldn't load", many.len())),
        },
        errors,
    }
}

/// The list as it shows.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct PullListView {
    pub rows: Vec<PullRow>,
    /// Rows the machine sent, before the filters.
    pub loaded: u32,
    pub has_more: bool,
    pub viewer: Option<String>,
    pub errors: ListErrors,
    /// Logins and labels of the loaded rows, in order.
    pub authors: Vec<String>,
    pub labels: Vec<ForgeLabel>,
    pub projects: Vec<FilterProject>,
}

fn matches(e: &PullRequestListEntry, f: &PullFilters, viewer: Option<&str>, query: &str) -> bool {
    let author = e.author.as_deref();
    let mine = viewer.is_some() && author == viewer;
    let by_author = match f.author.as_deref() {
        None => true,
        Some("me") => mine,
        Some(login) => author.is_some_and(|a| a.to_lowercase() == login.to_lowercase()),
    };
    let has = |label: &String| {
        let label = label.to_lowercase();
        e.labels.iter().any(|l| l.name.to_lowercase() == label)
    };
    by_author
        && match f.involvement.as_str() {
            "reviewing" => e.viewer_review_requested,
            "authored" => mine,
            _ => true,
        }
        && f.labels.iter().all(has)
        && match f.draft.as_deref() {
            Some("only") => e.is_draft,
            Some("hide") => !e.is_draft,
            _ => true,
        }
        && match f.review.as_deref() {
            None => true,
            Some("none") => e.review_decision.is_none(),
            wanted => e.review_decision.as_deref() == wanted,
        }
        && (f.checks.is_none() || e.checks_state == f.checks)
        && f.project_id.as_ref().is_none_or(|p| *p == e.project_id)
        && (query.is_empty()
            || e.title.to_lowercase().contains(query)
            || format!("#{}", e.number).contains(query)
            || e.repository.to_lowercase().contains(query))
}

/// `json`: the answer of `MobileForgeCall::ListPullRequests`.
#[uniffi::export]
pub fn pull_list_view(
    json: String,
    filters: PullFilters,
    query: String,
    now_ms: i64,
) -> Result<PullListView, LogicError> {
    let list: PullRequestList = crate::logic::git::pull_request_list(json)?;
    let mut seen = HashSet::new();
    let items: Vec<PullRequestListEntry> = list
        .items
        .into_iter()
        .filter(|e| seen.insert((e.project_id.clone(), e.number)))
        .collect();
    let mut authors: Vec<String> = items.iter().filter_map(|e| e.author.clone()).collect();
    authors.sort();
    authors.dedup();
    let mut names = HashSet::new();
    let mut labels: Vec<ForgeLabel> = items
        .iter()
        .flat_map(|e| &e.labels)
        .filter(|l| names.insert(l.name.to_lowercase()))
        .cloned()
        .collect();
    labels.sort_by_key(|l| l.name.to_lowercase());
    let mut projects: Vec<FilterProject> = Vec::new();
    for e in &items {
        if !projects.iter().any(|p| p.id == e.project_id) {
            projects.push(FilterProject {
                id: e.project_id.clone(),
                title: e.project_title.clone(),
            });
        }
    }
    let loaded = items.len() as u32;
    let query = trim(&query).to_lowercase();
    let mut rows: Vec<PullRequestListEntry> = items
        .into_iter()
        .filter(|e| matches(e, &filters, list.viewer.as_deref(), &query))
        .collect();
    match filters.sort.as_str() {
        "created" => rows.sort_by(|a, b| b.created_at.cmp(&a.created_at)),
        "oldest" => rows.sort_by(|a, b| a.updated_at.cmp(&b.updated_at)),
        _ => rows.sort_by(|a, b| b.updated_at.cmp(&a.updated_at)),
    }
    Ok(PullListView {
        rows: rows.into_iter().map(|e| pull_row(e, now_ms)).collect(),
        loaded,
        has_more: list.has_more,
        viewer: list.viewer,
        errors: list_errors(
            list.errors
                .into_iter()
                .map(|e| (e.project_title, e.message)),
        ),
        authors,
        labels,
        projects,
    })
}

/// How the lists of the forge page.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct ForgePaging {
    pub page: u32,
    pub ahead: u32,
    pub in_menu: u32,
}

#[uniffi::export]
pub fn pull_paging() -> ForgePaging {
    ForgePaging {
        page: PAGE,
        ahead: AHEAD,
        in_menu: IN_MENU as u32,
    }
}

/// Whether the machine answered with a list it kept: ask again with `fresh`.
#[uniffi::export]
pub fn forge_list_is_stale(json: String) -> bool {
    #[derive(Deserialize)]
    struct Cache {
        status: String,
    }
    #[derive(Deserialize)]
    struct Answer {
        cache: Option<Cache>,
    }
    read::<Answer>(&json)
        .ok()
        .and_then(|a| a.cache)
        .is_some_and(|c| c.status == "stale")
}

/// Filters kept under a name.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct SavedPullView {
    pub id: String,
    pub name: String,
    pub filters: PullFilters,
}

/// The setting `mobile.pr.savedViews`. A value that cannot be read is an empty list.
#[uniffi::export]
pub fn saved_pull_views(setting: String) -> Vec<SavedPullView> {
    read(&setting).unwrap_or_default()
}

#[uniffi::export]
pub fn saved_pull_views_setting(views: Vec<SavedPullView>) -> String {
    serde_json::to_string(&views).unwrap_or_else(|_| "[]".into())
}

/// A new view; none for an empty name.
#[uniffi::export]
pub fn new_saved_pull_view(name: String, filters: PullFilters) -> Option<SavedPullView> {
    let name = trim(&name);
    (count(name) > 0).then(|| SavedPullView {
        id: uuid::Uuid::new_v4().to_string(),
        name: name.into(),
        filters,
    })
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use crate::logic::dates::iso_ms;
    use serde_json::{Value, json};

    pub fn entry(number: u64, change: impl Fn(&mut Value)) -> Value {
        let mut e = json!({ "project_id": "p", "project_title": "App", "host": "github.com",
            "repository": "a/app", "number": number, "title": format!("Change {number}"),
            "url": format!("https://github.com/a/app/pull/{number}"), "author": "me",
            "head_branch": "topic", "base_branch": "main", "state": "open", "is_draft": false,
            "mergeability": "mergeable", "additions": 3, "deletions": 1,
            "created_at": format!("2026-03-0{number}T00:00:00Z"),
            "updated_at": format!("2026-03-0{number}T12:00:00Z"),
            "viewer_review_requested": false, "labels": [], "review_decision": null,
            "checks_state": null, "visibility": null, "stack": null });
        change(&mut e);
        e
    }

    fn list(items: Vec<Value>) -> String {
        json!({ "items": items, "gh_available": true, "viewer": "me", "has_more": true,
            "cache": { "status": "stale", "age_ms": 5 },
            "errors": [{ "project_id": "q", "project_title": "Q", "message": "gh: no git remotes found" },
                { "project_id": "r", "project_title": "R", "message": "HTTP 502" }] })
        .to_string()
    }

    fn numbers(json: &str, query: &str, change: impl Fn(&mut PullFilters)) -> Vec<u64> {
        let mut f = PullFilters::default();
        change(&mut f);
        let view = pull_list_view(json.into(), f, query.into(), 0).unwrap();
        view.rows.iter().map(|r| r.entry.number).collect()
    }

    #[test]
    fn filters_and_sorts() {
        let json = list(vec![
            entry(1, |e| {
                e["author"] = json!("Ann");
                e["viewer_review_requested"] = json!(true);
                e["labels"] =
                    json!([{ "name": "Bug", "color": "d73a4a" }, { "name": "ui", "color": null }]);
                e["review_decision"] = json!("approved");
            }),
            entry(2, |e| {
                e["is_draft"] = json!(true);
                e["checks_state"] = json!("failing");
            }),
            entry(3, |e| {
                e["project_id"] = json!("z");
                e["project_title"] = json!("Zed");
            }),
            entry(2, |_| {}),
        ]);
        assert_eq!(numbers(&json, "", |_| {}), [3, 2, 1]);
        assert_eq!(numbers(&json, "", |f| f.sort = "oldest".into()), [1, 2, 3]);
        assert_eq!(
            numbers(&json, "", |f| f.involvement = "reviewing".into()),
            [1]
        );
        assert_eq!(numbers(&json, "", |f| f.author = Some("me".into())), [3, 2]);
        assert_eq!(numbers(&json, "", |f| f.author = Some("ann".into())), [1]);
        assert_eq!(
            numbers(&json, "", |f| f.labels = vec!["bug".into(), "UI".into()]),
            [1]
        );
        assert_eq!(numbers(&json, "", |f| f.draft = Some("only".into())), [2]);
        assert_eq!(
            numbers(&json, "", |f| f.review = Some("none".into())),
            [3, 2]
        );
        assert_eq!(
            numbers(&json, "", |f| f.checks = Some("failing".into())),
            [2]
        );
        assert_eq!(numbers(&json, "", |f| f.project_id = Some("z".into())), [3]);
        assert_eq!(numbers(&json, " #3 ", |_| {}), [3]);
        let view = pull_list_view(json.clone(), PullFilters::default(), "".into(), 0).unwrap();
        assert_eq!((view.loaded, view.has_more), (3, true));
        assert_eq!(view.errors.title.as_deref(), Some("R couldn't load"));
        assert_eq!(view.authors, ["Ann", "me"]);
        assert_eq!(view.labels.len(), 2);
        assert_eq!(view.projects[1].title, "Zed");
        assert!(forge_list_is_stale(json));
    }

    #[test]
    fn titles_of_the_chips() {
        let mut f = PullFilters::default();
        let t = pull_filter_titles(f.clone());
        assert_eq!((t.count, t.can_reset), (0, false));
        assert_eq!((t.state.as_str(), t.labels.as_str()), ("Open", "Labels"));
        f = choose_pull_filter(f, PullFilterKind::Checks, "passing".into());
        f = choose_pull_filter(f, PullFilterKind::Review, "none".into());
        f.labels = toggle_filter_label(f.labels, "bug".into());
        f.author = Some("me".into());
        let t = pull_filter_titles(f.clone());
        assert_eq!(t.count, 4);
        assert_eq!(t.checks, "Passing checks");
        assert_eq!(t.reviews, "No reviews");
        assert_eq!(
            (t.labels.as_str(), t.author.as_str()),
            ("Labels 1", "By you")
        );
        assert!(toggle_filter_label(f.labels.clone(), "BUG".into()).is_empty());
        f = choose_pull_filter(f, PullFilterKind::Checks, "all".into());
        assert_eq!(f.checks, None);
        let sorts = pull_filter_options(f, PullFilterKind::Sort);
        assert_eq!(sorts.iter().filter(|o| o.selected).count(), 1);
    }

    #[test]
    fn a_row() {
        let json = list(vec![entry(1, |e| {
            e["host"] = json!("gitlab.com");
            e["mergeability"] = json!("conflicting");
            e["visibility"] = json!("PRIVATE");
            e["checks_state"] = json!("pending");
            e["review_decision"] = json!("changes-requested");
            e["author"] = Value::Null;
            e["labels"] = json!([{ "name": "a" }, { "name": "b" }, { "name": "c" }]);
            e["stack"] = json!({ "number": 1, "position": 2, "size": 3, "base": "main" });
        })]);
        let now = iso_ms("2026-03-01T15:00:00Z").unwrap();
        let view = pull_list_view(json, PullFilters::default(), "".into(), now).unwrap();
        let r = &view.rows[0];
        assert!(r.conflicts && r.is_private);
        assert_eq!(
            (r.stack.as_deref(), r.age.as_str(), r.more_labels),
            (Some("2/3"), "3h", 1)
        );
        assert_eq!(
            r.spoken,
            "Pull request 1, Change 1, Open, Private, conflicts with main, by unknown author, \
             Changes requested, checks pending, stack 2 of 3, a, b, c, 3 additions, 1 deletions"
        );
        let labels: Vec<_> = r.actions.iter().map(|a| a.label.as_str()).collect();
        assert_eq!(
            labels,
            ["Request review", "Convert to draft", "Close merge request"]
        );
        assert!(!pull_action_applies(
            PullAction::Close,
            "merged".into(),
            false
        ));
        assert!(pull_action_applies(PullAction::Ready, "open".into(), true));
    }

    #[test]
    fn saved_views() {
        let swift = r#"[{"id":"1","name":"Mine","filters":{"state":"all","involvement":"authored","labels":["bug"],"sort":"created"}}]"#;
        let views = saved_pull_views(swift.into());
        assert_eq!(views[0].filters.involvement, "authored");
        assert_eq!(
            saved_pull_views(saved_pull_views_setting(views.clone())),
            views
        );
        assert!(saved_pull_views("nope".into()).is_empty());
        assert!(new_saved_pull_view("  ".into(), PullFilters::default()).is_none());
    }
}
