//! What the menu of a text selection offers (`MarkdownSelectableTextIOS.swift`).

use super::document::{MarkdownSpan, MarkdownText};
use super::links::MarkdownLinkTarget;
use crate::logic::swift_text::{longer_than, trim_lines};

/// Longest quote, in characters.
const MAX_QUOTE: usize = 8_000;

/// The selected part of a text, ready for each command of the menu.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownSelection {
    /// The selected text, trimmed: what "Cite" sends. Empty: no menu.
    pub text: String,
    /// "Cite" answers with the alert "Quote is too long", "Select up to 8,000 characters to cite."
    pub too_long_to_cite: bool,
    /// "Read from here" reads this, to the end of the text.
    pub from_here: String,
    /// Something is not selected: "Select All" is offered.
    pub can_select_all: bool,
    /// "Copy as Markdown".
    pub markdown: String,
    /// Addresses of the selected images, each once.
    pub image_urls: Vec<String>,
    /// "Copy Image URL" or "Copy 2 Image URLs"; none without an image.
    pub copy_images_title: Option<String>,
}

/// The selection from `start` to `end`, in UTF-16 units. `heading`: the text is a title, whose bold
/// face Swift copies as `**`.
#[uniffi::export]
pub fn markdown_selection(
    text: MarkdownText,
    start: u32,
    end: u32,
    heading: bool,
) -> MarkdownSelection {
    let units: Vec<u16> = text.text.encode_utf16().collect();
    let total = units.len() as u32;
    let (start, end) = (start.min(total), end.min(total).max(start.min(total)));
    let slice = |a: u32, b: u32| String::from_utf16_lossy(&units[a as usize..b as usize]);
    let selected = slice(start, end);
    let selected = trim_lines(&selected);
    let mut markdown = String::new();
    let mut image_urls: Vec<String> = Vec::new();
    let mut at = start;
    let spans = text.spans.iter().filter(|s| s.end > start && s.start < end);
    for span in spans {
        let (from, to) = (span.start.max(start), span.end.min(end));
        if at < from {
            markdown.push_str(&plain(slice(at, from), heading));
        }
        markdown.push_str(&span_markdown(span, slice(from, to), heading));
        if let Some(url) = &span.image
            && !image_urls.contains(url)
        {
            image_urls.push(url.clone());
        }
        at = to;
    }
    if at < end {
        markdown.push_str(&plain(slice(at, end), heading));
    }
    MarkdownSelection {
        too_long_to_cite: longer_than(selected, MAX_QUOTE),
        text: selected.to_string(),
        from_here: slice(start, total),
        can_select_all: end - start < total,
        markdown,
        copy_images_title: match image_urls.len() {
            0 => None,
            1 => Some("Copy Image URL".into()),
            n => Some(format!("Copy {n} Image URLs")),
        },
        image_urls,
    }
}

fn plain(text: String, bold: bool) -> String {
    if bold { format!("**{text}**") } else { text }
}

fn span_markdown(span: &MarkdownSpan, text: String, heading: bool) -> String {
    if let Some(link) = &span.link
        && let MarkdownLinkTarget::Model { source, .. } = &link.target
    {
        return source.clone();
    }
    if let Some(image) = &span.image {
        return format!("![{text}]({image})");
    }
    let mut out = if span.code {
        format!("`{text}`")
    } else {
        let bold = plain(text, span.bold || heading);
        if span.italic {
            format!("*{bold}*")
        } else {
            bold
        }
    };
    if let Some(link) = &span.link {
        out = format!("[{out}]({})", link.url);
    }
    out
}
