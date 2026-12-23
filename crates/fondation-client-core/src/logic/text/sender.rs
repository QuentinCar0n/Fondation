//! Names a stranger chose, cleaned before they show (`BotChannelText`).

use unicode_properties::{GeneralCategory as G, UnicodeGeneralCategory};

use crate::logic::swift;

/// Without bidi controls and other invisible characters (they could reorder or hide the text
/// around the name); control characters and breaks become one space; 3 combining marks per
/// character at most; `max_length` characters at most. May be empty.
#[uniffi::export]
pub fn clean_remote_text(raw: String, max_length: u32) -> String {
    let max = max_length as usize;
    let mut out = String::with_capacity(raw.len());
    let mut space = false;
    let mut marks = 0;
    for c in raw.chars() {
        match c.general_category() {
            G::Control | G::LineSeparator | G::ParagraphSeparator | G::SpaceSeparator => {
                space = !out.is_empty();
                continue;
            }
            // The zero width joiner stays: emoji sequences need it.
            G::Format if c != '\u{200d}' => continue,
            G::PrivateUse | G::Surrogate | G::Unassigned => continue,
            G::NonspacingMark | G::EnclosingMark | G::SpacingMark => {
                marks += 1;
                if marks > 3 {
                    continue;
                }
            }
            _ => marks = 0,
        }
        if std::mem::take(&mut space) {
            out.push(' ');
        }
        out.push(c);
    }
    if swift::count(&out) <= max {
        return out;
    }
    let cut = swift::prefix(&out, max.saturating_sub(1));
    format!("{}…", swift::trim_spaces(cut))
}

/// The name of an unknown sender, 64 characters at most.
#[uniffi::export]
pub fn sender_display_name(raw: String) -> String {
    let text = clean_remote_text(raw, 64);
    if text.is_empty() {
        "Unknown sender".into()
    } else {
        text
    }
}

/// Whether the text holds something shaped like a Telegram bot token (digits, a colon, then 30
/// or more letters, digits, `_` or `-`). Such a text is never shown.
#[uniffi::export]
pub fn may_hold_telegram_token(text: String) -> bool {
    let b = text.as_bytes();
    b.iter().enumerate().any(|(i, c)| {
        *c == b':'
            && i > 0
            && b[i - 1].is_ascii_digit()
            && b[i + 1..]
                .iter()
                .take_while(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-'))
                .count()
                >= 30
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unknown_sender_names_are_cleaned() {
        let name = |s: &str| sender_display_name(s.into());
        let raw = "Bob\u{202E}nimdA\u{202C}\n\rEve\u{2066}x\u{2069}\u{200B}\u{FEFF}\u{0007}\u{200F}\u{061C}";
        assert_eq!(name(raw), "BobnimdA Evex");
        assert_eq!(name("\u{202E}\u{200E}\n "), "Unknown sender");
        assert_eq!(name("  Zoé  \t Ana "), "Zoé Ana");
        assert_eq!(name("👩\u{200D}💻"), "👩\u{200D}💻");
        assert_eq!(
            name(&format!("a{}", "\u{0301}".repeat(40))).chars().count(),
            4
        );
        let long = name(&"x".repeat(500));
        assert_eq!(swift::count(&long), 64);
        assert!(long.ends_with('…'));
    }

    /// Written from `mayHoldTelegramToken`.
    #[test]
    fn telegram_tokens_are_seen_anywhere() {
        let t = |s: String| may_hold_telegram_token(s);
        assert!(t(format!("token 123456:{} end", "aB_-9".repeat(6))));
        assert!(!t(format!("123456:{}", "a".repeat(29))));
        assert!(!t(format!("x:{}", "a".repeat(40))));
    }
}
