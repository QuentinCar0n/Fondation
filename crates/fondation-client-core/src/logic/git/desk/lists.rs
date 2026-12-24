//! The lists of pull requests and of issues of every project: search, filters, sort, saved views
//! (`ActivityPages.swift`). The state filter goes to the daemon, the others work on what is loaded.

use std::cmp::Reverse;
use std::collections::{BTreeSet, HashMap, HashSet};

use serde::{Deserialize, Serialize};

use crate::logic::dates::iso_ms;
use crate::logic::error::LogicError;
use crate::logic::git::{
    ActivityInfo, ActivityIssue, ActivityPullRequest, activity_issues, activity_pull_requests,
};
use crate::logic::swift_text::trim;

/// The words of a search, and its `label:` terms.
struct Query {
    words: Vec<String>,
    labels: Vec<String>,
}

impl Query {
    fn new(text: &str) -> Self {
        let mut q = Query {
            words: vec![],
            labels: vec![],
        };
        for t in text.split(' ').filter(|t| !t.is_empty()) {
            let t = t.to_lowercase();
            match t.strip_prefix("label:") {
                Some(l) => q.labels.push(l.into()),
                None => q.words.push(t),
            }
        }
        q
    }
    fn matches(&self, fields: &[&str], labels: &[String]) -> bool {
        let hay = fields.join(" ").to_lowercase();
        let has = |t: &String| labels.iter().any(|l| l.to_lowercase().contains(t));
        self.words.iter().all(|w| hay.contains(w)) && self.labels.iter().all(has)
    }
}

/// The settings `activity.pr.*`, as they are stored.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeskPullFilters {
    pub sort: String,
    pub author: String,
    pub draft: String,
    pub review: String,
    pub involvement: String,
    pub checks: String,
    pub label: String,
    pub project: String,
    pub provider: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeskPulls {
    /// Filtered and sorted.
    pub rows: Vec<ActivityPullRequest>,
    /// Rows the daemon gave: a full page means there may be more.
    pub loaded: u32,
    pub info: ActivityInfo,
    /// Choices of the filters: what is loaded, not the whole host.
    pub authors: Vec<String>,
    pub labels: Vec<String>,
}

fn distinct<'a>(all: impl Iterator<Item = &'a String>) -> Vec<String> {
    let set: BTreeSet<&String> = all.collect();
    set.into_iter().cloned().collect()
}

/// The last changed first; a date that cannot be read is the oldest.
fn newest(at: &str) -> Reverse<Option<i64>> {
    Reverse(iso_ms(at))
}

fn readiness(p: &ActivityPullRequest) -> u8 {
    match p.review_decision.as_deref() {
        _ if p.is_draft => 3,
        Some("APPROVED") => 0,
        Some("REVIEW_REQUIRED") | None | Some("") => 1,
        _ => 2,
    }
}

/// `json`: `activity_list_plan(PullRequests)`.
#[uniffi::export]
pub fn desk_pulls(
    json: String,
    filters: DeskPullFilters,
    query: String,
) -> Result<DeskPulls, LogicError> {
    let list = activity_pull_requests(json)?;
    let f = &filters;
    let viewer = list.info.viewer.as_ref();
    let query = Query::new(&query);
    let loaded = list.items.len() as u32;
    let authors = distinct(list.items.iter().map(|p| &p.author));
    let labels = distinct(list.items.iter().flat_map(|p| &p.labels));
    let mut seen = HashSet::new();
    let mut keep = |p: &ActivityPullRequest| {
        let mine = match f.involvement.as_str() {
            "reviewing" => viewer.is_some_and(|v| p.review_requests.contains(v)),
            "authored" => viewer == Some(&p.author),
            _ => true,
        };
        let review = p.review_decision.as_deref().unwrap_or("NONE");
        let number = format!("#{}", p.number);
        let words = [&p.title, &number, &p.author, &p.project_name, &p.head_ref];
        seen.insert(p.key.clone())
            && mine
            && matches!(f.provider.as_str(), "all" | "github")
            && (f.author == "anyone" || p.author == f.author)
            && (f.draft == "all" || (f.draft == "draft") == p.is_draft)
            && (f.review == "all" || review == f.review)
            && (f.checks == "all" || p.checks == f.checks)
            && (f.label == "any" || p.labels.contains(&f.label))
            && (f.project == "all" || p.project_id == f.project)
            && query.matches(&words.map(String::as_str), &p.labels)
    };
    let mut rows: Vec<ActivityPullRequest> = list.items.into_iter().filter(|p| keep(p)).collect();
    let size = |p: &ActivityPullRequest| u64::from(p.additions) + u64::from(p.deletions);
    match f.sort.as_str() {
        "readiness" => rows.sort_by_key(|p| (readiness(p), newest(&p.updated_at))),
        "blocked" => rows.sort_by_key(|p| {
            let waits = p.review_decision.as_deref() == Some("REVIEW_REQUIRED");
            (!waits, newest(&p.updated_at))
        }),
        "newest" => rows.sort_by_key(|p| Reverse(p.number)),
        "oldest" => rows.sort_by_key(|p| p.number),
        "largest" => rows.sort_by_key(|p| Reverse(size(p))),
        "smallest" => rows.sort_by_key(size),
        _ => rows.sort_by_key(|p| newest(&p.updated_at)),
    }
    Ok(DeskPulls {
        rows,
        loaded,
        info: list.info,
        authors,
        labels,
    })
}

/// The settings `activity.issues.*`, as they are stored. `hidden`: project ids with commas.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeskIssueFilters {
    pub sort: String,
    pub project: String,
    pub label: String,
    pub involvement: String,
    pub author: String,
    pub hidden: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeskIssues {
    pub rows: Vec<ActivityIssue>,
    pub loaded: u32,
    pub info: ActivityInfo,
    pub authors: Vec<String>,
    pub labels: Vec<String>,
    /// No project has a tracker that can be read.
    pub no_trackers: bool,
}

/// `json`: `activity_list_plan(Issues)`.
#[uniffi::export]
pub fn desk_issues(
    json: String,
    filters: DeskIssueFilters,
    query: String,
) -> Result<DeskIssues, LogicError> {
    let list = activity_issues(json)?;
    let f = &filters;
    let info = list.info;
    let viewer = info.viewer.as_ref();
    let query = Query::new(&query);
    let hidden: HashSet<&str> = f.hidden.split(',').filter(|p| !p.is_empty()).collect();
    let loaded = list.items.len() as u32;
    let authors = distinct(list.items.iter().map(|i| &i.author));
    let labels = distinct(list.items.iter().flat_map(|i| &i.labels));
    let all_failed = !info.errors.is_empty() && info.errors.len() as i64 >= info.projects_scanned;
    let no_trackers = !info.gh_available || (loaded == 0 && all_failed);
    let mut seen = HashSet::new();
    let mut keep = |i: &ActivityIssue| {
        let mine = match f.involvement.as_str() {
            "assigned" => viewer.is_some_and(|v| i.assignees.contains(v)),
            "authored" => viewer == Some(&i.author),
            "mentioned" => i.mentions_viewer,
            _ => true,
        };
        let number = format!("#{}", i.number);
        let words = [&i.title, &number, &i.author, &i.project_name];
        seen.insert(i.key.clone())
            && mine
            && !hidden.contains(i.project_id.as_str())
            && (f.project == "all" || i.project_id == f.project)
            && (f.label == "any" || i.labels.contains(&f.label))
            && (f.author == "anyone" || i.author == f.author)
            && query.matches(&words.map(String::as_str), &i.labels)
    };
    let mut rows: Vec<ActivityIssue> = list.items.into_iter().filter(|i| keep(i)).collect();
    match f.sort.as_str() {
        "newest" => rows.sort_by_key(|i| Reverse(i.number)),
        _ => rows.sort_by_key(|i| newest(&i.updated_at)),
    }
    Ok(DeskIssues {
        rows,
        loaded,
        info,
        authors,
        labels,
        no_trackers,
    })
}

/// The setting `activity.issues.hidden` once a project is hidden: sorted, with commas.
#[uniffi::export]
pub fn hide_issue_project(hidden: String, project_id: String) -> String {
    let all: BTreeSet<&str> = hidden
        .split(',')
        .chain([project_id.as_str()])
        .filter(|p| !p.is_empty())
        .collect();
    all.into_iter().collect::<Vec<_>>().join(",")
}

/// A set of filters with a name: an entry of `activity.pr.views` or `activity.issues.views`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct SavedListView {
    pub name: String,
    /// Setting (without its prefix) to value.
    pub values: HashMap<String, String>,
}

#[uniffi::export]
pub fn saved_list_views(setting: String) -> Vec<SavedListView> {
    serde_json::from_str(&setting).unwrap_or_default()
}

fn views_json(views: Vec<SavedListView>) -> String {
    serde_json::to_string(&views).unwrap_or_else(|_| "[]".into())
}

/// The setting with one more view at the end, in place of the one of the same name. A blank name
/// changes nothing.
#[uniffi::export]
pub fn save_list_view(setting: String, name: String, values: HashMap<String, String>) -> String {
    let name = trim(&name).to_string();
    if name.is_empty() {
        return setting;
    }
    let mut views = saved_list_views(setting);
    views.retain(|v| v.name != name);
    views.push(SavedListView { name, values });
    views_json(views)
}

#[uniffi::export]
pub fn delete_list_view(setting: String, name: String) -> String {
    let mut views = saved_list_views(setting);
    views.retain(|v| v.name != name);
    views_json(views)
}

/// The rows a sweep of "Close" marks: the open ones from the row it started on to the one under
/// the pointer. `open`: the keys of the open rows.
#[uniffi::export]
pub fn swept_pull_requests(
    keys: Vec<String>,
    open: Vec<String>,
    from_key: String,
    to_key: String,
) -> Vec<String> {
    let at = |key: &str| keys.iter().position(|k| k == key);
    let (Some(a), Some(b)) = (at(&from_key), at(&to_key)) else {
        return vec![];
    };
    keys[a.min(b)..=a.max(b)]
        .iter()
        .filter(|k| open.contains(k))
        .cloned()
        .collect()
}

/// Whether the address of a clicked link is this pull request: the list holds several
/// repositories, so the number alone is not enough.
#[uniffi::export]
pub fn same_pull_request(link: String, url: String) -> bool {
    fn plain(url: &str) -> String {
        let l = url.to_lowercase();
        let l = l.split(['#', '?']).next().unwrap_or("");
        let ends = ["/files", "/commits", "/checks", "/diffs", "/"];
        let cut = ends.iter().find_map(|end| l.strip_suffix(end));
        cut.unwrap_or(l).into()
    }
    plain(&link) == plain(&url)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    fn with(mut v: Value, extra: Value) -> Value {
        v.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        v
    }
    fn pr(n: u64, extra: Value) -> Value {
        with(
            json!({"project_id": "p", "project_name": "Shop", "number": n,
                "title": format!("Title {n}"), "state": "OPEN", "author": "ann", "head_ref": "h",
                "base_ref": "main", "url": "u", "is_draft": false, "review_decision": null,
                "additions": 1, "deletions": 0, "labels": [], "checks": "",
                "updated_at": format!("2026-03-0{n}T00:00:00Z"), "review_requests": []}),
            extra,
        )
    }
    fn list(items: &[Value]) -> String {
        json!({"items": items, "errors": [], "projects_scanned": 1, "gh_available": true,
            "viewer": "me"})
        .to_string()
    }
    fn filters() -> DeskPullFilters {
        let all = || "all".to_string();
        DeskPullFilters {
            sort: "oldest".into(),
            author: "anyone".into(),
            draft: all(),
            review: all(),
            involvement: all(),
            checks: all(),
            label: "any".into(),
            project: all(),
            provider: all(),
        }
    }
    fn numbers(items: &[Value], f: DeskPullFilters, q: &str) -> Vec<u64> {
        let l = desk_pulls(list(items), f, q.into()).unwrap();
        l.rows.iter().map(|r| r.number).collect()
    }

    #[test]
    fn pull_requests_are_sorted_seven_ways() {
        let items = [
            pr(
                1,
                json!({"review_decision": "CHANGES_REQUESTED", "additions": 9}),
            ),
            pr(2, json!({"review_decision": "APPROVED", "additions": 3})),
            pr(
                3,
                json!({"is_draft": true, "review_decision": "APPROVED", "additions": 5}),
            ),
            pr(4, json!({"review_decision": "REVIEW_REQUIRED"})),
            pr(5, json!({"additions": 4})),
        ];
        for (sort, order) in [
            ("readiness", [2, 5, 4, 1, 3]),
            ("blocked", [4, 5, 3, 2, 1]),
            ("updated", [5, 4, 3, 2, 1]),
            ("newest", [5, 4, 3, 2, 1]),
            ("oldest", [1, 2, 3, 4, 5]),
            ("largest", [1, 3, 5, 2, 4]),
            ("smallest", [4, 2, 5, 3, 1]),
        ] {
            let f = DeskPullFilters {
                sort: sort.into(),
                ..filters()
            };
            assert_eq!(numbers(&items, f, ""), order, "{sort}");
        }
    }

    #[test]
    fn every_filter_of_the_pull_requests() {
        let items = [
            pr(
                1,
                json!({"labels": ["Bug", "ui"], "checks": "passing", "author": "me"}),
            ),
            pr(
                2,
                json!({"is_draft": true, "review_requests": ["me"], "checks": "failing"}),
            ),
            pr(3, json!({"project_id": "q", "review_decision": "APPROVED"})),
            pr(1, json!({"title": "again"})),
        ];
        let of = |set: fn(&mut DeskPullFilters)| {
            let mut f = filters();
            set(&mut f);
            numbers(&items, f, "")
        };
        assert_eq!(of(|_| ()), [1, 2, 3]);
        assert_eq!(of(|f| f.author = "me".into()), [1]);
        assert_eq!(of(|f| f.draft = "draft".into()), [2]);
        assert_eq!(of(|f| f.draft = "ready".into()), [1, 3]);
        assert_eq!(of(|f| f.review = "NONE".into()), [1, 2]);
        assert_eq!(of(|f| f.review = "APPROVED".into()), [3]);
        assert_eq!(of(|f| f.involvement = "reviewing".into()), [2]);
        assert_eq!(of(|f| f.involvement = "authored".into()), [1]);
        assert_eq!(of(|f| f.checks = "failing".into()), [2]);
        assert_eq!(of(|f| f.label = "ui".into()), [1]);
        assert_eq!(of(|f| f.project = "q".into()), [3]);
        assert_eq!(of(|f| f.provider = "github".into()), [1, 2, 3]);
        assert!(of(|f| f.provider = "gitlab".into()).is_empty());
        let search = |q: &str| numbers(&items, filters(), q);
        assert_eq!(search("LABEL:bug  title"), [1]);
        assert_eq!(search("#3"), [3]);
        assert_eq!(search("shop #2"), [2]);
        assert!(search("label:nope").is_empty());
        let l = desk_pulls(list(&items), filters(), String::new()).unwrap();
        assert_eq!((l.loaded, l.authors.len()), (4, 2));
        assert_eq!(l.labels, ["Bug", "ui"]);
    }

    fn issue_filters() -> DeskIssueFilters {
        DeskIssueFilters {
            sort: "updated".into(),
            project: "all".into(),
            label: "any".into(),
            involvement: "all".into(),
            author: "anyone".into(),
            hidden: String::new(),
        }
    }

    #[test]
    fn issues_are_filtered_and_sorted() {
        let issue = |n: u64, extra: Value| {
            with(
                json!({"project_id": "p", "project_name": "Shop", "number": n,
                    "title": format!("I {n}"), "state": "OPEN", "author": "ann", "labels": ["b"],
                    "url": "u", "updated_at": format!("2026-03-0{}T00:00:00Z", 9 - n)}),
                extra,
            )
        };
        let items = [
            issue(1, json!({"assignees": ["me"]})),
            issue(2, json!({"author": "me", "project_id": "q"})),
            issue(
                3,
                json!({"mentions_viewer": true, "labels": [], "updated_at": "?"}),
            ),
        ];
        let of = |set: fn(&mut DeskIssueFilters), q: &str| -> Vec<u64> {
            let mut f = issue_filters();
            set(&mut f);
            let l = desk_issues(list(&items), f, q.into()).unwrap();
            assert!(!l.no_trackers);
            l.rows.iter().map(|r| r.number).collect()
        };
        assert_eq!(of(|_| (), ""), [1, 2, 3]);
        assert_eq!(of(|f| f.sort = "newest".into(), ""), [3, 2, 1]);
        assert_eq!(of(|f| f.involvement = "assigned".into(), ""), [1]);
        assert_eq!(of(|f| f.involvement = "authored".into(), ""), [2]);
        assert_eq!(of(|f| f.involvement = "mentioned".into(), ""), [3]);
        assert_eq!(of(|f| f.label = "b".into(), ""), [1, 2]);
        assert_eq!(of(|f| f.author = "me".into(), ""), [2]);
        assert_eq!(of(|f| f.hidden = "q,z".into(), ""), [1, 3]);
        assert_eq!(of(|f| f.project = "q".into(), ""), [2]);
        assert_eq!(of(|_| (), "i label:B"), [1, 2]);
        assert_eq!(hide_issue_project("q".into(), "a".into()), "a,q");
        assert_eq!(hide_issue_project("q".into(), "q".into()), "q");
        let none = json!({"items": [], "projects_scanned": 1, "gh_available": true,
            "errors": [{"project_id": "p", "project_name": "P", "message": "m"}]});
        let l = desk_issues(none.to_string(), issue_filters(), String::new());
        assert!(l.unwrap().no_trackers);
    }

    #[test]
    fn views_are_kept_by_name() {
        let s = |t: &str| t.to_string();
        let values = |v: &str| HashMap::from([(s("sort"), s(v))]);
        let one = save_list_view(s("[]"), s(" Mine "), values("a"));
        let two = save_list_view(one, s("Other"), values("b"));
        let again = save_list_view(two, s("Mine"), values("c"));
        let views = saved_list_views(again.clone());
        let names: Vec<&str> = views.iter().map(|v| v.name.as_str()).collect();
        assert_eq!(names, ["Other", "Mine"]);
        assert_eq!(views[1].values["sort"], "c");
        assert_eq!(
            save_list_view(again.clone(), s("  "), values("d")),
            again.clone()
        );
        assert_eq!(
            saved_list_views(delete_list_view(again, s("Mine"))).len(),
            1
        );
        assert!(saved_list_views(s("broken")).is_empty());
    }

    #[test]
    fn a_sweep_takes_the_open_rows_between() {
        let keys = |all: &[&str]| all.iter().map(|k| k.to_string()).collect::<Vec<_>>();
        let sweep = |a: &str, b: &str| {
            let (all, open) = (keys(&["1", "2", "3", "4"]), keys(&["1", "3", "4"]));
            swept_pull_requests(all, open, a.into(), b.into())
        };
        assert_eq!(sweep("3", "1"), ["1", "3"]);
        assert_eq!(sweep("3", "3"), ["3"]);
        assert!(sweep("3", "none").is_empty());
    }

    #[test]
    fn a_link_finds_its_repository() {
        let same = |a: &str| same_pull_request(a.into(), "https://github.com/o/r/pull/7".into());
        assert!(same("https://github.com/O/r/pull/7/files#diff"));
        assert!(same("https://github.com/o/r/pull/7/?x=1"));
        assert!(!same("https://github.com/o/other/pull/7"));
    }
}
