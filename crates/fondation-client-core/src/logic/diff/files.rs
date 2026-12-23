//! Files of the panel, its header and its tree.

use std::collections::{BTreeSet, HashSet};

use crate::logic::swift_text::{longer_than, prefix};

/// What the panel needs to know of a file to list it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiffFileSummary {
    pub path: String,
    pub status: String,
    pub added: u32,
    pub removed: u32,
}

/// What the user chose in the panel.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct DiffPanelState {
    /// `changes`, `uncommitted`, `turn` or `commits`.
    pub scope: String,
    /// `auto` or a ref.
    pub base: String,
    /// Header `x-fondation-diff-base` of the last answer.
    pub base_label: Option<String>,
    pub hide_tests: bool,
    pub expanded: Vec<String>,
    pub collapsed_dirs: Vec<String>,
    pub viewed: Vec<String>,
    pub loading: bool,
    pub load_failed: bool,
    /// The loaded page of the thread holds a checkpoint. None when no page is loaded.
    pub has_checkpoint: Option<bool>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DiffStatus {
    Added,
    Deleted,
    Renamed,
    Modified,
}

/// Status of a file with its SF Symbol. The color is added green, removed red, the working color,
/// or `0xE0A14A`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiffStatusIcon {
    pub status: DiffStatus,
    pub symbol: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiffFileRow {
    pub path: String,
    pub icon: DiffStatusIcon,
    pub added: u32,
    pub removed: u32,
    pub expanded: bool,
    pub viewed: bool,
    /// Id of the row, to scroll to it.
    pub row_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiffTreeRow {
    /// `d:<dir>` or `f:<path>`.
    pub id: String,
    pub name: String,
    pub depth: u32,
    pub is_dir: bool,
    pub collapsed: bool,
    /// Path of the folder or of the file.
    pub path: String,
    pub icon: Option<DiffStatusIcon>,
}

/// What stands in the place of the files.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DiffPlaceholder {
    Loading,
    Failed,
    Empty,
}

/// The panel, ready to draw.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiffPanel {
    pub scope_title: String,
    /// The base menu works for the scopes changes and commits only.
    pub target_applies: bool,
    pub base_title: String,
    /// `base_title` cut to 24 characters.
    pub base_title_short: String,
    pub files: Vec<DiffFileRow>,
    pub added: u32,
    pub removed: u32,
    pub hidden_tests: u32,
    /// "Show 2 hidden test files", none when no file is hidden.
    pub hidden_tests_title: Option<String>,
    pub all_expanded: bool,
    pub all_viewed: bool,
    pub placeholder: Option<DiffPlaceholder>,
    pub placeholder_text: Option<String>,
    pub dirs: Vec<String>,
    pub tree: Vec<DiffTreeRow>,
    /// The tree button collapses every folder; else it opens them all.
    pub any_dir_open: bool,
}

/// Scopes with their titles, in menu order.
const SCOPES: [(&str, &str); 4] = [
    ("changes", "Changes"),
    ("uncommitted", "Uncommitted"),
    ("turn", "Latest turn"),
    ("commits", "Commits"),
];

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiffScopeOption {
    pub id: String,
    pub title: String,
}

#[uniffi::export]
pub fn diff_scopes() -> Vec<DiffScopeOption> {
    let option = |(id, title): (&str, &str)| DiffScopeOption {
        id: id.into(),
        title: title.into(),
    };
    SCOPES.into_iter().map(option).collect()
}

/// `clipped`: `max - 1` characters and an ellipsis when the text is longer than `max`. The base
/// picker uses 24, the repository picker 20.
#[uniffi::export]
pub fn diff_clip_title(title: String, max: u32) -> String {
    let max = max as usize;
    if longer_than(&title, max) {
        format!("{}…", prefix(&title, max.saturating_sub(1)))
    } else {
        title
    }
}

/// `isTestFile`: conventions of Swift, Rust, JS and TS, Python and Go.
#[uniffi::export]
pub fn diff_is_test_file(path: String) -> bool {
    is_test_file(&path)
}

pub(crate) fn is_test_file(path: &str) -> bool {
    let lower = path.to_lowercase();
    let mut parts: Vec<&str> = lower.split('/').filter(|p| !p.is_empty()).collect();
    let name = parts.pop().unwrap_or("");
    let is_test_dir = |d: &&str| {
        matches!(
            *d,
            "test"
                | "tests"
                | "__tests__"
                | "__mocks__"
                | "spec"
                | "specs"
                | "e2e"
                | "testdata"
                | "fixtures"
        ) || d.ends_with("tests")
    };
    const SUFFIXES: [&str; 5] = [
        "_test.go",
        "_test.rs",
        "_test.py",
        "tests.swift",
        "test.swift",
    ];
    parts.iter().any(is_test_dir)
        || name.contains(".test.")
        || name.contains(".spec.")
        || name.starts_with("test_")
        || SUFFIXES.iter().any(|s| name.ends_with(s))
}

pub(crate) fn status_icon(status: &str) -> DiffStatusIcon {
    let (status, symbol) = match status {
        "added" | "untracked" | "A" | "?" => (DiffStatus::Added, "plus.square"),
        "deleted" | "D" => (DiffStatus::Deleted, "minus.square"),
        "renamed" | "R" => (DiffStatus::Renamed, "arrow.right.square"),
        _ => (DiffStatus::Modified, "circle.square"),
    };
    DiffStatusIcon {
        status,
        symbol: symbol.into(),
    }
}

/// The whole panel but the lines of its files.
#[uniffi::export]
pub fn diff_panel(files: Vec<DiffFileSummary>, state: DiffPanelState) -> DiffPanel {
    let visible: Vec<&DiffFileSummary> = files
        .iter()
        .filter(|f| !(state.hide_tests && is_test_file(&f.path)))
        .collect();
    let hidden = files.len() - visible.len();
    let expanded: HashSet<&str> = state.expanded.iter().map(String::as_str).collect();
    let viewed: HashSet<&str> = state.viewed.iter().map(String::as_str).collect();
    let target_applies = matches!(state.scope.as_str(), "changes" | "commits");
    let base_title = base_title(&state, target_applies);
    let dirs = dirs(&visible);
    let collapsed: HashSet<&str> = state.collapsed_dirs.iter().map(String::as_str).collect();
    let placeholder = (visible.is_empty() && hidden == 0).then(|| placeholder(&state));
    DiffPanel {
        scope_title: SCOPES
            .iter()
            .find(|(id, _)| *id == state.scope)
            .map_or("Changes", |(_, title)| title)
            .to_string(),
        target_applies,
        base_title_short: diff_clip_title(base_title.clone(), 24),
        base_title,
        added: visible.iter().map(|f| f.added).sum(),
        removed: visible.iter().map(|f| f.removed).sum(),
        hidden_tests: hidden as u32,
        hidden_tests_title: match hidden {
            0 => None,
            1 => Some("Show 1 hidden test file".into()),
            n => Some(format!("Show {n} hidden test files")),
        },
        all_expanded: !visible.is_empty()
            && visible.iter().all(|f| expanded.contains(f.path.as_str())),
        all_viewed: !files.is_empty() && files.iter().all(|f| viewed.contains(f.path.as_str())),
        placeholder: placeholder.map(|(kind, _)| kind),
        placeholder_text: placeholder.map(|(_, text)| text.to_string()),
        any_dir_open: collapsed.len() < dirs.len(),
        dirs,
        tree: tree(&visible, &collapsed),
        files: visible
            .iter()
            .map(|f| DiffFileRow {
                path: f.path.clone(),
                icon: status_icon(&f.status),
                added: f.added,
                removed: f.removed,
                expanded: expanded.contains(f.path.as_str()),
                viewed: viewed.contains(f.path.as_str()),
                row_id: format!("diff-file:{}", f.path),
            })
            .collect(),
    }
}

fn base_title(state: &DiffPanelState, target_applies: bool) -> String {
    let auto = state.base == "auto";
    match state.base_label.as_deref().filter(|l| !l.is_empty()) {
        Some(label) if auto && target_applies => format!("{label} (auto)"),
        Some(label) => label.to_string(),
        None if auto => "Automatic".into(),
        None => state.base.clone(),
    }
}

fn placeholder(state: &DiffPanelState) -> (DiffPlaceholder, &'static str) {
    let turn = state.scope == "turn";
    if state.loading {
        let text = match state.scope.as_str() {
            "turn" => "Loading checkpoint diff...",
            "commits" => "Loading commits...",
            _ => "Loading diff…",
        };
        (DiffPlaceholder::Loading, text)
    } else if state.load_failed {
        (DiffPlaceholder::Failed, "Could not load the diff.")
    } else if turn && state.has_checkpoint == Some(false) {
        (DiffPlaceholder::Empty, "No completed turns yet.")
    } else if turn {
        (DiffPlaceholder::Empty, "No changes in the latest turn")
    } else {
        (DiffPlaceholder::Empty, "No changes")
    }
}

fn parts(path: &str) -> Vec<&str> {
    path.split('/').filter(|p| !p.is_empty()).collect()
}

/// Every folder above a visible file, sorted.
fn dirs(files: &[&DiffFileSummary]) -> Vec<String> {
    let mut dirs = BTreeSet::new();
    for f in files {
        let parts = parts(&f.path);
        for n in 1..parts.len() {
            dirs.insert(parts[..n].join("/"));
        }
    }
    dirs.into_iter().collect()
}

fn tree(files: &[&DiffFileSummary], collapsed: &HashSet<&str>) -> Vec<DiffTreeRow> {
    let mut sorted = files.to_vec();
    sorted.sort_by(|a, b| a.path.cmp(&b.path));
    let mut emitted: HashSet<String> = HashSet::new();
    let mut rows = Vec::new();
    for f in sorted {
        let parts = parts(&f.path);
        let mut hidden = false;
        for n in 1..parts.len() {
            let dir = parts[..n].join("/");
            let is_collapsed = collapsed.contains(dir.as_str());
            if !hidden && emitted.insert(dir.clone()) {
                rows.push(DiffTreeRow {
                    id: format!("d:{dir}"),
                    name: parts[n - 1].to_string(),
                    depth: n as u32 - 1,
                    is_dir: true,
                    collapsed: is_collapsed,
                    path: dir,
                    icon: None,
                });
            }
            hidden |= is_collapsed;
        }
        if !hidden {
            rows.push(DiffTreeRow {
                id: format!("f:{}", f.path),
                name: parts.last().map_or(f.path.clone(), |p| p.to_string()),
                depth: parts.len().saturating_sub(1) as u32,
                is_dir: false,
                collapsed: false,
                path: f.path.clone(),
                icon: Some(status_icon(&f.status)),
            });
        }
    }
    rows
}

/// Files to toggle for "Mark all as viewed" (`viewed` true) or "Mark all as not viewed".
#[uniffi::export]
pub fn diff_files_to_mark(
    paths: Vec<String>,
    viewed: Vec<String>,
    mark_viewed: bool,
) -> Vec<String> {
    let done: HashSet<&str> = viewed.iter().map(String::as_str).collect();
    let paths = paths.iter();
    paths
        .filter(|p| done.contains(p.as_str()) != mark_viewed)
        .cloned()
        .collect()
}

/// Expanded files after the list of files changed: with the setting "Default diff file state" on
/// expanded, the new files open too.
#[uniffi::export]
pub fn diff_expanded_after_load(
    expanded: Vec<String>,
    paths: Vec<String>,
    files_expanded: bool,
) -> Vec<String> {
    let mut out = expanded;
    if files_expanded {
        let known: HashSet<String> = out.iter().cloned().collect();
        out.extend(paths.into_iter().filter(|p| !known.contains(p)));
    }
    out
}

/// One parameter of a query.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiffQueryItem {
    pub name: String,
    pub value: String,
}

/// Query of `GET /api/threads/<id>/diff`: a plain comparison with `base_ref` when given, else the
/// options of the panel.
#[uniffi::export]
pub fn diff_query(
    scope: String,
    base: String,
    ignore_whitespace: bool,
    base_ref: Option<String>,
) -> Vec<DiffQueryItem> {
    let item = |name: &str, value: String| DiffQueryItem {
        name: name.into(),
        value,
    };
    match base_ref {
        Some(base) => vec![item("base", base)],
        None => vec![
            item("scope", scope),
            item("base", base),
            item("ignore_ws", ignore_whitespace.to_string()),
        ],
    }
}
