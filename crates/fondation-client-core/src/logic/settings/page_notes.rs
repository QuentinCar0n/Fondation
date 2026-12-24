//! Where the explanation under a group of settings shows (`PageInfo.swift`): a short one stays
//! under the group, a long one keeps its first sentence and goes behind the button "About this
//! page".

use crate::logic::swift_text::{count, trim};

const SHORT: usize = 90;

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct SectionNote {
    /// Under the group.
    pub shown: Option<String>,
    /// On the page behind the button, whole.
    pub more: Option<String>,
}

fn first_sentence(text: &str) -> Option<&str> {
    let mut chars = text.char_indices().peekable();
    while let Some((i, c)) = chars.next() {
        if matches!(c, '.' | '?' | '!') && chars.peek().is_some_and(|(_, n)| *n == ' ') {
            return Some(&text[..i + c.len_utf8()]);
        }
    }
    None
}

/// `footer`: the text of the group; `info`: a text that is always behind the button.
#[uniffi::export]
pub fn section_note(footer: Option<String>, info: Option<String>) -> SectionNote {
    let footer = footer
        .map(|f| trim(&f).to_string())
        .filter(|f| !f.is_empty());
    let (shown, long) = match footer {
        Some(f) if count(&f) <= SHORT => (Some(f), None),
        Some(f) => {
            let start = first_sentence(&f)
                .filter(|s| count(s) <= SHORT)
                .map(Into::into);
            (start, Some(f))
        }
        None => (None, None),
    };
    let more: Vec<String> = [long, info.filter(|i| !i.is_empty())]
        .into_iter()
        .flatten()
        .collect();
    SectionNote {
        shown,
        more: (!more.is_empty()).then(|| more.join("\n\n")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn note(footer: &str, info: Option<&str>) -> (Option<String>, Option<String>) {
        let n = section_note(Some(footer.into()), info.map(Into::into));
        (n.shown, n.more)
    }

    #[test]
    fn a_short_text_stays_and_a_long_one_moves() {
        let short = "With a hardware keyboard.";
        assert_eq!(note(short, None), (Some(short.into()), None));
        let long = "Agent browser access lives in Chat defaults. Device hosts and snapshots are set on the Mac. One more.";
        assert_eq!(
            note(long, None),
            (
                Some("Agent browser access lives in Chat defaults.".into()),
                Some(long.into())
            )
        );
        let one = "a".repeat(95);
        assert_eq!(note(&one, None), (None, Some(one.clone())));
        assert_eq!(
            note(short, Some("More.")),
            (Some(short.into()), Some("More.".into()))
        );
        assert_eq!(
            note(long, Some("More.")).1,
            Some(format!("{long}\n\nMore."))
        );
        assert_eq!(section_note(None, None), SectionNote::default());
    }
}
