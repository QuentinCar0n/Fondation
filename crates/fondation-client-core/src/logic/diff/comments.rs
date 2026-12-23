//! Comments on lines and files, as they go to the composer.

use super::rows::{DiffCell, DiffLineType};
use crate::logic::swift_text::{trim, trim_lines};

/// A comment kept under its line.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiffLineComment {
    /// `DiffCell.key` of the line.
    pub key: String,
    pub text: String,
    /// What was added to the composer. Deleting the comment takes exactly this text out again.
    pub block: String,
}

/// `sendLineComment`; none for a blank comment.
#[uniffi::export]
pub fn diff_line_comment(path: String, line: DiffCell, comment: String) -> Option<DiffLineComment> {
    let text = trim_lines(&comment);
    if text.is_empty() {
        return None;
    }
    let place = match line.new_line.or(line.old_line) {
        Some(n) => format!("{path}:{n}"),
        None => path,
    };
    let side = if line.kind == DiffLineType::Deleted {
        " (deleted)"
    } else {
        ""
    };
    let quoted = if line.text.is_empty() {
        String::new()
    } else {
        format!("\n```\n{}\n```", line.text)
    };
    Some(DiffLineComment {
        block: format!("Comment on `{place}`{side}:{quoted}\n{text}"),
        text: text.to_string(),
        key: line.key,
    })
}

/// The message of the field under a file: "Review on `<path>`: <text>"; none for a blank text.
#[uniffi::export]
pub fn diff_file_comment(path: String, text: String) -> Option<String> {
    (!trim(&text).is_empty()).then(|| format!("Review on `{path}`: {text}"))
}
