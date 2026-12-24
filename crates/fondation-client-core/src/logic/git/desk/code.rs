//! The Code tab of a pull request: its files page by page, the ticks "Viewed", what the options
//! hide, and the review comments under the lines (`PullRequestCodeExtras.swift`,
//! `PullRequestDetailPage.swift`).

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard};

use fondation_protocol::{DiffFile, DiffHunk, DiffLine, DiffLineKind};
use serde::Deserialize;

use crate::logic::diff::{DiffCell, DiffDocument, DiffLineType, DiffRow, split_rows, stacked_rows};
use crate::logic::error::LogicError;
use crate::logic::git::{ForgeFileStat, PullThread};
use crate::logic::plan::{CallPlan, read, segment};

/// "Hide test files" of the Code tab. The panel and the phone have rules of their own.
#[uniffi::export]
pub fn pull_is_test_file(path: String) -> bool {
    let p = path.to_lowercase();
    let name = p.rsplit('/').next().unwrap_or("");
    p.starts_with("test/")
        || p.starts_with("tests/")
        || p.contains("/test/")
        || p.contains("/tests/")
        || p.contains("__tests__/")
        || name.contains(".test.")
        || name.contains(".spec.")
        || name.ends_with("tests.swift")
        || name.ends_with("test.swift")
        || name.starts_with("test_")
}

/// The diff of one commit of a pull request, for `PullDiff::replace`.
#[uniffi::export]
pub fn commit_diff_plan(project_id: String, sha: String) -> CallPlan {
    let sha = segment(&sha);
    CallPlan::get(format!(
        "/api/activity/projects/{project_id}/commits/{sha}/diff"
    ))
    .seconds(90)
}

// ---- Viewed ----

/// `<project>#<number>` to path to `<additions>/<deletions>`: the setting `activity.pr.viewed`.
type Ticks = HashMap<String, HashMap<String, String>>;

fn ticks(setting: &str) -> Ticks {
    serde_json::from_str(setting).unwrap_or_default()
}

fn signature(f: &ForgeFileStat) -> String {
    format!("{}/{}", f.additions, f.deletions)
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ViewedFile {
    pub path: String,
    pub viewed: bool,
    /// Pushed to since it was ticked: "Changed", and not counted.
    pub changed: bool,
}

/// The ticks of a pull request (`<project>#<number>`), kept on this device: the host's own record
/// is not read.
#[uniffi::export]
pub fn viewed_files(setting: String, pull: String, files: Vec<ForgeFileStat>) -> Vec<ViewedFile> {
    let all = ticks(&setting);
    let of = all.get(&pull);
    let one = |f: ForgeFileStat| {
        let tick = of.and_then(|t| t.get(&f.path));
        ViewedFile {
            viewed: tick.is_some(),
            changed: tick.is_some_and(|t| *t != signature(&f)),
            path: f.path,
        }
    };
    files.into_iter().map(one).collect()
}

/// The setting once a file is ticked or not.
#[uniffi::export]
pub fn tick_viewed_file(
    setting: String,
    pull: String,
    file: ForgeFileStat,
    viewed: bool,
) -> String {
    let mut all = ticks(&setting);
    let of = all.entry(pull.clone()).or_default();
    if viewed {
        of.insert(file.path.clone(), signature(&file));
    } else {
        of.remove(&file.path);
    }
    if of.is_empty() {
        all.remove(&pull);
    }
    serde_json::to_string(&all).unwrap_or_else(|_| "{}".into())
}

// ---- The diff ----

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullHunk {
    pub header: String,
    pub rows: Vec<DiffRow>,
    /// "L12 to L20", "L3 to L4 (before)": what a quote says of the place.
    pub range: Option<String>,
    /// The lines with their signs, for a quote.
    pub text: String,
}

/// A file of the diff, without its lines.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullDiffFile {
    pub path: String,
    pub status: String,
    pub added: u32,
    pub removed: u32,
    /// False: a binary file, or a change the host did not give.
    pub has_lines: bool,
}

#[derive(Default)]
struct Loaded {
    files: Vec<DiffFile>,
    next_page: Option<u32>,
    document: Option<Arc<DiffDocument>>,
}

/// The diff of a pull request, or of one of its commits, as its pages come.
#[derive(Default, uniffi::Object)]
pub struct PullDiff {
    inner: Mutex<Loaded>,
}

impl PullDiff {
    fn lock(&self) -> MutexGuard<'_, Loaded> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }
}

#[uniffi::export]
impl PullDiff {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    /// `json`: a page (`pull_diff_page_plan`), or the list of files of `commit_diff_plan`. The
    /// first one replaces what is there, a next one adds the files not known yet.
    pub fn add(&self, json: String, first: bool) -> Result<(), LogicError> {
        #[derive(Deserialize)]
        #[serde(untagged)]
        enum Answer {
            Page {
                files: Vec<DiffFile>,
                next_page: Option<u32>,
            },
            Files(Vec<DiffFile>),
        }
        let (files, next_page) = match read(&json)? {
            Answer::Page { files, next_page } => (files, next_page),
            Answer::Files(files) => (files, None),
        };
        let mut s = self.lock();
        if first {
            s.files.clear();
        }
        let known: HashSet<String> = s.files.iter().map(|f| f.path.clone()).collect();
        s.files
            .extend(files.into_iter().filter(|f| !known.contains(&f.path)));
        s.next_page = next_page;
        s.document = None;
        Ok(())
    }

    /// The page to read next; none: everything is there.
    pub fn next_page(&self) -> Option<u32> {
        self.lock().next_page
    }

    pub fn files(&self) -> Vec<PullDiffFile> {
        let one = |f: &DiffFile| PullDiffFile {
            path: f.path.clone(),
            status: f.status.clone(),
            added: f.added,
            removed: f.removed,
            has_lines: !f.hunks.is_empty(),
        };
        self.lock().files.iter().map(one).collect()
    }

    /// `hide_whitespace`: lines that differ only by their blanks read as unchanged.
    pub fn hunks(&self, path: String, split: bool, hide_whitespace: bool) -> Vec<PullHunk> {
        let s = self.lock();
        let Some(file) = s.files.iter().find(|f| f.path == path) else {
            return vec![];
        };
        let hunk = |(i, h): (usize, &DiffHunk)| {
            let lines = if hide_whitespace {
                without_whitespace(&h.lines)
            } else {
                h.lines.clone()
            };
            let prefix = format!("{path}#{i}");
            PullHunk {
                header: h.header.clone(),
                range: hunk_range(&lines),
                text: hunk_text(&lines),
                rows: if split {
                    split_rows(&lines, &prefix)
                } else {
                    stacked_rows(&lines, &prefix)
                },
            }
        };
        file.hunks.iter().enumerate().map(hunk).collect()
    }

    /// The same diff for `review_guide_rows`.
    pub fn document(&self) -> Arc<DiffDocument> {
        let mut s = self.lock();
        let files = s.files.clone();
        s.document
            .get_or_insert_with(|| Arc::new(DiffDocument::of(files)))
            .clone()
    }

    /// Where each review thread goes: under its line, at the foot of its file, or after the files.
    pub fn place_threads(&self, threads: Vec<PullThread>) -> Vec<PlacedThread> {
        let s = self.lock();
        let place = |t: &PullThread| {
            let Some(f) = s.files.iter().find(|f| f.path == t.path) else {
                return ThreadPlace::OffDiff;
            };
            let lines = f.hunks.iter().flat_map(|h| &h.lines);
            match lines
                .into_iter()
                .any(|l| is_line_of(t, l.old_line, l.new_line))
            {
                true => ThreadPlace::Line,
                false => ThreadPlace::FileFoot,
            }
        };
        threads
            .into_iter()
            .map(|t| PlacedThread {
                place: place(&t),
                thread: t,
            })
            .collect()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ThreadPlace {
    Line,
    FileFoot,
    OffDiff,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PlacedThread {
    pub thread: PullThread,
    pub place: ThreadPlace,
}

fn is_line_of(t: &PullThread, old: Option<u32>, new: Option<u32>) -> bool {
    let Some(n) = t.line else { return false };
    if t.side == "LEFT" {
        new.is_none() && old.map(u64::from) == Some(n)
    } else {
        new.map(u64::from) == Some(n)
    }
}

/// Whether a thread stands under this line of the diff.
#[uniffi::export]
pub fn thread_is_on_line(thread: PullThread, line: DiffCell) -> bool {
    is_line_of(&thread, line.old_line, line.new_line)
}

/// The place of a comment on a line.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReviewLine {
    /// "src/a.rs:12".
    pub place: String,
    pub path: String,
    pub line: u32,
    /// RIGHT, or LEFT for a deleted line.
    pub side: String,
}

#[uniffi::export]
pub fn review_line(path: String, line: DiffCell) -> ReviewLine {
    let n = line.new_line.or(line.old_line).unwrap_or(0);
    let left = line.new_line.is_none();
    ReviewLine {
        place: format!("{path}:{n}"),
        path,
        line: n,
        side: if left { "LEFT" } else { "RIGHT" }.into(),
    }
}

/// "Add to agent" on a line or a block.
#[uniffi::export]
pub fn quote_pull_code(number: u64, place: String, code: String) -> String {
    format!("PR #{number} {place}\n```\n{code}\n```")
}

/// Deleted lines that come back with other blanks only read as one unchanged line.
fn without_whitespace(lines: &[DiffLine]) -> Vec<DiffLine> {
    let run = |from: usize, kind: DiffLineKind| {
        from + lines[from..].iter().take_while(|l| l.kind == kind).count()
    };
    let bare =
        |l: &DiffLine| -> String { l.content.chars().filter(|c| !c.is_whitespace()).collect() };
    let mut out = Vec::new();
    let mut i = 0;
    while i < lines.len() {
        if lines[i].kind != DiffLineKind::Del {
            out.push(lines[i].clone());
            i += 1;
            continue;
        }
        let mid = run(i, DiffLineKind::Del);
        let end = run(mid, DiffLineKind::Add);
        let (gone, come) = (&lines[i..mid], &lines[mid..end]);
        let same =
            gone.len() == come.len() && gone.iter().zip(come).all(|(a, b)| bare(a) == bare(b));
        if same {
            out.extend(gone.iter().zip(come).map(|(a, b)| DiffLine {
                kind: DiffLineKind::Context,
                old_line: a.old_line,
                new_line: b.new_line,
                content: b.content.clone(),
            }));
        } else {
            out.extend_from_slice(&lines[i..end]);
        }
        i = end;
    }
    out
}

fn hunk_range(lines: &[DiffLine]) -> Option<String> {
    let ends = |numbers: Vec<u32>| Some((*numbers.iter().min()?, *numbers.iter().max()?));
    let of = |kind: DiffLineKind, new: bool| {
        let n = |l: &DiffLine| if new { l.new_line } else { l.old_line };
        ends(
            lines
                .iter()
                .filter(|l| l.kind == kind)
                .filter_map(n)
                .collect(),
        )
    };
    if let Some((a, b)) = of(DiffLineKind::Add, true) {
        return Some(format!("L{a} to L{b}"));
    }
    if let Some((a, b)) = of(DiffLineKind::Del, false) {
        return Some(format!("L{a} to L{b} (before)"));
    }
    ends(lines.iter().filter_map(|l| l.new_line).collect()).map(|(a, b)| format!("L{a} to L{b}"))
}

fn hunk_text(lines: &[DiffLine]) -> String {
    let line = |l: &DiffLine| {
        let sign = match l.kind {
            DiffLineKind::Add => '+',
            DiffLineKind::Del => '-',
            DiffLineKind::Context => ' ',
        };
        format!("{sign}{}", l.content)
    };
    lines.iter().map(line).collect::<Vec<_>>().join("\n")
}

/// Title and text when the diff could not be read.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiffFailure {
    pub title: String,
    pub text: String,
}

#[uniffi::export]
pub fn pull_diff_failure(error: String, provider: String) -> DiffFailure {
    let limits = [
        "rate limit",
        "rate-limit",
        "rate_limit",
        "too many requests",
    ];
    if has_word(&error.to_lowercase(), &limits) {
        return DiffFailure {
            title: format!("{provider} rate limit reached"),
            text: format!(
                "{provider} is temporarily limiting requests, so this diff couldn't be loaded. Try again after the limit resets, or view the changes on {provider}."
            ),
        };
    }
    DiffFailure {
        title: "Couldn't load the changes".into(),
        text: format!(
            "The environment couldn't load this pull request's diff. Try again, or view the changes on {provider}."
        ),
    }
}

/// `rate limit` alone, `rate-limited`, `rate_limited`, `too many requests`, as whole words.
fn has_word(text: &str, limits: &[&str; 4]) -> bool {
    let part = |c: Option<char>| c.is_some_and(|c| c.is_alphanumeric() || c == '_');
    limits.iter().any(|w| {
        text.match_indices(w).any(|(at, _)| {
            let rest = &text[at + w.len()..];
            // The forms with a dash or a low line are "limited".
            let rest = match w.contains(['-', '_']) {
                true => match rest.strip_prefix("ed") {
                    Some(r) => r,
                    None => return false,
                },
                false => rest,
            };
            !part(text[..at].chars().next_back()) && !part(rest.chars().next())
        })
    })
}

/// Whether a file of the diff changed for the host but came without its lines.
#[uniffi::export]
pub fn withheld_files(files: Vec<PullDiffFile>, listed: Vec<ForgeFileStat>) -> bool {
    let changed: HashSet<&str> = listed
        .iter()
        .filter(|f| f.additions + f.deletions > 0)
        .map(|f| f.path.as_str())
        .collect();
    files
        .iter()
        .any(|f| !f.has_lines && changed.contains(f.path.as_str()))
}

/// Sign of a line.
#[uniffi::export]
pub fn diff_sign(kind: DiffLineType) -> String {
    match kind {
        DiffLineType::Added => "+",
        DiffLineType::Deleted => "-",
        DiffLineType::Context => " ",
    }
    .into()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::git::pull_threads;
    use serde_json::{Value, json};

    fn line(kind: &str, old: Option<u32>, new: Option<u32>, text: &str) -> Value {
        json!({"kind": kind, "old_line": old, "new_line": new, "content": text})
    }
    fn file(path: &str, lines: Vec<Value>) -> Value {
        let hunks: Vec<Value> = match lines.is_empty() {
            true => vec![],
            false => vec![json!({"header": "@@", "lines": lines})],
        };
        json!({"path": path, "status": "modified", "added": 1, "removed": 1, "hunks": hunks})
    }
    fn diff(files: Vec<Value>) -> PullDiff {
        let d = PullDiff::new();
        d.add(json!(files).to_string(), true).unwrap();
        d
    }
    fn stat(path: &str, additions: u32) -> ForgeFileStat {
        ForgeFileStat {
            path: path.into(),
            additions,
            deletions: 0,
        }
    }

    #[test]
    fn tests_by_the_rule_of_the_tab() {
        for (path, test) in [
            ("tests/a.rs", true),
            ("src/__tests__/a.js", true),
            ("a/Tests/x.swift", true),
            ("ui.spec.ts", true),
            ("LoginTests.swift", true),
            ("test_a.py", true),
            ("src/a_test.go", false),
            ("src/contest/a.rs", false),
        ] {
            assert_eq!(pull_is_test_file(path.into()), test, "{path}");
        }
    }

    #[test]
    fn ticks_follow_the_size_of_a_file() {
        let set = tick_viewed_file("{}".into(), "p#1".into(), stat("a", 3), true);
        let of = |n| viewed_files(set.clone(), "p#1".into(), vec![stat("a", n)]).remove(0);
        assert_eq!((of(3).viewed, of(3).changed), (true, false));
        assert_eq!((of(4).viewed, of(4).changed), (true, true));
        assert!(!viewed_files(set.clone(), "p#2".into(), vec![stat("a", 3)])[0].viewed);
        assert_eq!(
            tick_viewed_file(set, "p#1".into(), stat("a", 3), false),
            "{}"
        );
    }

    #[test]
    fn pages_add_up() {
        let page = |path: &str, next: Option<u32>| {
            json!({"files": [file(path, vec![])], "next_page": next}).to_string()
        };
        let d = PullDiff::new();
        d.add(page("a", Some(2)), true).unwrap();
        assert_eq!(d.next_page(), Some(2));
        d.add(page("a", Some(3)), false).unwrap();
        d.add(page("b", None), false).unwrap();
        assert_eq!((d.files().len(), d.next_page()), (2, None));
        assert!(!d.files()[0].has_lines);
        d.add(page("c", None), true).unwrap();
        assert_eq!(d.files().len(), 1);
        assert_eq!(d.document().files().len(), 1);
        assert!(withheld_files(d.files(), vec![stat("c", 1)]));
        assert!(!withheld_files(d.files(), vec![stat("c", 0)]));
        assert!(d.add("no".into(), false).is_err());
    }

    #[test]
    fn whitespace_changes_read_as_unchanged() {
        let d = diff(vec![file(
            "a",
            vec![
                line("del", Some(1), None, "a b"),
                line("add", None, Some(1), "ab"),
                line("context", Some(2), Some(2), "x"),
                line("del", Some(3), None, "y"),
                line("add", None, Some(3), "z"),
            ],
        )]);
        let rows = |hide| d.hunks("a".into(), false, hide).remove(0).rows;
        assert_eq!((rows(false).len(), rows(true).len()), (5, 4));
        let first = rows(true).remove(0).left.unwrap();
        assert_eq!(first.kind, DiffLineType::Context);
        assert_eq!((first.old_line, first.text.as_str()), (Some(1), "ab"));
        assert_eq!(d.hunks("a".into(), true, true)[0].rows.len(), 3);
    }

    #[test]
    fn a_block_says_its_place_and_its_text() {
        let of = |lines| {
            let h = diff(vec![file("a", lines)]).hunks("a".into(), false, false);
            (h[0].range.clone(), h[0].text.clone())
        };
        let (range, text) = of(vec![
            line("context", Some(1), Some(1), "x"),
            line("del", Some(2), None, "y"),
            line("add", None, Some(2), "z"),
            line("add", None, Some(3), "w"),
        ]);
        assert_eq!(range.as_deref(), Some("L2 to L3"));
        assert_eq!(text, " x\n-y\n+z\n+w");
        let (range, _) = of(vec![line("del", Some(2), None, "y")]);
        assert_eq!(range.as_deref(), Some("L2 to L2 (before)"));
        let (range, _) = of(vec![line("context", Some(4), Some(5), "y")]);
        assert_eq!(range.as_deref(), Some("L5 to L5"));
        assert_eq!(of(vec![line("context", None, None, "y")]).0, None);
    }

    #[test]
    fn threads_go_under_their_line() {
        let d = diff(vec![file(
            "a",
            vec![
                line("del", Some(2), None, "y"),
                line("add", None, Some(2), "z"),
            ],
        )]);
        let thread = |path: &str, n: Option<u64>, side: &str| {
            json!({"id": "t", "resolved": false, "outdated": false, "path": path, "line": n,
                "side": side, "total_comments": 1, "comments": []})
        };
        let all = json!([
            thread("a", Some(2), "RIGHT"),
            thread("a", Some(2), "LEFT"),
            thread("a", Some(9), "RIGHT"),
            thread("a", None, "RIGHT"),
            thread("b", Some(2), "RIGHT")
        ]);
        let threads = pull_threads(all.to_string(), 0).unwrap();
        let places: Vec<ThreadPlace> = d
            .place_threads(threads.clone())
            .into_iter()
            .map(|t| t.place)
            .collect();
        use ThreadPlace::*;
        assert_eq!(places, [Line, Line, FileFoot, FileFoot, OffDiff]);
        let rows = d.hunks("a".into(), false, false).remove(0).rows;
        let cell = |i: usize| rows[i].left.clone().unwrap();
        assert!(thread_is_on_line(threads[0].clone(), cell(1)));
        assert!(!thread_is_on_line(threads[0].clone(), cell(0)));
        assert!(thread_is_on_line(threads[1].clone(), cell(0)));
        let left = review_line("a".into(), cell(0));
        assert_eq!((left.place.as_str(), left.side.as_str()), ("a:2", "LEFT"));
        assert_eq!(review_line("a".into(), cell(1)).side, "RIGHT");
        assert_eq!(
            quote_pull_code(7, left.place, "y".into()),
            "PR #7 a:2\n```\ny\n```"
        );
    }

    #[test]
    fn a_failure_names_the_limit() {
        let limited = |e: &str| {
            pull_diff_failure(e.into(), "GitHub".into())
                .title
                .starts_with("GitHub rate")
        };
        assert!(limited("API Rate limit exceeded"));
        assert!(limited("you are rate-limited") && limited("rate_limited"));
        assert!(limited("429 Too Many Requests"));
        assert!(!limited("rate-limit") && !limited("crate limits") && !limited("boom"));
    }
}
