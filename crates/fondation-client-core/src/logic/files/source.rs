//! A text file in the panel: its lines, the search in it, and the zoom of the images and PDFs
//! (`SurfaceViews.swift`, `PDFPreview.swift`).

use std::sync::{Arc, Mutex};

use crate::logic::plan::grouped;
use crate::logic::search::TextRange;
use crate::logic::swift::split_line_feed;
use crate::logic::swift_text::{longer_than, prefix};

/// Characters shown of a line. Save and Copy keep the whole text.
const MAX_COLUMNS: usize = 1024;

/// A line that holds the text searched.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SourceMatch {
    pub line: u32,
    /// In UTF-16 units of the line shown (a match past the columns shown has none).
    pub ranges: Vec<TextRange>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SourceFind {
    pub matches: Vec<SourceMatch>,
    /// Place of the current one in `matches`; its line is scrolled to.
    pub current: Option<u32>,
    /// "2 of 7", "No results", none while the field is empty.
    pub counter: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SourceInfo {
    pub line_count: u32,
    /// Width of the line numbers, in the points of the Apple apps (8 per digit, 12 point text).
    pub gutter: u32,
    /// "0 bytes", for an empty file.
    pub empty_note: Option<String>,
    /// "Showing the first 1,024 columns. Source and Save retain every column."
    pub clipped_note: Option<String>,
    /// "1,234 rows", from 1000 lines.
    pub rows_note: Option<String>,
}

struct Find {
    query: String,
    index: usize,
    lines: Vec<u32>,
}

/// An open text file. The lines cross the FFI by windows, as the list shows them.
#[derive(uniffi::Object)]
pub struct SourceText {
    text: String,
    /// Where each line starts and ends, cut to the columns shown.
    lines: Vec<(usize, usize)>,
    info: SourceInfo,
    find: Mutex<Find>,
}

#[uniffi::export]
impl SourceText {
    #[uniffi::constructor]
    pub fn new(text: String, size_bytes: u64) -> Arc<Self> {
        let mut lines = Vec::new();
        let (mut start, mut clipped) = (0, false);
        for line in split_line_feed(&text) {
            let shown = if longer_than(line, MAX_COLUMNS) {
                clipped = true;
                prefix(line, MAX_COLUMNS)
            } else {
                line
            };
            lines.push((start, start + shown.len()));
            start += line.len() + 1;
        }
        let count = lines.len();
        let empty = size_bytes == 0;
        Arc::new(Self {
            info: SourceInfo {
                line_count: count as u32,
                gutter: count.to_string().len().max(3) as u32 * 8 + 10,
                empty_note: empty.then(|| "0 bytes".into()),
                clipped_note: (clipped && !empty).then(|| {
                    "Showing the first 1,024 columns. Source and Save retain every column.".into()
                }),
                rows_note: (count >= 1000 && !empty)
                    .then(|| format!("{} rows", grouped(count as i64))),
            },
            lines,
            text,
            find: Mutex::new(Find {
                query: String::new(),
                index: 0,
                lines: vec![],
            }),
        })
    }

    pub fn info(&self) -> SourceInfo {
        self.info.clone()
    }

    pub fn lines(&self, from: u32, count: u32) -> Vec<String> {
        let line = |(a, b): &(usize, usize)| self.text[*a..*b].to_string();
        let window = self.lines.iter().skip(from as usize).take(count as usize);
        window.map(line).collect()
    }

    /// Searches, upper and lower case alike. Another text starts at the first match. `step`: 1 for
    /// the next match (Return), -1 for the previous one, 0 to stay.
    pub fn find(&self, query: String, step: i32) -> SourceFind {
        let mut f = self.find.lock().unwrap_or_else(|p| p.into_inner());
        if f.query != query {
            let needle = lower(&query);
            f.index = 0;
            f.lines = if needle.is_empty() {
                vec![]
            } else {
                (0u32..)
                    .zip(split_line_feed(&self.text))
                    .filter(|(_, l)| contains(l, &needle))
                    .map(|(i, _)| i)
                    .collect()
            };
            f.query = query;
        }
        let count = f.lines.len();
        if count > 0 {
            f.index = (f.index as i64 + i64::from(step)).rem_euclid(count as i64) as usize;
        }
        let needle = lower(&f.query);
        let matches = f.lines.iter().map(|line| {
            let (a, b) = self.lines[*line as usize];
            SourceMatch {
                line: *line,
                ranges: ranges(&self.text[a..b], &needle),
            }
        });
        SourceFind {
            matches: matches.collect(),
            current: (count > 0).then_some(f.index as u32),
            counter: (!f.query.is_empty()).then(|| match count {
                0 => "No results".into(),
                _ => format!("{} of {count}", f.index + 1),
            }),
        }
    }
}

fn lower(s: &str) -> Vec<char> {
    s.chars().flat_map(char::to_lowercase).collect()
}

fn contains(line: &str, needle: &[char]) -> bool {
    !ranges_until(line, needle, 1).is_empty()
}

fn ranges(line: &str, needle: &[char]) -> Vec<TextRange> {
    ranges_until(line, needle, usize::MAX)
}

/// Places of `needle` (in lower case) in a line, one after the other.
fn ranges_until(line: &str, needle: &[char], max: usize) -> Vec<TextRange> {
    let mut out = Vec::new();
    let Some(first) = needle.first() else {
        return out;
    };
    // The lower case of a character may be two: each keeps the bounds of the character.
    let mut at = 0u32;
    let mut folded: Vec<(char, u32, u32)> = Vec::with_capacity(line.len());
    for c in line.chars() {
        let end = at + c.len_utf16() as u32;
        folded.extend(c.to_lowercase().map(|l| (l, at, end)));
        at = end;
    }
    let mut i = 0;
    while i + needle.len() <= folded.len() && out.len() < max {
        let run = &folded[i..i + needle.len()];
        if run[0].0 == *first && run.iter().zip(needle).all(|(f, n)| f.0 == *n) {
            out.push(TextRange {
                start: run[0].1,
                end: run[run.len() - 1].2,
            });
            i += needle.len();
        } else {
            i += 1;
        }
    }
    out
}

/// Zoom of an image or a PDF: fitted to the panel, or a scale.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct PreviewZoom {
    pub fit: bool,
    pub scale: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Enum)]
pub enum PreviewZoomStep {
    In,
    Out,
    Fit,
    /// One pixel for one pixel.
    ActualSize,
    /// `magnification` since the fingers touched; `base`: the scale then (`image_pinch_base`).
    Pinch {
        base: f64,
        magnification: f64,
    },
}

/// An image fits at 1 at most: a small one is not enlarged. 24 points go to the margins.
#[uniffi::export]
pub fn image_fit_scale(view_width: f64, view_height: f64, width: f64, height: f64) -> f64 {
    if width <= 0.0 || height <= 0.0 {
        return 1.0;
    }
    ((view_width - 24.0) / width)
        .min((view_height - 24.0) / height)
        .min(1.0)
}

/// Scale a pinch starts from: a fitted image starts from the width of the panel.
#[uniffi::export]
pub fn image_pinch_base(zoom: PreviewZoom, view_width: f64, width: f64) -> f64 {
    match (zoom.fit, width > 0.0) {
        (false, _) => zoom.scale,
        (true, true) => ((view_width - 24.0) / width).min(1.0),
        (true, false) => 1.0,
    }
}

/// Zoom of an image, 5 % to 3200 %. Above twice the size the pixels are drawn sharp.
#[uniffi::export]
pub fn image_zoom(zoom: PreviewZoom, step: PreviewZoomStep) -> PreviewZoom {
    // From the fitted size the first step starts at the real one.
    let from = if zoom.fit { 1.0 } else { zoom.scale };
    let scale = match step {
        PreviewZoomStep::In => from * 1.25,
        PreviewZoomStep::Out => from / 1.25,
        PreviewZoomStep::Fit => {
            return PreviewZoom {
                fit: true,
                scale: 1.0,
            };
        }
        PreviewZoomStep::ActualSize => 1.0,
        PreviewZoomStep::Pinch {
            base,
            magnification,
        } => base * magnification,
    };
    PreviewZoom {
        fit: false,
        scale: scale.clamp(0.05, 32.0),
    }
}

/// Zoom of a PDF, 25 % to 600 %. `scale` is the one on screen, also when it fits the width.
#[uniffi::export]
pub fn pdf_zoom(zoom: PreviewZoom, step: PreviewZoomStep) -> PreviewZoom {
    let scale = match step {
        PreviewZoomStep::In => (zoom.scale * 1.25).min(6.0),
        PreviewZoomStep::Out => (zoom.scale / 1.25).max(0.25),
        PreviewZoomStep::Fit => return PreviewZoom { fit: true, ..zoom },
        PreviewZoomStep::ActualSize => 1.0,
        PreviewZoomStep::Pinch {
            base,
            magnification,
        } => (base * magnification).clamp(0.25, 6.0),
    };
    PreviewZoom { fit: false, scale }
}

/// "Fit" or "125%".
#[uniffi::export]
pub fn preview_zoom_label(zoom: PreviewZoom) -> String {
    if zoom.fit {
        "Fit".into()
    } else {
        format!("{}%", (zoom.scale * 100.0) as i64)
    }
}

/// "1920×1080 · 1.2 MB".
#[uniffi::export]
pub fn image_size_label(width: u32, height: u32, size_bytes: u64) -> String {
    let size = crate::logic::markdown::file_size(size_bytes);
    format!("{width}×{height} · {size}")
}

/// The text instead of an image that cannot be drawn. `has_bytes` false: the file was not read.
#[uniffi::export]
pub fn image_failure(has_bytes: bool) -> String {
    if has_bytes {
        "Unable to load image."
    } else {
        "Unable to load workspace image."
    }
    .into()
}

/// What to search in a PDF: the text without its spaces around, none when blank (no match then).
#[uniffi::export]
pub fn pdf_find_query(text: String) -> Option<String> {
    let q = crate::logic::swift::trim_spaces(&text);
    (!q.is_empty()).then(|| q.into())
}

/// Next to the field: "Searching…", "2/7", "0/0", none while it is empty. A new search shows its
/// first match and jumps to its page.
#[uniffi::export]
pub fn pdf_find_status(text: String, searching: bool, index: u32, count: u32) -> Option<String> {
    if searching {
        return Some("Searching…".into());
    }
    (!text.is_empty()).then(|| match count {
        0 => "0/0".into(),
        _ => format!("{}/{count}", index + 1),
    })
}

/// The match after `index`, back to the first after the last.
#[uniffi::export]
pub fn pdf_find_next(index: u32, count: u32) -> u32 {
    if count == 0 { 0 } else { (index + 1) % count }
}

/// Text size of a book: 11 to 28, 15 at first. `step`: 1, -1, or 0 to go back to 15.
#[uniffi::export]
pub fn reading_size(size: u32, step: i32) -> u32 {
    match step {
        0 => 15,
        _ => size.saturating_add_signed(step.signum()).clamp(11, 28),
    }
}

/// Rows of a hex view, from row `from`: place, 16 bytes, their ASCII. 256 rows at a time.
#[uniffi::export]
pub fn hex_rows(data: Vec<u8>, from: u32, count: u32) -> Vec<String> {
    let rows = data.chunks(16).enumerate();
    rows.skip(from as usize)
        .take(count as usize)
        .map(|(row, chunk)| {
            let hex: Vec<String> = chunk.iter().map(|b| format!("{b:02x}")).collect();
            let ascii = chunk.iter().map(|b| match b {
                0x20..=0x7e => char::from(*b),
                _ => '.',
            });
            format!(
                "{:08x}  {:<47}  {}",
                row * 16,
                hex.join(" "),
                ascii.collect::<String>()
            )
        })
        .collect()
}
