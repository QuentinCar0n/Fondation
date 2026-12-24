//! The sheets of a pull request: labels, reviewers, review and its line comments, edits,
//! suggestions, and the changed files (`MobilePRSheets.swift`, `MobilePRFiles.swift`,
//! `MobilePRCompletions.swift`).

use std::collections::{BTreeMap, HashSet};
use std::sync::Mutex;

use fondation_protocol::{DiffFile, DiffLineKind};
use serde::{Deserialize, Serialize};

use super::issues::contains;
use crate::logic::diff::DiffLineType;
use crate::logic::error::LogicError;
use crate::logic::git::{
    ChangedFileLines, ForgeLineComment, changed_file_is_test, changed_files_breakdown,
};
use crate::logic::plan::{CallPlan, counted, read};
use crate::logic::swift_text::{count, last_path_component, trim, utf16_len};

const NO_SCOPE: &str = "This device isn't allowed to change source control on this environment.";

// ---- Labels and reviewers ----

/// What was added and removed since a sheet opened.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ForgeChange {
    pub add: Vec<String>,
    pub remove: Vec<String>,
}

#[uniffi::export]
pub fn forge_change(before: Vec<String>, after: Vec<String>) -> ForgeChange {
    let missing = |from: &[String], of: &[String]| {
        let mut out: Vec<String> = of.iter().filter(|x| !from.contains(x)).cloned().collect();
        out.sort();
        out.dedup();
        out
    };
    ForgeChange {
        add: missing(&before, &after),
        remove: missing(&after, &before),
    }
}

/// `GET .../labels`: the labels of the repository.
#[uniffi::export]
pub fn forge_labels_plan(project_id: String) -> CallPlan {
    CallPlan::get(format!("/api/activity/projects/{project_id}/labels")).seconds(90)
}

/// Whether the refusal means that the forge has no such thing at all.
#[uniffi::export]
pub fn forge_unsupported(status: u16, body: String) -> bool {
    let text = body.to_lowercase();
    status == 501
        || ["not supported", "unsupported", "not implemented"]
            .iter()
            .any(|w| text.contains(w))
}

/// Why the labels cannot change; none when they can.
#[uniffi::export]
pub fn pull_labels_blocked(
    connected: bool,
    can_write: bool,
    unsupported: bool,
    can_triage: Option<bool>,
) -> Option<String> {
    let reason = match () {
        _ if !connected => "Reconnect to change labels.",
        _ if !can_write => NO_SCOPE,
        _ if unsupported => "This provider doesn't support changing labels.",
        _ if can_triage == Some(false) => "Changing labels needs triage access on this repository.",
        _ => return None,
    };
    Some(reason.into())
}

/// The red line of the labels sheet after a refusal.
#[uniffi::export]
pub fn pull_labels_failure(change: ForgeChange) -> String {
    let (verb, names) = if change.add.is_empty() {
        ("remove", change.remove)
    } else {
        ("add", change.add)
    };
    format!(
        "Couldn't {verb} {}. The provider refused the change.",
        names.join(", ")
    )
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ReviewerCandidate {
    pub id: String,
    pub login: String,
    pub name: Option<String>,
    /// user or team.
    pub kind: String,
}

/// `MobileForgeCall::ReviewerCandidates`.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ReviewerCandidates {
    /// False: the forge takes an id but cannot list who may review.
    pub list_candidates: bool,
    pub candidates: Vec<ReviewerCandidate>,
}

#[uniffi::export]
pub fn reviewer_candidates(json: String) -> Result<ReviewerCandidates, LogicError> {
    read(&json)
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReviewerRow {
    pub id: String,
    pub login: String,
    pub title: String,
    /// "ann · Team".
    pub detail: String,
    pub picked: bool,
    pub spoken: String,
}

/// The people of the sheet: the candidates, who the host found, and who is asked already.
#[uniffi::export]
pub fn reviewer_rows(
    candidates: Vec<ReviewerCandidate>,
    found: Vec<String>,
    requested: Vec<String>,
    picked: Vec<String>,
    query: String,
) -> Vec<ReviewerRow> {
    let mut people = candidates;
    let user = |login: String| ReviewerCandidate {
        id: login.clone(),
        login,
        name: None,
        kind: "user".into(),
    };
    for login in found {
        let known = |p: &ReviewerCandidate| p.login.to_lowercase() == login.to_lowercase();
        if !people.iter().any(known) {
            people.push(user(login));
        }
    }
    for login in requested {
        if !people.iter().any(|p| p.id == login || p.login == login) {
            people.push(user(login));
        }
    }
    let query = trim(&query);
    people
        .into_iter()
        .filter(|p| {
            contains(&p.login, query) || p.name.as_ref().is_some_and(|n| contains(n, query))
        })
        .map(|p| {
            let on = picked.contains(&p.id) || picked.contains(&p.login);
            let team = p.kind == "team";
            let who = format!("{}{}", p.login, if team { " team" } else { "" });
            ReviewerRow {
                title: p.name.unwrap_or_else(|| p.login.clone()),
                detail: format!("{}{}", p.login, if team { " · Team" } else { "" }),
                spoken: if on {
                    format!("Remove review request from {who}")
                } else {
                    format!("Request review from {who}")
                },
                picked: on,
                id: p.id,
                login: p.login,
            }
        })
        .collect()
}

/// Title of the alert after a refusal. The id of a team shows its last part.
#[uniffi::export]
pub fn reviewers_failure_title(ids: Vec<String>, requesting: bool) -> String {
    let names: Vec<&str> = ids.iter().map(|id| last_path_component(id)).collect();
    let names = names.join(", ");
    if requesting {
        format!("Couldn't request a review from {names}")
    } else {
        format!("Couldn't remove the review request from {names}")
    }
}

/// `MobileForgeCall::SearchAuthors`: logins.
#[uniffi::export]
pub fn forge_logins(json: String) -> Result<Vec<String>, LogicError> {
    read(&json)
}

// ---- Review and its line comments ----

/// A line comment written and not sent.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct ReviewDraft {
    pub id: String,
    pub path: String,
    pub line: u32,
    /// LEFT for a deleted line, else RIGHT.
    pub side: String,
    pub body: String,
    /// Head of the diff it was written on.
    pub head_sha: Option<String>,
}

#[uniffi::export]
pub fn new_review_draft(
    path: String,
    line: u32,
    side: String,
    head_sha: Option<String>,
) -> ReviewDraft {
    ReviewDraft {
        id: uuid::Uuid::new_v4().to_string(),
        path,
        line,
        side,
        body: String::new(),
        head_sha,
    }
}

/// "src/a.rs · Old line 4".
#[uniffi::export]
pub fn review_draft_place(draft: ReviewDraft) -> String {
    let old = if draft.side == "LEFT" {
        "Old line"
    } else {
        "Line"
    };
    format!("{} · {old} {}", draft.path, draft.line)
}

/// The branch moved since the draft was written: its line must be chosen again.
#[uniffi::export]
pub fn review_draft_outdated(draft: ReviewDraft, head_sha: Option<String>) -> bool {
    outdated(&draft, head_sha.as_ref())
}

fn outdated(draft: &ReviewDraft, head: Option<&String>) -> bool {
    matches!((&draft.head_sha, head), (Some(a), Some(b)) if a != b)
}

/// The drafts of a pull request, as the device keeps them.
#[uniffi::export]
pub fn review_drafts(json: String) -> Vec<ReviewDraft> {
    read(&json).unwrap_or_default()
}

#[uniffi::export]
pub fn review_drafts_json(drafts: Vec<ReviewDraft>) -> String {
    serde_json::to_string(&drafts).unwrap_or_else(|_| "[]".into())
}

/// What the review sheet says and allows.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReviewForm {
    pub can_submit: bool,
    /// Line comments that go with the review.
    pub comments: Vec<ForgeLineComment>,
    /// Drafts listed in the sheet.
    pub pending: Vec<ReviewDraft>,
    /// "2 pending line comments".
    pub pending_title: Option<String>,
    /// In red.
    pub warning: Option<String>,
}

/// `event`: comment, approve or request_changes. `post_only`: a plain comment.
#[uniffi::export]
pub fn review_form(
    event: String,
    body: String,
    post_only: bool,
    drafts: Vec<ReviewDraft>,
    head_sha: Option<String>,
    is_open: bool,
) -> ReviewForm {
    let has_body = !trim(&body).is_empty();
    let sendable = !post_only && is_open;
    let kept = !post_only && !is_open && !drafts.is_empty();
    let pending = if sendable { drafts } else { vec![] };
    let stale = pending.iter().any(|d| outdated(d, head_sha.as_ref()));
    ReviewForm {
        can_submit: if post_only {
            has_body
        } else {
            !stale && (event == "approve" || has_body || !pending.is_empty())
        },
        comments: pending
            .iter()
            .map(|d| ForgeLineComment {
                path: d.path.clone(),
                line: d.line,
                side: d.side.clone(),
                body: d.body.clone(),
            })
            .collect(),
        pending_title: (!pending.is_empty()).then(|| {
            counted(
                pending.len(),
                "pending line comment",
                "pending line comments",
            )
        }),
        warning: if stale {
            Some(
                "The branch changed since you wrote a comment. Choose its current line before \
                 submitting."
                    .into(),
            )
        } else if kept {
            Some(
                "You can no longer submit line comments on this pull request. Your drafts are \
                 kept here."
                    .into(),
            )
        } else {
            None
        },
        pending,
    }
}

/// What an edit sheet changes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PullField {
    Title,
    Description,
    Comment,
}

/// Why the field is read only; none when it can change.
#[uniffi::export]
pub fn pull_edit_blocked(
    field: PullField,
    connected: bool,
    can_write: bool,
    can_edit: bool,
) -> Option<String> {
    let reason = match () {
        _ if !connected => "Reconnect to save changes.",
        _ if !can_write => NO_SCOPE,
        _ if can_edit => return None,
        _ if field == PullField::Comment => "You can't edit this comment.",
        _ => "You can't edit this pull request.",
    };
    Some(reason.into())
}

// ---- Suggestions ----

/// `@` or `#` at the start of the last word.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ForgeTrigger {
    /// People, else issues and pull requests.
    pub mention: bool,
    pub query: String,
    /// UTF-16 offset of the sign.
    pub start: u32,
}

#[uniffi::export]
pub fn forge_trigger(text: String) -> Option<ForgeTrigger> {
    let at = text.rfind(['@', '#'])?;
    let starts_word = text[..at]
        .chars()
        .next_back()
        .is_none_or(char::is_whitespace);
    let query = &text[at + 1..];
    let fits = !query.contains(char::is_whitespace) && count(query) <= 39;
    (starts_word && fits).then(|| ForgeTrigger {
        mention: text[at..].starts_with('@'),
        query: query.into(),
        start: utf16_len(&text[..at]),
    })
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ForgeSuggestion {
    /// `@login` or `#42`; a space follows it.
    pub token: String,
    pub title: String,
    /// Open, Closed or Merged, for a reference.
    pub state: Option<String>,
}

/// `MobileForgeCall::SearchAuthors`.
#[uniffi::export]
pub fn mention_suggestions(json: String) -> Result<Vec<ForgeSuggestion>, LogicError> {
    let logins: Vec<String> = read(&json)?;
    let one = |login: String| ForgeSuggestion {
        token: format!("@{login}"),
        title: login,
        state: None,
    };
    Ok(logins.into_iter().take(8).map(one).collect())
}

/// `pulls_json`: the list of all states, limit 50. `issues_json`: the same for the issues.
#[uniffi::export]
pub fn reference_suggestions(
    pulls_json: String,
    issues_json: Option<String>,
    project_id: String,
    query: String,
) -> Result<Vec<ForgeSuggestion>, LogicError> {
    let query = query.to_lowercase();
    let mut all: Vec<(u64, String, String)> = crate::logic::git::pull_request_list(pulls_json)?
        .items
        .into_iter()
        .filter(|p| p.project_id == project_id)
        .map(|p| (p.number, p.title, p.state))
        .collect();
    if let Some(issues) = issues_json.and_then(|j| crate::logic::git::activity_issues(j).ok()) {
        let of_project = issues
            .items
            .into_iter()
            .filter(|i| i.project_id == project_id);
        all.extend(of_project.map(|i| (i.number, i.title, i.state.to_lowercase())));
    }
    all.retain(|(n, title, _)| {
        query.is_empty()
            || n.to_string().starts_with(&query)
            || title.to_lowercase().contains(&query)
    });
    all.sort_by_key(|r| std::cmp::Reverse(r.0));
    Ok(all
        .into_iter()
        .take(8)
        .map(|(n, title, state)| ForgeSuggestion {
            token: format!("#{n}"),
            title,
            state: Some(
                match state.as_str() {
                    "merged" => "Merged",
                    "closed" => "Closed",
                    _ => "Open",
                }
                .into(),
            ),
        })
        .collect())
}

// ---- Changed files ----

/// `GET .../diff-page`: small diffs come whole, large ones 30 files at a time.
#[uniffi::export]
pub fn pull_diff_page_plan(project_id: String, number: u64, page: Option<u32>) -> CallPlan {
    CallPlan::get(format!(
        "/api/activity/projects/{project_id}/prs/{number}/diff-page"
    ))
    .maybe("page", page.map(|p| p.to_string()))
    .seconds(90)
}

/// `GET .../diff`: the whole diff, for `DiffDocument`.
#[uniffi::export]
pub fn pull_diff_plan(project_id: String, number: u64) -> CallPlan {
    CallPlan::get(format!(
        "/api/activity/projects/{project_id}/prs/{number}/diff"
    ))
    .seconds(90)
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullFilesState {
    pub number: u64,
    pub hide_tests: bool,
    pub hide_viewed: bool,
    pub viewed: Vec<String>,
    /// The file the screen was opened on: never hidden.
    pub opened: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullFile {
    pub path: String,
    pub previous_path: Option<String>,
    pub added: u32,
    pub removed: u32,
    pub viewed: bool,
    /// Binary, or only renamed.
    pub has_text: bool,
    pub hidden: bool,
}

/// What stands in the place of the files, with the switch its button turns off.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullFilesEmpty {
    pub title: String,
    pub text: String,
    /// "Show viewed files".
    pub show_viewed: bool,
    /// "Show test files".
    pub show_tests: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullFilesView {
    /// "#12 · 3 files · +10 −2".
    pub subtitle: String,
    /// The hidden ones too.
    pub files: Vec<PullFile>,
    pub breakdown: Option<String>,
    /// The forge did not send the lines of a file.
    pub is_partial: bool,
    pub empty: Option<PullFilesEmpty>,
    pub next_page: Option<u32>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullDiffLine {
    pub kind: DiffLineType,
    pub number: Option<u32>,
    /// With its sign.
    pub text: String,
    pub content: String,
    /// Where a comment goes; none: the line takes none.
    pub side: String,
    pub comment_line: Option<u32>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullDiffHunk {
    pub header: String,
    pub lines: Vec<PullDiffLine>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullFileGroup {
    pub folder: String,
    pub files: Vec<PullFile>,
}

#[derive(Deserialize)]
struct Page {
    files: Vec<DiffFile>,
    next_page: Option<u32>,
}

/// The pages of a diff read so far. The lines cross the FFI one file at a time.
#[derive(uniffi::Object)]
pub struct PullFiles {
    inner: Mutex<Page>,
}

#[uniffi::export]
impl PullFiles {
    #[uniffi::constructor]
    pub fn new(json: String) -> Result<Self, LogicError> {
        Ok(Self {
            inner: Mutex::new(read(&json)?),
        })
    }

    /// The next page; a file already known is not added twice.
    pub fn add_page(&self, json: String) -> Result<(), LogicError> {
        let page: Page = read(&json)?;
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        for f in page.files {
            if !inner.files.iter().any(|k| k.path == f.path) {
                inner.files.push(f);
            }
        }
        inner.next_page = page.next_page;
        Ok(())
    }

    pub fn view(&self, state: PullFilesState) -> PullFilesView {
        let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let viewed: HashSet<&str> = state.viewed.iter().map(String::as_str).collect();
        let is_viewed = |f: &DiffFile| viewed.contains(f.path.as_str());
        let is_test = |f: &DiffFile| changed_file_is_test(f.path.clone());
        let files: Vec<PullFile> = inner
            .files
            .iter()
            .map(|f| PullFile {
                hidden: state.opened.as_ref() != Some(&f.path)
                    && ((state.hide_tests && is_test(f)) || (state.hide_viewed && is_viewed(f))),
                path: f.path.clone(),
                previous_path: f.previous_path.clone(),
                added: f.added,
                removed: f.removed,
                viewed: is_viewed(f),
                has_text: !f.hunks.is_empty(),
            })
            .collect();
        let more = inner.next_page.is_some();
        let empty = |title: &str, text: &str, show_viewed, show_tests| PullFilesEmpty {
            title: title.into(),
            text: text.into(),
            show_viewed,
            show_tests,
        };
        let by_viewed = state.hide_viewed
            && inner
                .files
                .iter()
                .all(|f| is_viewed(f) || (state.hide_tests && is_test(f)))
            && !inner.files.iter().all(is_test);
        let empty = if files.is_empty() && !more {
            Some(empty(
                "No file changes",
                "This pull request doesn't change any files yet.",
                false,
                false,
            ))
        } else if files.is_empty() || files.iter().any(|f| !f.hidden) {
            None
        } else if by_viewed {
            let title = if more {
                "No unviewed files loaded yet"
            } else {
                "All files are hidden"
            };
            Some(empty(
                title,
                "Viewed files are hidden from this review.",
                true,
                false,
            ))
        } else {
            let title = if more {
                "No non-test files loaded yet"
            } else {
                "Only test files changed"
            };
            Some(empty(
                title,
                "Test files are hidden from this review.",
                false,
                // Every test file was viewed: the other switch hides them.
                state.hide_tests,
            ))
        };
        let lines = |f: &DiffFile| ChangedFileLines {
            path: f.path.clone(),
            additions: f.added,
            deletions: f.removed,
        };
        PullFilesView {
            subtitle: format!(
                "#{} · {} · +{} −{}",
                state.number,
                counted(files.len(), "file", "files"),
                files.iter().map(|f| f.added).sum::<u32>(),
                files.iter().map(|f| f.removed).sum::<u32>()
            ),
            breakdown: (!more)
                .then(|| changed_files_breakdown(inner.files.iter().map(lines).collect()))
                .flatten(),
            is_partial: files.iter().any(|f| !f.has_text && f.added + f.removed > 0),
            empty,
            next_page: inner.next_page,
            files,
        }
    }

    pub fn hunks(&self, path: String) -> Vec<PullDiffHunk> {
        let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let Some(file) = inner.files.iter().find(|f| f.path == path) else {
            return vec![];
        };
        let line = |l: &fondation_protocol::DiffLine| {
            let (kind, sign) = match l.kind {
                DiffLineKind::Add => (DiffLineType::Added, '+'),
                DiffLineKind::Del => (DiffLineType::Deleted, '-'),
                DiffLineKind::Context => (DiffLineType::Context, ' '),
            };
            let old = kind == DiffLineType::Deleted;
            PullDiffLine {
                kind,
                number: l.new_line.or(l.old_line),
                text: format!("{sign}{}", l.content),
                content: l.content.clone(),
                side: if old { "LEFT" } else { "RIGHT" }.into(),
                comment_line: if old { l.old_line } else { l.new_line },
            }
        };
        file.hunks
            .iter()
            .map(|h| PullDiffHunk {
                header: h.header.clone(),
                lines: h.lines.iter().map(line).collect(),
            })
            .collect()
    }
}

/// The files by folder, sorted; the ones whose path holds `query`.
#[uniffi::export]
pub fn pull_file_groups(files: Vec<PullFile>, query: String) -> Vec<PullFileGroup> {
    let mut groups: BTreeMap<String, Vec<PullFile>> = BTreeMap::new();
    for f in files.into_iter().filter(|f| contains(&f.path, &query)) {
        let folder = match super::name_and_folder(&f.path).1 {
            folder if folder.is_empty() => "Repository root".into(),
            folder => folder,
        };
        groups.entry(folder).or_default().push(f);
    }
    let group = |(folder, files)| PullFileGroup { folder, files };
    groups.into_iter().map(group).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn texts(all: &[&str]) -> Vec<String> {
        all.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn labels() {
        let change = forge_change(texts(&["a", "b"]), texts(&["b", "d", "c"]));
        assert_eq!(
            (change.add.clone(), change.remove.clone()),
            (texts(&["c", "d"]), texts(&["a"]))
        );
        assert_eq!(
            pull_labels_failure(change),
            "Couldn't add c, d. The provider refused the change."
        );
        assert_eq!(pull_labels_blocked(true, true, false, None), None);
        let blocked = |c, w, u, t| pull_labels_blocked(c, w, u, t).unwrap();
        assert!(blocked(false, false, true, None).starts_with("Reconnect"));
        assert_eq!(blocked(true, false, true, None), NO_SCOPE);
        assert!(blocked(true, true, true, Some(false)).contains("doesn't support"));
        assert!(blocked(true, true, false, Some(false)).contains("triage"));
        assert!(forge_unsupported(501, "".into()));
        assert!(forge_unsupported(
            400,
            "Labels are Not Supported here".into()
        ));
    }

    #[test]
    fn reviewers() {
        let list = reviewer_candidates(
            r#"{"list_candidates":true,"candidates":[
            {"id":"a/core","login":"core","name":"Core","kind":"team"},
            {"id":"ann","login":"ann","name":null,"kind":"user"}]}"#
                .into(),
        )
        .unwrap();
        let rows = |query: &str| {
            reviewer_rows(
                list.candidates.clone(),
                texts(&["ANN", "zed"]),
                texts(&["bob"]),
                texts(&["bob", "a/core"]),
                query.into(),
            )
        };
        let all = rows("");
        let ids: Vec<_> = all.iter().map(|r| r.id.as_str()).collect();
        assert_eq!(ids, ["a/core", "ann", "zed", "bob"]);
        assert_eq!(all[0].spoken, "Remove review request from core team");
        assert_eq!(all[0].detail, "core · Team");
        assert_eq!(all[1].spoken, "Request review from ann");
        assert_eq!(rows(" CO ").len(), 1);
        assert_eq!(
            reviewers_failure_title(texts(&["a/core", "ann"]), true),
            "Couldn't request a review from core, ann"
        );
    }

    #[test]
    fn review_forms() {
        let mut d = new_review_draft("src/a.rs".into(), 4, "LEFT".into(), Some("one".into()));
        d.body = "Why?".into();
        assert_eq!(review_draft_place(d.clone()), "src/a.rs · Old line 4");
        assert_eq!(
            review_drafts(review_drafts_json(vec![d.clone()])),
            [d.clone()]
        );
        let form = |event: &str, body: &str, post, drafts: Vec<ReviewDraft>, head: &str, open| {
            review_form(
                event.into(),
                body.into(),
                post,
                drafts,
                Some(head.into()),
                open,
            )
        };
        assert!(!form("comment", " ", false, vec![], "one", true).can_submit);
        assert!(form("approve", "", false, vec![], "one", true).can_submit);
        assert!(!form("request_changes", "", false, vec![], "one", true).can_submit);
        assert!(!form("approve", "", true, vec![], "one", true).can_submit);
        let with = form("comment", "", false, vec![d.clone()], "one", true);
        assert!(with.can_submit);
        assert_eq!(
            with.pending_title.as_deref(),
            Some("1 pending line comment")
        );
        assert_eq!(
            (with.comments[0].side.as_str(), with.comments[0].line),
            ("LEFT", 4)
        );
        let stale = form("approve", "x", false, vec![d.clone()], "two", true);
        assert!(!stale.can_submit && stale.warning.unwrap().starts_with("The branch changed"));
        let closed = form("comment", "x", false, vec![d], "one", false);
        assert!(closed.can_submit && closed.comments.is_empty());
        assert!(closed.warning.unwrap().starts_with("You can no longer"));
        assert_eq!(pull_edit_blocked(PullField::Title, true, true, true), None);
        assert_eq!(
            pull_edit_blocked(PullField::Comment, true, true, false).as_deref(),
            Some("You can't edit this comment.")
        );
    }

    #[test]
    fn suggestions() {
        let t = forge_trigger("é see #4".into()).unwrap();
        assert_eq!((t.mention, t.query.as_str(), t.start), (false, "4", 6));
        assert!(forge_trigger("@".into()).unwrap().mention);
        assert_eq!(forge_trigger("a@b".into()), None);
        assert_eq!(forge_trigger("@ann hello".into()), None);
        assert_eq!(forge_trigger("none".into()), None);
        assert_eq!(
            mention_suggestions(r#"["ann"]"#.into()).unwrap()[0].token,
            "@ann"
        );
        let entry = |n| super::super::pull_list::tests::entry(n, |_| {});
        let pulls = json!({ "items": [entry(4), entry(5)], "errors": [], "gh_available": true,
            "viewer": null, "has_more": false })
        .to_string();
        let get = |q: &str| {
            let all = reference_suggestions(pulls.clone(), None, "p".into(), q.into()).unwrap();
            all.into_iter().map(|s| s.token).collect::<Vec<_>>()
        };
        assert_eq!(get(""), ["#5", "#4"]);
        assert_eq!(get("4"), ["#4"]);
        assert_eq!(get("CHANGE"), ["#5", "#4"]);
    }

    #[test]
    fn files() {
        let file = |path: &str, hunks| json!({ "path": path, "status": "M", "added": 2, "removed": 1, "hunks": hunks });
        let hunk = json!([{ "header": "@@", "lines": [
            { "kind": "del", "old_line": 7, "new_line": null, "content": "old" },
            { "kind": "context", "old_line": 8, "new_line": 9, "content": "same" }] }]);
        let page = json!({ "files": [file("src/a.rs", hunk), file("tests/b.rs", json!([]))],
            "next_page": 2 });
        let s = PullFiles::new(page.to_string()).unwrap();
        let state = |change: fn(&mut PullFilesState)| {
            let mut st = PullFilesState {
                number: 12,
                hide_tests: false,
                hide_viewed: false,
                viewed: vec![],
                opened: None,
            };
            change(&mut st);
            s.view(st)
        };
        let v = state(|_| {});
        assert_eq!(v.subtitle, "#12 · 2 files · +4 −2");
        assert!(v.is_partial && v.breakdown.is_none() && v.empty.is_none());
        let lines = &s.hunks("src/a.rs".into())[0].lines;
        assert_eq!(
            (lines[0].side.as_str(), lines[0].comment_line),
            ("LEFT", Some(7))
        );
        assert_eq!(
            (lines[1].text.as_str(), lines[1].comment_line),
            (" same", Some(9))
        );
        s.add_page(
            json!({ "files": [file("src/a.rs", json!([])), file("README.md", json!([]))],
            "next_page": null })
            .to_string(),
        )
        .unwrap();
        let v = state(|st| {
            st.hide_tests = true;
            st.hide_viewed = true;
            st.viewed = vec!["src/a.rs".into(), "README.md".into()];
        });
        let empty = v.empty.unwrap();
        assert_eq!(
            (empty.title.as_str(), empty.show_viewed),
            ("All files are hidden", true)
        );
        assert_eq!(
            v.breakdown.as_deref(),
            Some("Code +2 −1 · Tests +2 −1 · Docs +2 −1")
        );
        let opened = state(|st| {
            st.hide_tests = true;
            st.opened = Some("tests/b.rs".into());
        });
        assert!(opened.files.iter().all(|f| !f.hidden));
        let groups = pull_file_groups(v.files, "".into());
        let names: Vec<_> = groups.iter().map(|g| g.folder.as_str()).collect();
        assert_eq!(names, ["Repository root", "src", "tests"]);
    }
}
