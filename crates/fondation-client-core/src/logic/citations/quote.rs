//! Where a quoted passage stands in the reply it comes from (`MobileThreadB2Quote.swift`,
//! `MobileScreensCitation.swift`, `MobileQuoteLocator`). Offsets count characters, as in the link.

use unicode_segmentation::UnicodeSegmentation;

use crate::logic::swift_text::{is_newline, is_space, longer_than};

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
    // The characters are counted once for the whole message, not from its start for each place.
    let mut starts = message.grapheme_indices(true).map(|(at, _)| at).peekable();
    let mut counted = 0;
    while !quote.is_empty()
        && let Some(at) = message[from..].find(quote).map(|at| at + from)
    {
        while starts.next_if(|start| *start < at).is_some() {
            counted += 1;
        }
        out.push(QuotePlace {
            start: counted,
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

/// `flat` of the end (or the start) of a text, long enough for the context: the rest of a long
/// message is not read for each place.
fn flat_near(text: &str, end: bool) -> String {
    let mut size = 1024;
    loop {
        let part = if end {
            &text[text.ceil_char_boundary(text.len().saturating_sub(size))..]
        } else {
            &text[..text.floor_char_boundary(size)]
        };
        let near = flat(part);
        if part.len() == text.len() || longer_than(&near, CONTEXT + 1) {
            return near;
        }
        size *= 4;
    }
}

fn before(text: &str) -> String {
    let text = flat_near(text, true);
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
    let text = flat_near(text, false);
    let Some((at, _)) = text.grapheme_indices(true).nth(CONTEXT) else {
        return text.trim_end().into();
    };
    let cut = &text[..at];
    format!("{}…", cut.rsplit_once(' ').map_or(cut, |(rest, _)| rest))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::swift_text::count;

    /// The same places as a count from the start for each, and a letter quoted in 60 KB of prose
    /// takes no time that a screen shows.
    #[test]
    fn a_letter_in_a_long_reply_is_found_at_once() {
        let word = "Un café à Paris 👩‍💻, 🇫🇷 e\u{301}te\u{301}.  Fin\r\n";
        let short = word.repeat(8);
        let found = places("a", &short);
        let slow: Vec<_> = short
            .match_indices('a')
            .map(|(at, _)| count(&short[..at]) as i64)
            .collect();
        assert_eq!(found.iter().map(|p| p.start).collect::<Vec<_>>(), slow);
        let long = word.repeat(60_000 / word.len());
        let start = std::time::Instant::now();
        assert!(places("a", &long).len() > 1000);
        assert!(start.elapsed().as_secs() < 5, "{:?}", start.elapsed());
    }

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
