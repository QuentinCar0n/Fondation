//! Tables: cells, columns, widths and the formats of the "Copy table" menu.

use super::parser::{Block, is_blank, parse};
use crate::logic::swift_text::{count, has_prefix, has_suffix, trim};

/// Alignment of a column, read on the separator line.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TableAlign {
    None,
    Leading,
    Center,
    Trailing,
}

impl TableAlign {
    pub(crate) fn parse(cell: &str) -> Self {
        let c = trim(cell);
        match (has_prefix(c, ":"), has_suffix(c, ":")) {
            (true, true) => Self::Center,
            (false, true) => Self::Trailing,
            (true, false) => Self::Leading,
            (false, false) => Self::None,
        }
    }

    fn marker(self) -> &'static str {
        match self {
            Self::None => "---",
            Self::Leading => ":---",
            Self::Center => ":---:",
            Self::Trailing => "---:",
        }
    }
}

/// `tableCells`: no escaped pipe.
pub(crate) fn table_cells(line: &str) -> Vec<&str> {
    let mut l = trim(line);
    if has_prefix(l, "|") {
        l = &l[1..];
    }
    if has_suffix(l, "|") {
        l = &l[..l.len() - 1];
    }
    l.split('|').map(trim).collect()
}

/// `isTableSeparator`.
pub(crate) fn is_separator(line: &str) -> bool {
    table_cells(line)
        .iter()
        .all(|c| c.contains('-') && c.bytes().all(|b| matches!(b, b'-' | b':')))
}

/// A cell made of one inline code: a path or a command, which does not wrap.
pub(crate) fn is_code(cell: &str) -> bool {
    let t = trim(cell);
    let inner = t.strip_prefix('`').and_then(|t| t.strip_suffix('`'));
    inner.is_some_and(|inner| !inner.contains('`'))
}

/// A number a person reads: sign, currency, thousands, decimals, short unit.
pub(crate) fn is_numeric(cell: &str) -> bool {
    const UNITS: [&str; 23] = [
        "%", "‰", "x", "×", "ms", "µs", "ns", "s", "min", "h", "k", "K", "M", "B", "G", "T", "KB",
        "MB", "GB", "TB", "fps", "pt", "px",
    ];
    let t = trim(cell);
    let bare;
    let t = if t.contains('*') {
        bare = t.replace('*', "");
        bare.as_str()
    } else {
        t
    };
    let t = t.strip_prefix(['+', '-', '−', '~', '≈']).unwrap_or(t);
    let t = t.strip_prefix(['$', '€', '£', '¥']).unwrap_or(t);
    let is_digit = |c: char| c.is_ascii_digit() || is_decimal_digit(c);
    if !t.starts_with(is_digit) {
        return false;
    }
    let after = t.trim_start_matches(|c| is_digit(c) || matches!(c, ',' | '\u{A0}' | ' '));
    let after = match after.strip_prefix('.') {
        Some(decimals) if decimals.starts_with(is_digit) => decimals.trim_start_matches(is_digit),
        _ => after,
    };
    let unit = after.trim_start();
    unit.is_empty() || UNITS.contains(&unit)
}

/// Digits of other scripts (`\d` of ICU is category Nd): ten in a row from a known zero.
fn is_decimal_digit(c: char) -> bool {
    const ZEROS: [u32; 22] = [
        0x660, 0x6F0, 0x7C0, 0x966, 0x9E6, 0xA66, 0xAE6, 0xB66, 0xBE6, 0xC66, 0xCE6, 0xD66, 0xDE6,
        0xE50, 0xED0, 0xF20, 0x1040, 0x17E0, 0x1810, 0xA8D0, 0xABF0, 0xFF10,
    ];
    let c = u32::from(c);
    ZEROS.iter().any(|z| (*z..z + 10).contains(&c))
}

fn column(rows: &[Vec<String>], c: usize) -> impl Iterator<Item = &String> {
    let cells = rows.iter().filter_map(move |r| r.get(c));
    cells.filter(|cell| !is_blank(cell))
}

/// Every cell of the column that is not blank is a number, and there is one.
pub(crate) fn numeric(rows: &[Vec<String>], c: usize) -> bool {
    column(rows, c).next().is_some() && column(rows, c).all(|s| is_numeric(s))
}

/// A column of free text: the only kind that wraps.
pub(crate) fn compressible(rows: &[Vec<String>], c: usize) -> bool {
    column(rows, c).next().is_none() || column(rows, c).any(|s| !is_code(s) && !is_numeric(s))
}

/// The alignment of the text if given, else right for numbers and left for the rest.
pub(crate) fn effective(aligns: &[TableAlign], c: usize, numeric: bool) -> TableAlign {
    match aligns.get(c) {
        Some(a) if *a != TableAlign::None => *a,
        _ if numeric => TableAlign::Trailing,
        _ => TableAlign::Leading,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MarkdownTableFormat {
    Markdown,
    Csv,
    Tsv,
    Html,
    /// "Copy for chat apps": aligned plain text.
    Chat,
}

/// A table of a reply in one of the copy formats. `markdown` is `MarkdownTable.markdown`; a text
/// that is not a table gives an empty string.
#[uniffi::export]
pub fn markdown_table_export(markdown: String, format: MarkdownTableFormat) -> String {
    let Some(Block::Table {
        header,
        rows,
        aligns,
    }) = parse(&markdown).into_iter().next()
    else {
        return String::new();
    };
    match format {
        MarkdownTableFormat::Markdown => to_markdown(&header, &rows, &aligns),
        MarkdownTableFormat::Csv => to_csv(&header, &rows),
        MarkdownTableFormat::Tsv => to_tsv(&header, &rows),
        MarkdownTableFormat::Html => to_html(&header, &rows),
        MarkdownTableFormat::Chat => to_chat(&header, &rows),
    }
}

/// Header and rows, each mapped to a line.
fn lines(header: &[String], rows: &[Vec<String>], line: impl Fn(&[String]) -> String) -> String {
    let mut out = line(header);
    for r in rows {
        out.push('\n');
        out.push_str(&line(r));
    }
    out
}

pub(crate) fn to_markdown(
    header: &[String],
    rows: &[Vec<String>],
    aligns: &[TableAlign],
) -> String {
    let markers = (0..header.len()).map(|i| aligns.get(i).map_or("---", |a| a.marker()));
    let markers: Vec<&str> = markers.collect();
    let mut out = format!("| {} |\n| {} |", header.join(" | "), markers.join(" | "));
    for r in rows {
        out.push_str(&format!("\n| {} |", r.join(" | ")));
    }
    out
}

pub(crate) fn to_csv(header: &[String], rows: &[Vec<String>]) -> String {
    let field = |s: &String| {
        if s.contains([',', '"', '\n']) {
            format!("\"{}\"", s.replace('"', "\"\""))
        } else {
            s.clone()
        }
    };
    let line = |r: &[String]| r.iter().map(field).collect::<Vec<_>>().join(",");
    lines(header, rows, line)
}

/// Tabs and line ends inside a cell become spaces.
pub(crate) fn to_tsv(header: &[String], rows: &[Vec<String>]) -> String {
    let clean = |s: &String| s.replace(['\t', '\n'], " ");
    let line = |r: &[String]| r.iter().map(clean).collect::<Vec<_>>().join("\t");
    lines(header, rows, line)
}

pub(crate) fn to_html(header: &[String], rows: &[Vec<String>]) -> String {
    let escape = |s: &String| {
        s.replace('&', "&amp;")
            .replace('<', "&lt;")
            .replace('>', "&gt;")
    };
    let row = |cells: &[String], tag: &str| {
        let cells = cells
            .iter()
            .map(|c| format!("<{tag}>{}</{tag}>", escape(c)));
        format!("<tr>{}</tr>", cells.collect::<String>())
    };
    let body: String = rows.iter().map(|r| row(r, "td")).collect();
    let head = row(header, "th");
    format!("<table><thead>{head}</thead><tbody>{body}</tbody></table>")
}

/// Columns padded to the same width in characters, two spaces between them.
pub(crate) fn to_chat(header: &[String], rows: &[Vec<String>]) -> String {
    let all = || std::iter::once(header).chain(rows.iter().map(Vec::as_slice));
    let columns = all().map(<[String]>::len).max().unwrap_or(0);
    let width = |c: usize| all().filter_map(|r| r.get(c)).map(|s| count(s)).max();
    let widths: Vec<usize> = (0..columns).map(|c| width(c).unwrap_or(0)).collect();
    let line = |r: &[String]| {
        let cell = |(c, w): (usize, &usize)| {
            let s = r.get(c).map_or("", String::as_str);
            format!("{s}{}", " ".repeat(w - count(s)))
        };
        let cells: Vec<String> = widths.iter().enumerate().map(cell).collect();
        trim(&cells.join("  ")).to_string()
    };
    let dashes: Vec<String> = widths.iter().map(|w| "-".repeat(*w)).collect();
    let mut out = format!("{}\n{}", line(header), dashes.join("  "));
    for r in rows {
        out.push('\n');
        out.push_str(&line(r));
    }
    out
}

/// What a screen reader says of each row, the header being row 1.
pub(crate) fn row_labels(header: &[String], rows: &[Vec<String>]) -> Vec<String> {
    let all = std::iter::once(header).chain(rows.iter().map(Vec::as_slice));
    all.enumerate()
        .map(|(i, r)| {
            let mut label = format!("Row {}: ", i + 1);
            for (n, cell) in r.iter().enumerate() {
                label.push_str(if n > 0 { ", " } else { "" });
                label.push_str(cell);
            }
            label
        })
        .collect()
}

/// Space on each side of a cell.
const PAD: f64 = 10.0;
/// Width under which a text column no longer wraps: the table scrolls instead.
const MIN_TEXT: f64 = 140.0;
/// Width of a text column in a table that scrolls.
const COMFORTABLE_TEXT: f64 = 260.0;
/// Width over which even a column of code or numbers wraps.
const MAX_RIGID: f64 = 280.0;

/// Column widths of a table, with their padding of 10 on each side.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MarkdownTableWidths {
    pub widths: Vec<f64>,
    /// The columns do not fit: the table scrolls sideways.
    pub scrolls: bool,
}

/// `MarkdownTableLayout`. `text_widths` is the widest cell of each column on one line, measured by
/// the app without padding; `compressible` comes from `MarkdownTable`.
#[uniffi::export]
pub fn markdown_table_widths(
    text_widths: Vec<f64>,
    compressible: Vec<bool>,
    available: f64,
) -> MarkdownTableWidths {
    let natural: Vec<f64> = text_widths
        .iter()
        .map(|w| w.ceil().max(0.0) + 2.0 * PAD)
        .collect();
    let capped = |text: f64| -> Vec<f64> {
        let cap = |c: usize| {
            if compressible.get(c).copied().unwrap_or(true) {
                text
            } else {
                MAX_RIGID
            }
        };
        let widths = natural.iter().enumerate();
        widths.map(|(c, w)| w.min(cap(c))).collect()
    };
    let minimum = capped(MIN_TEXT);
    if minimum.iter().sum::<f64>() > available {
        return MarkdownTableWidths {
            widths: capped(COMFORTABLE_TEXT),
            scrolls: true,
        };
    }
    MarkdownTableWidths {
        widths: fitted_widths(&natural, &minimum, available),
        scrolls: false,
    }
}

/// `widths`: natural if they fit, else the widest columns come down to one level, never under their
/// minimum.
pub(crate) fn fitted_widths(natural: &[f64], minimum: &[f64], available: f64) -> Vec<f64> {
    if natural.iter().sum::<f64>() <= available {
        return natural.to_vec();
    }
    if minimum.iter().sum::<f64>() >= available {
        return minimum.to_vec();
    }
    let at = |level: f64| {
        natural
            .iter()
            .zip(minimum)
            .map(move |(n, m)| m.max(n.min(level)))
    };
    let (mut lo, mut hi) = (0.0, natural.iter().copied().fold(0.0, f64::max));
    for _ in 0..40 {
        let mid = (lo + hi) / 2.0;
        if at(mid).sum::<f64>() > available {
            hi = mid;
        } else {
            lo = mid;
        }
    }
    at(lo).map(f64::floor).collect()
}
