//! Very large messages (`MarkdownLargeText.swift`).

use crate::logic::swift_text::{count, prefix};

/// Bytes above which a message is not parsed at once.
const THRESHOLD: usize = 200_000;
/// Characters of the plain preview.
const PREVIEW: usize = 20_000;

/// A message shown as plain text until the user asks for the full one.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownLargePreview {
    pub preview: String,
    /// "Large message (1.2 MB), shown as plain text."
    pub notice: String,
}

pub(crate) fn preview(source: &str) -> Option<MarkdownLargePreview> {
    if source.len() <= THRESHOLD {
        return None;
    }
    let head = prefix(source, PREVIEW);
    // Cut at a line end when there is one in the second half.
    let line_end = head
        .rfind('\n')
        .filter(|at| count(&head[..*at]) > PREVIEW / 2);
    let size = file_size(source.len() as u64);
    Some(MarkdownLargePreview {
        preview: head[..line_end.unwrap_or(head.len())].to_string(),
        notice: format!("Large message ({size}), shown as plain text."),
    })
}

/// `ByteCountFormatter` with the file style, in English: decimal units, no decimal for bytes and KB,
/// one for MB, two above.
pub(crate) fn file_size(bytes: u64) -> String {
    match bytes {
        0 => return "Zero KB".into(),
        1 => return "1 byte".into(),
        2..=999 => return format!("{bytes} bytes"),
        _ => {}
    }
    let units = [("KB", 0), ("MB", 1), ("GB", 2), ("TB", 2), ("PB", 2)];
    let mut value = bytes as f64;
    let mut text = String::new();
    for (unit, digits) in units {
        value /= 1000.0;
        let number = format!("{value:.digits$}");
        let number = match number.contains('.') {
            true => number.trim_end_matches('0').trim_end_matches('.'),
            false => &number,
        };
        text = format!("{number} {unit}");
        if number.parse::<f64>().is_ok_and(|n| n < 1000.0) {
            break;
        }
    }
    text
}
