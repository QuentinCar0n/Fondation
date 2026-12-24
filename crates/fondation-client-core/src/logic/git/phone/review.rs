//! The Review screen: the diff as one list of rows, lines selected by a tap or a range, and what
//! goes to the message (`MobileScreensReview.swift`).

use std::sync::Mutex;

use fondation_protocol::{DiffFile, DiffLineKind};

use super::name_and_folder;
use crate::logic::citations::{ComposerContextRecord, new_composer_context};
use crate::logic::diff::DiffLineType;
use crate::logic::error::LogicError;
use crate::logic::plan::{CallPlan, counted, read};
use crate::logic::swift_text::trim_lines;

/// Rows shown at most: files, hunk headers and lines together.
const MAX_ROWS: usize = 4000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ReviewRowKind {
    File,
    Hunk,
    Line,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReviewRow {
    pub id: u32,
    pub file: String,
    pub kind: ReviewRowKind,
    /// The path, the header of the hunk, or the code.
    pub text: String,
    pub line: DiffLineType,
    /// The new number, else the old one.
    pub number: Option<u32>,
    /// Lines of the file, on its header.
    pub added: u32,
    pub removed: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReviewFile {
    pub path: String,
    pub name: String,
    pub folder: String,
    pub added: u32,
    pub removed: u32,
    /// Row of its header; none when the list stops before it.
    pub row: Option<u32>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ReviewContent {
    pub rows: Vec<ReviewRow>,
    pub files: Vec<ReviewFile>,
    pub hidden_tests: u32,
    /// The rest of a diff too large to show in full is not in `rows`.
    pub shown_of_partial: Option<u32>,
    pub added: u32,
    pub removed: u32,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ReviewSelection {
    /// A range was started by a long press and waits for its end.
    pub pending: Option<u32>,
    pub first: Option<u32>,
    pub last: Option<u32>,
    pub lines: u32,
    /// "main.rs:12-18".
    pub range: String,
    /// "Tap another line to select a range", or "7 lines".
    pub hint: String,
    /// "Lines 12-18", over the comment.
    pub title: String,
    pub file_name: String,
    pub preview: String,
}

#[derive(Default)]
struct Marks {
    anchor: Option<u32>,
    range: Option<(u32, u32)>,
    pending: Option<u32>,
}

/// One loaded diff with what is selected in it.
#[derive(uniffi::Object)]
pub struct ReviewSession {
    content: ReviewContent,
    marks: Mutex<Marks>,
}

/// `isTestFile` of this screen. The panel and the pull requests have their own rule.
fn is_test(path: &str) -> bool {
    let path = path.to_lowercase();
    let name = path.rsplit('/').next().unwrap_or("");
    path.split('/').any(|p| {
        matches!(
            p,
            "test" | "tests" | "__tests__" | "spec" | "specs" | "__mocks__"
        )
    }) || [".test.", ".spec.", "_test."]
        .iter()
        .any(|m| name.contains(m))
        || name.ends_with("tests.swift")
        || name.ends_with("test.swift")
}

fn sign(kind: DiffLineType) -> char {
    match kind {
        DiffLineType::Added => '+',
        DiffLineType::Deleted => '-',
        DiffLineType::Context => ' ',
    }
}

#[uniffi::export]
impl ReviewSession {
    /// `json`: the answer of `review_plan`.
    #[uniffi::constructor]
    pub fn new(json: String, hide_tests: bool) -> Result<Self, LogicError> {
        Ok(Self::build(read(&json)?, hide_tests, MAX_ROWS))
    }

    pub fn content(&self) -> ReviewContent {
        self.content.clone()
    }

    /// A tap: a line, then the other end of a range in the same file.
    pub fn press(&self, row: u32) -> ReviewSelection {
        let mut m = self.marks.lock().unwrap_or_else(|e| e.into_inner());
        let same_file = |a: u32| self.file_of(a).is_some() && self.file_of(a) == self.file_of(row);
        let range = |a: u32| Some((a.min(row), a.max(row)));
        let pending = m.pending.take();
        if let Some(start) = pending.filter(|p| same_file(*p)) {
            m.range = range(start);
            m.anchor = None;
        } else if let Some(a) = m.anchor.filter(|a| *a != row && same_file(*a)) {
            m.range = range(a);
            m.anchor = None;
        } else {
            m.anchor = Some(row);
            m.range = Some((row, row));
        }
        self.selection_of(&m)
    }

    /// A long press: the next tap in this file ends the range.
    pub fn start_range(&self, row: u32) -> ReviewSelection {
        let mut m = self.marks.lock().unwrap_or_else(|e| e.into_inner());
        *m = Marks {
            pending: Some(row),
            ..Default::default()
        };
        self.selection_of(&m)
    }

    pub fn clear(&self) -> ReviewSelection {
        *self.marks.lock().unwrap_or_else(|e| e.into_inner()) = Marks::default();
        ReviewSelection::default()
    }

    /// The selected lines for the message, with `comment` when there is one; none without a
    /// selection.
    pub fn context(&self, comment: Option<String>) -> Option<ComposerContextRecord> {
        let m = self.marks.lock().unwrap_or_else(|e| e.into_inner());
        let rows = self.selected(&m);
        let first = rows.first()?;
        let numbers: Vec<u32> = rows.iter().filter_map(|r| r.number).collect();
        let place = match rows.len() {
            1 => format!("L{}", text(first.number)),
            _ => format!(
                "L{}-L{}",
                text(numbers.first().copied()),
                text(numbers.last().copied())
            ),
        };
        let lines: Vec<String> = rows
            .iter()
            .map(|r| format!("{}{}", sign(r.line), r.text))
            .collect();
        let lines = lines.join("\n");
        let quote = format!("```diff {}:{place}\n{lines}\n```", first.file);
        let comment = comment
            .map(|c| trim_lines(&c).to_string())
            .filter(|c| !c.is_empty());
        let mut record = new_composer_context("review-comment".into());
        record.path = Some(first.file.clone());
        record.text = Some(lines);
        record.prompt = Some(match &comment {
            Some(c) => format!("{quote}\n{c}"),
            None => quote,
        });
        record.comment = comment;
        Some(record)
    }
}

fn text(n: Option<u32>) -> String {
    n.map(|n| n.to_string()).unwrap_or_default()
}

impl ReviewSession {
    fn build(files: Vec<DiffFile>, hide_tests: bool, max: usize) -> Self {
        let total = files.len();
        let shown: Vec<DiffFile> = files
            .into_iter()
            .filter(|f| !(hide_tests && is_test(&f.path)))
            .collect();
        let mut c = ReviewContent {
            hidden_tests: (total - shown.len()) as u32,
            added: shown.iter().map(|f| f.added).sum(),
            removed: shown.iter().map(|f| f.removed).sum(),
            ..Default::default()
        };
        let mut all = 0;
        for f in &shown {
            let (name, folder) = name_and_folder(&f.path);
            let header = (all < max).then_some(all as u32);
            c.files.push(ReviewFile {
                path: f.path.clone(),
                name,
                folder,
                added: f.added,
                removed: f.removed,
                row: header,
            });
            let mut push = |kind, text: &str, line, number| {
                if all < max {
                    let counts = if kind == ReviewRowKind::File {
                        (f.added, f.removed)
                    } else {
                        (0, 0)
                    };
                    c.rows.push(ReviewRow {
                        id: all as u32,
                        file: f.path.clone(),
                        kind,
                        text: text.into(),
                        line,
                        number,
                        added: counts.0,
                        removed: counts.1,
                    });
                }
                all += 1;
            };
            push(ReviewRowKind::File, &f.path, DiffLineType::Context, None);
            for h in &f.hunks {
                push(ReviewRowKind::Hunk, &h.header, DiffLineType::Context, None);
                for l in &h.lines {
                    let kind = match l.kind {
                        DiffLineKind::Add => DiffLineType::Added,
                        DiffLineKind::Del => DiffLineType::Deleted,
                        DiffLineKind::Context => DiffLineType::Context,
                    };
                    push(
                        ReviewRowKind::Line,
                        &l.content,
                        kind,
                        l.new_line.or(l.old_line),
                    );
                }
            }
        }
        c.shown_of_partial = (all > max).then_some(max as u32);
        Self {
            content: c,
            marks: Mutex::default(),
        }
    }

    fn file_of(&self, row: u32) -> Option<&str> {
        self.content.rows.get(row as usize).map(|r| r.file.as_str())
    }

    fn selected(&self, m: &Marks) -> Vec<&ReviewRow> {
        let Some((a, b)) = m.range else {
            return vec![];
        };
        let rows = self.content.rows.iter();
        rows.skip(a as usize)
            .take((b - a) as usize + 1)
            .filter(|r| r.kind == ReviewRowKind::Line)
            .collect()
    }

    fn selection_of(&self, m: &Marks) -> ReviewSelection {
        let rows = self.selected(m);
        let Some(first) = rows.first() else {
            return ReviewSelection {
                pending: m.pending,
                ..Default::default()
            };
        };
        let numbers: Vec<u32> = rows.iter().filter_map(|r| r.number).collect();
        let (from, to) = (numbers.first().copied(), numbers.last().copied());
        let file_name = name_and_folder(&first.file).0;
        let one = rows.len() == 1;
        ReviewSelection {
            pending: m.pending,
            first: m.range.map(|r| r.0),
            last: m.range.map(|r| r.1),
            lines: rows.len() as u32,
            range: if one {
                format!("{file_name}:{}", text(from))
            } else {
                format!("{file_name}:{}-{}", text(from), text(to))
            },
            hint: if one {
                "Tap another line to select a range".into()
            } else {
                format!("{} lines", rows.len())
            },
            title: match (from, to) {
                (Some(n), _) if one => format!("Line {n}"),
                (None, _) if one => "File comment".into(),
                (Some(a), Some(b)) if a < b => format!("Lines {a}-{b}"),
                _ => format!("{} lines selected", rows.len()),
            },
            file_name,
            preview: rows
                .iter()
                .map(|r| r.text.as_str())
                .collect::<Vec<_>>()
                .join("\n"),
        }
    }
}

/// `scope`: changes, uncommitted or turn. `repository`: the relative path, none for all.
#[uniffi::export]
pub fn review_plan(thread_id: String, scope: String, repository: Option<String>) -> CallPlan {
    CallPlan::get(format!("/api/threads/{thread_id}/diff"))
        .query("scope", scope)
        .query("base", "auto")
        .maybe("repo", repository)
        .seconds(60)
}

/// "+12 · -3 · 1 comment"; empty without files.
#[uniffi::export]
pub fn review_subtitle(content: ReviewTotals, comments: u32) -> String {
    if content.files == 0 {
        return String::new();
    }
    let mut out = format!("+{} · -{}", content.added, content.removed);
    if comments > 0 {
        let comments = counted(comments as usize, "comment", "comments");
        out.push_str(&format!(" · {comments}"));
    }
    out
}

/// What the subtitle counts. `files`: hidden ones included.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct ReviewTotals {
    pub files: u32,
    pub added: u32,
    pub removed: u32,
}

#[cfg(test)]
mod tests {
    use super::*;

    const DIFF: &str = r#"[{"path":"src/a.rs","status":"M","added":1,"removed":1,"hunks":[
        {"header":"@@ -1,2 +1,2 @@","lines":[
          {"kind":"context","old_line":1,"new_line":1,"content":"fn a() {"},
          {"kind":"del","old_line":2,"new_line":null,"content":"  old"},
          {"kind":"add","old_line":null,"new_line":2,"content":"  new"}]}]},
        {"path":"tests/b.rs","status":"A","added":1,"removed":0,"hunks":[
        {"header":"@@ -0,0 +1 @@","lines":[
          {"kind":"add","old_line":null,"new_line":1,"content":"x"}]}]}]"#;

    #[test]
    fn rows_and_hidden_tests() {
        let s = ReviewSession::new(DIFF.into(), false).unwrap();
        let c = s.content();
        assert_eq!(c.rows.len(), 8);
        assert_eq!(c.files[1].row, Some(5));
        assert_eq!(
            (c.files[0].name.as_str(), c.files[0].folder.as_str()),
            ("a.rs", "src")
        );
        assert_eq!((c.added, c.removed, c.hidden_tests), (2, 1, 0));
        let hidden = ReviewSession::new(DIFF.into(), true).unwrap().content();
        assert_eq!(
            (hidden.files.len(), hidden.hidden_tests, hidden.added),
            (1, 1, 1)
        );
        let totals = ReviewTotals {
            files: 2,
            added: 2,
            removed: 1,
        };
        assert_eq!(review_subtitle(totals, 0), "+2 · -1");
        assert_eq!(review_subtitle(totals, 1), "+2 · -1 · 1 comment");
        assert!(is_test("a/b_test.go") && is_test("X/FooTests.swift") && !is_test("a/latest.go"));
    }

    #[test]
    fn a_large_diff_stops() {
        let files: Vec<DiffFile> = serde_json::from_str(DIFF).unwrap();
        let c = ReviewSession::build(files, false, 3).content();
        assert_eq!((c.rows.len(), c.shown_of_partial), (3, Some(3)));
        assert_eq!(c.files.len(), 2);
        assert_eq!(c.files[1].row, None);
    }

    #[test]
    fn selection() {
        let s = ReviewSession::new(DIFF.into(), false).unwrap();
        let one = s.press(3);
        assert_eq!((one.first, one.last, one.lines), (Some(3), Some(3), 1));
        assert_eq!(
            (one.range.as_str(), one.title.as_str()),
            ("a.rs:2", "Line 2")
        );
        let range = s.press(2);
        assert_eq!((range.first, range.last), (Some(2), Some(3)));
        assert_eq!(range.hint, "2 lines");
        // A third tap starts again.
        assert_eq!(s.press(4).lines, 1);
        // The other file is another selection.
        assert_eq!(s.press(7).range, "b.rs:1");
        let pending = s.start_range(2);
        assert_eq!((pending.pending, pending.lines), (Some(2), 0));
        let all = s.press(4);
        assert_eq!(
            (all.pending, all.lines, all.title.as_str()),
            (None, 3, "Lines 1-2")
        );
        let quote = s.context(None).unwrap();
        assert_eq!(
            quote.prompt.as_deref(),
            Some("```diff src/a.rs:L1-L2\n fn a() {\n-  old\n+  new\n```")
        );
        assert_eq!(quote.comment, None);
        let comment = s.context(Some(" Why?\n".into())).unwrap();
        assert_eq!(comment.comment.as_deref(), Some("Why?"));
        assert!(comment.prompt.unwrap().ends_with("```\nWhy?"));
        assert_eq!(s.clear(), ReviewSelection::default());
        assert!(s.context(None).is_none());
    }
}
