//! Where a quoted passage stands in the reply it comes from (`MobileThreadB2Quote.swift`,
//! `MobileScreensCitation.swift`, `MobileQuoteLocator`). Offsets count characters, as in the link.

use unicode_segmentation::UnicodeSegmentation;

use crate::logic::swift_text::{count, is_newline, is_space};

/// Characters shown around a quote.
const CONTEXT: usize = 80;

/// One place where the passage stands, with the text around it on one line.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct QuotePlace {
    /// `AssistantCitation.start`.
    pub start: i64,
    pub before: String,
    pub after: String,
}

/// The message a passage comes from.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct QuoteSource {
    pub item_id: String,
    /// Every place of the passage. Several: "Choose quote source". Empty: the message has it with
    /// other marks (a bold word, a list), its place is not known.
    pub places: Vec<QuotePlace>,
}

/// The places of `quote` in `message`, in order.
#[uniffi::export]
pub fn quote_places(quote: String, message: String) -> Vec<QuotePlace> {
    places(&quote, &message)
}

pub(crate) fn places(quote: &str, message: &str) -> Vec<QuotePlace> {
    let mut out = Vec::new();
    let mut from = 0;
    while !quote.is_empty()
        && let Some(at) = message[from..].find(quote).map(|at| at + from)
    {
        out.push(QuotePlace {
            start: count(&message[..at]) as i64,
            before: before(&message[..at]),
            after: after(&message[at + quote.len()..]),
        });
        from = at + message[at..].chars().next().map_or(1, char::len_utf8);
    }
    out
}

/// The selected text is the rendered Markdown: it is compared without the marks nor the blanks.
pub(crate) fn has_loosely(quote: &str, message: &str) -> bool {
    let bare = |s: &str| -> String {
        let kept = |c: &char| !"*_`#>~[]".contains(*c) && !is_space(*c) && !is_newline(*c);
        s.chars().filter(kept).collect()
    };
    let quote = bare(quote);
    !quote.is_empty() && bare(message).contains(&quote)
}

/// Runs of blanks as one space.
fn flat(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        if !c.is_whitespace() {
            out.push(c);
        } else if !out.ends_with(' ') {
            out.push(' ');
        }
    }
    out
}

fn before(text: &str) -> String {
    let text = flat(text);
    let Some((at, _)) = text.grapheme_indices(true).rev().nth(CONTEXT - 1) else {
        return text.trim_start().into();
    };
    if at == 0 {
        return text.trim_start().into();
    }
    let cut = &text[at..];
    // A whole word first.
    format!("…{}", cut.split_once(' ').map_or(cut, |(_, rest)| rest))
}

fn after(text: &str) -> String {
    let text = flat(text);
    let Some((at, _)) = text.grapheme_indices(true).nth(CONTEXT) else {
        return text.trim_end().into();
    };
    let cut = &text[..at];
    format!("{}…", cut.rsplit_once(' ').map_or(cut, |(rest, _)| rest))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_place_with_what_stands_around_it() {
        let found = quote_places(
            "le café".into(),
            "Bois le café.\n\nPuis\tle café 🚀 !".into(),
        );
        let starts: Vec<_> = found.iter().map(|p| p.start).collect();
        assert_eq!(starts, [5, 20]);
        assert_eq!(found[0].before, "Bois ");
        assert_eq!(found[0].after, ". Puis le café 🚀 !");
        assert_eq!(found[1].before, "Bois le café. Puis ");
        assert!(quote_places("".into(), "a".into()).is_empty());
        assert!(quote_places("b".into(), "a".into()).is_empty());
    }

    #[test]
    fn a_long_context_is_cut_at_a_word() {
        let words = "mot ".repeat(40);
        let found = quote_places("ICI".into(), format!("{words}ICI {words}"));
        assert!(found[0].before.starts_with("…mot ") && found[0].before.ends_with("mot "));
        assert!(found[0].after.starts_with(" mot") && found[0].after.ends_with("mot…"));
        assert!(count(&found[0].before) <= 81 && count(&found[0].after) <= 81);
        // Without a space the cut stays where it is.
        let found = quote_places("ICI".into(), format!("{}ICI", "x".repeat(100)));
        assert_eq!(found[0].before, format!("…{}", "x".repeat(80)));
    }

    #[test]
    fn marks_and_blanks_do_not_count() {
        assert!(has_loosely("the bold word", "see **the** `bold`\n word"));
        assert!(!has_loosely("other", "see **the** word"));
        assert!(!has_loosely(" * ", "a"));
    }
}
