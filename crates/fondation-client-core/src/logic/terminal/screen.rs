//! The text of a terminal: snapshot, changed rows, cursor and links.

use std::sync::{LazyLock, Mutex};

use regex::Regex;
use serde_json::{Map, Value};
use unicode_segmentation::UnicodeSegmentation;

use crate::client::lock;
use crate::logic::fields::Fields;
use crate::logic::swift;

/// A link of a row, in UTF-16 units.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TerminalLink {
    pub start: u32,
    pub length: u32,
    pub url: String,
}

/// A row ready to draw.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TerminalRow {
    /// Never empty: an empty row is a space. With the cursor, the row reaches it.
    pub text: String,
    /// The character under the cursor, drawn inverted, in UTF-16 units.
    pub cursor_start: Option<u32>,
    pub cursor_length: u32,
    /// None on the row of the cursor.
    pub links: Vec<TerminalLink>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct TerminalView {
    pub cols: u16,
    pub rows: u16,
    pub lines: Vec<TerminalRow>,
}

#[derive(Default)]
struct Screen {
    known: bool,
    cols: u16,
    rows: u16,
    cursor: (u16, u16),
    lines: Vec<String>,
}

/// The screen of one terminal: `GET /api/terminals/{id}/snapshot`, then the events
/// `terminal_grid_diff` that name it.
#[derive(Default, uniffi::Object)]
pub struct TerminalScreen {
    inner: Mutex<Screen>,
}

/// `Int as?`, then `UInt16(clamping:)`.
fn cell(o: &Map<String, Value>, key: &str) -> u16 {
    let n = o.get(key).and_then(swift::as_int).unwrap_or(0);
    n.clamp(0, i64::from(u16::MAX)) as u16
}

#[uniffi::export]
impl TerminalScreen {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    /// `false`: not a snapshot, nothing changed.
    pub fn apply_snapshot(&self, json: String) -> bool {
        let Some(o) = swift::json_object(&json) else {
            return false;
        };
        let f = Fields(&o);
        let size = |key: &str| f.int(key).and_then(|n| u16::try_from(n).ok());
        let (Some(cols), Some(rows), Some(row), Some(col), Some(lines)) = (
            size("cols"),
            size("rows"),
            size("cursor_row"),
            size("cursor_col"),
            f.texts("lines"),
        ) else {
            return false;
        };
        *lock(&self.inner) = Screen {
            known: true,
            cols,
            rows,
            cursor: (row, col),
            lines,
        };
        true
    }

    /// The payload of `terminal_grid_diff`. `false`: damaged, nothing changed.
    pub fn apply_diff(&self, payload_json: String) -> bool {
        let Some(o) = swift::json_object(&payload_json) else {
            return false;
        };
        let size = |key: &str, max: i64| {
            let n = o.get(key).and_then(swift::as_int)?;
            (1..=max).contains(&n).then_some(n as u16)
        };
        let dirty: Option<Vec<_>> = o
            .get("dirty_rows")
            .and_then(Value::as_array)
            .and_then(|rows| rows.iter().map(Value::as_object).collect());
        let (Some(cols), Some(rows), Some(dirty)) = (size("cols", 1000), size("rows", 500), dirty)
        else {
            return false;
        };
        let mut s = lock(&self.inner);
        if s.lines.len() != usize::from(rows) {
            s.lines = vec![String::new(); usize::from(rows)];
        }
        for row in dirty {
            let at = row.get("row").and_then(swift::as_int);
            let line = at
                .and_then(|i| usize::try_from(i).ok())
                .and_then(|i| s.lines.get_mut(i));
            if let (Some(line), Some(text)) = (line, swift::str_of(row, "text")) {
                *line = text.to_string();
            }
        }
        s.known = true;
        s.cols = cols;
        s.rows = rows;
        s.cursor = (cell(&o, "cursor_row"), cell(&o, "cursor_col"));
        true
    }

    /// The plain lines, for the copy and the search. `None` before the first content.
    pub fn lines(&self) -> Option<Vec<String>> {
        let s = lock(&self.inner);
        s.known.then(|| s.lines.clone())
    }

    /// `focused`: this terminal has the keyboard, so its cursor is drawn.
    pub fn view(&self, focused: bool) -> TerminalView {
        let s = lock(&self.inner);
        let row = |(i, line): (usize, &String)| {
            if focused && i == usize::from(s.cursor.0) {
                cursor_row(line, usize::from(s.cursor.1))
            } else {
                TerminalRow {
                    text: if line.is_empty() {
                        " ".into()
                    } else {
                        line.clone()
                    },
                    cursor_start: None,
                    cursor_length: 0,
                    links: links(line),
                }
            }
        };
        TerminalView {
            cols: s.cols,
            rows: s.rows,
            lines: s.lines.iter().enumerate().map(row).collect(),
        }
    }
}

fn cursor_row(line: &str, col: usize) -> TerminalRow {
    let missing = (col + 1).saturating_sub(swift::count(line));
    let text = format!("{line}{}", " ".repeat(missing));
    let before = swift::prefix(&text, col);
    let under = text[before.len()..].graphemes(true).next().unwrap_or(" ");
    TerminalRow {
        cursor_start: Some(swift::utf16_len(before)),
        cursor_length: swift::utf16_len(under),
        links: vec![],
        text,
    }
}

/// Addresses with a scheme. The Mac asks the system's detector, which this follows for them.
fn links(line: &str) -> Vec<TerminalLink> {
    static ADDRESS: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r#"[A-Za-z][A-Za-z0-9+.-]*://[^\s<>"`{}|\\^]+"#).unwrap());
    if !line.contains("://") {
        return vec![];
    }
    ADDRESS
        .find_iter(line)
        .map(|m| {
            let url = without_tail(m.as_str());
            TerminalLink {
                start: swift::utf16_len(&line[..m.start()]),
                length: swift::utf16_len(url),
                url: url.to_string(),
            }
        })
        .filter(|l| !l.url.ends_with("://"))
        .collect()
}

/// Drops the punctuation of the sentence around, and a closing bracket never opened.
fn without_tail(mut url: &str) -> &str {
    loop {
        let Some(last) = url.chars().last() else {
            return url;
        };
        let open = |c: char| url.matches(c).count();
        let drop = match last {
            '.' | ',' | ';' | ':' | '!' | '?' | '\'' | '*' | '…' | '’' | '»' => true,
            ')' => open(')') > open('('),
            ']' => open(']') > open('['),
            _ => false,
        };
        if !drop {
            return url;
        }
        url = &url[..url.len() - last.len_utf8()];
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn diff(rows: i64, dirty: Value) -> String {
        json!({"terminal_id": "t", "cols": 80, "rows": rows, "cursor_row": 0, "cursor_col": 1,
            "dirty_rows": dirty})
        .to_string()
    }

    /// The cases of `WireFrameInboxTests` that are about the content.
    #[test]
    fn changed_rows_rewrite_the_screen() {
        let s = TerminalScreen::new();
        assert_eq!(s.lines(), None);
        assert!(s.apply_diff(diff(2, json!([{"row": 0, "text": "first"}]))));
        assert_eq!(s.lines().unwrap(), ["first", ""]);
        assert!(s.apply_diff(diff(
            2,
            json!([{"row": 1, "text": "x"}, {"row": 9, "text": "out"}, {"row": 0}])
        )));
        assert_eq!(s.lines().unwrap(), ["first", "x"]);
        // Another size starts empty.
        assert!(s.apply_diff(diff(1, json!([]))));
        assert_eq!(s.lines().unwrap(), [""]);
        for bad in [
            diff(0, json!([])),
            diff(501, json!([])),
            diff(1, json!([1])),
        ] {
            assert!(!s.apply_diff(bad));
        }
        let snapshot = json!({"terminal_id": "t", "cols": 3, "rows": 1, "cursor_row": 0,
            "cursor_col": 0, "lines": ["whole", "x"]});
        assert!(s.apply_snapshot(snapshot.to_string()));
        assert_eq!(s.lines().unwrap(), ["whole", "x"]);
        assert!(!s.apply_snapshot("{}".into()));
    }

    /// Written from `styledLine`.
    #[test]
    fn the_cursor_is_a_character_and_the_row_reaches_it() {
        let r = cursor_row("a👍🏽b", 1);
        assert_eq!((r.cursor_start, r.cursor_length), (Some(1), 4));
        let r = cursor_row("ab", 4);
        assert_eq!((r.text.as_str(), r.cursor_start), ("ab   ", Some(4)));
        let s = TerminalScreen::new();
        s.apply_diff(diff(2, json!([{"row": 0, "text": "ab"}])));
        let v = s.view(true);
        assert_eq!(v.lines[0].cursor_start, Some(1));
        assert_eq!(v.lines[1].text, " ");
        assert_eq!(s.view(false).lines[0].cursor_start, None);
    }

    #[test]
    fn addresses_are_links() {
        let found = |s: &str| {
            links(s)
                .into_iter()
                .map(|l| (l.start, l.url))
                .collect::<Vec<_>>()
        };
        assert_eq!(
            found("é → http://localhost:5173/, (see https://a.b/c_(d))."),
            [
                (4, "http://localhost:5173/".to_string()),
                (33, "https://a.b/c_(d)".to_string())
            ]
        );
        assert_eq!(found("a:// and plain a.b"), []);
        assert_eq!(found("no link"), []);
    }
}
