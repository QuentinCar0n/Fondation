//! The lines of a file, stacked or side by side.

use fondation_protocol::{DiffFile, DiffLine, DiffLineKind};

use super::files::DiffFileSummary;
use crate::logic::error::LogicError;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DiffLineType {
    Context,
    Added,
    Deleted,
}

/// One side of a row.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiffCell {
    pub kind: DiffLineType,
    pub old_line: Option<u32>,
    pub new_line: Option<u32>,
    /// The code; an empty line draws one space.
    pub text: String,
    /// Key of the comments of this line: `<path>#<hunk>#<row>`, with `#L` or `#R` side by side.
    pub key: String,
}

/// A row: `left` alone when stacked; both sides when side by side, none for an empty half.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiffRow {
    pub left: Option<DiffCell>,
    pub right: Option<DiffCell>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiffHunkRows {
    pub header: String,
    pub rows: Vec<DiffRow>,
}

/// A loaded diff. The lines cross the FFI one file at a time, when the file is open.
#[derive(uniffi::Object)]
pub struct DiffDocument {
    files: Vec<DiffFile>,
}

#[uniffi::export]
impl DiffDocument {
    /// `json` is the answer of `GET /api/threads/<id>/diff`.
    #[uniffi::constructor]
    pub fn parse(json: String) -> Result<Self, LogicError> {
        let files = serde_json::from_str(&json).map_err(LogicError::json)?;
        Ok(Self { files })
    }

    pub fn files(&self) -> Vec<DiffFileSummary> {
        let summary = |f: &DiffFile| DiffFileSummary {
            path: f.path.clone(),
            status: f.status.clone(),
            added: f.added,
            removed: f.removed,
        };
        self.files.iter().map(summary).collect()
    }

    /// Rows of one file; nothing for a path that is not in the diff.
    pub fn rows(&self, path: String, split: bool) -> Vec<DiffHunkRows> {
        let Some(file) = self.files.iter().find(|f| f.path == path) else {
            return Vec::new();
        };
        let hunk = |(i, h): (usize, &fondation_protocol::DiffHunk)| {
            let prefix = format!("{path}#{i}");
            DiffHunkRows {
                header: h.header.clone(),
                rows: if split {
                    split_rows(&h.lines, &prefix)
                } else {
                    stacked_rows(&h.lines, &prefix)
                },
            }
        };
        file.hunks.iter().enumerate().map(hunk).collect()
    }
}

impl DiffDocument {
    pub(crate) fn of(files: Vec<DiffFile>) -> Self {
        Self { files }
    }

    pub(crate) fn file(&self, path: &str) -> Option<&DiffFile> {
        self.files.iter().find(|f| f.path == path)
    }
}

fn cell(line: &DiffLine, key: String) -> DiffCell {
    DiffCell {
        kind: match line.kind {
            DiffLineKind::Context => DiffLineType::Context,
            DiffLineKind::Add => DiffLineType::Added,
            DiffLineKind::Del => DiffLineType::Deleted,
        },
        old_line: line.old_line,
        new_line: line.new_line,
        text: line.content.clone(),
        key,
    }
}

pub(crate) fn stacked_rows(lines: &[DiffLine], prefix: &str) -> Vec<DiffRow> {
    let row = |(i, line): (usize, &DiffLine)| DiffRow {
        left: Some(cell(line, format!("{prefix}#{i}"))),
        right: None,
    };
    lines.iter().enumerate().map(row).collect()
}

/// `splitRows`: deleted and added lines that follow each other face each other.
pub(crate) fn split_rows(lines: &[DiffLine], prefix: &str) -> Vec<DiffRow> {
    let mut pairs: Vec<(Option<&DiffLine>, Option<&DiffLine>)> = Vec::new();
    let (mut dels, mut adds) = (Vec::new(), Vec::new());
    let mut flush = |dels: &mut Vec<_>, adds: &mut Vec<_>, same: Option<_>| {
        for i in 0..dels.len().max(adds.len()) {
            pairs.push((dels.get(i).copied(), adds.get(i).copied()));
        }
        dels.clear();
        adds.clear();
        if same.is_some() {
            pairs.push((same, same));
        }
    };
    for line in lines {
        match line.kind {
            DiffLineKind::Del => {
                if !adds.is_empty() {
                    flush(&mut dels, &mut adds, None);
                }
                dels.push(line);
            }
            DiffLineKind::Add => adds.push(line),
            DiffLineKind::Context => flush(&mut dels, &mut adds, Some(line)),
        }
    }
    flush(&mut dels, &mut adds, None);
    let row = |(i, (left, right)): (usize, (Option<&DiffLine>, Option<&DiffLine>))| DiffRow {
        left: left.map(|l| cell(l, format!("{prefix}#{i}#L"))),
        right: right.map(|r| cell(r, format!("{prefix}#{i}#R"))),
    };
    pairs.into_iter().enumerate().map(row).collect()
}
