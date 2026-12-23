//! Copy rules of the composer, the plan card, the page info button and the sidebar
//! (`ComposerSendText.swift`, `SharedViews.swift`, `PageInfo.swift`, `ThreadCopyRules.swift`).

use crate::logic::swift;

/// The text the user committed: `text` without its marked range (an inline prediction or an
/// input method composition). Offsets are UTF-16 units; an invalid range changes nothing.
#[uniffi::export]
pub fn committed_text(text: String, marked_start: Option<u32>, marked_length: u32) -> String {
    let range = (|| {
        let start = marked_start? as usize;
        let end = start.checked_add(marked_length as usize)?;
        Some((
            swift::utf16_to_byte(&text, start)?,
            swift::utf16_to_byte(&text, end)?,
        ))
    })();
    match range {
        Some((a, b)) if marked_length > 0 => format!("{}{}", &text[..a], &text[b..]),
        _ => text,
    }
}

/// Whether the text holds something to send.
#[uniffi::export]
pub fn has_sendable_text(text: String) -> bool {
    !swift::trim(&text).is_empty()
}

/// Settings of the system text input on the composer: nothing the user did not type may land in
/// a text an agent executes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct ComposerInputPolicy {
    pub inline_predictions: bool,
    pub automatic_text_completion: bool,
    pub continuous_spell_checking: bool,
    pub automatic_spelling_correction: bool,
}

#[uniffi::export]
pub fn composer_input_policy() -> ComposerInputPolicy {
    ComposerInputPolicy {
        inline_predictions: false,
        automatic_text_completion: false,
        continuous_spell_checking: true,
        automatic_spelling_correction: true,
    }
}

/// A plan as a file.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PlanExport {
    pub file_name: String,
    pub text: String,
}

/// `title`: the plan's, `Proposed plan` when it has none.
#[uniffi::export]
pub fn plan_export(title: Option<String>, markdown: String) -> PlanExport {
    use unicode_segmentation::UnicodeSegmentation;
    let title = title.unwrap_or_else(|| "Proposed plan".into());
    let mut name = String::new();
    for g in title.to_lowercase().graphemes(true) {
        let keeps = g
            .chars()
            .next()
            .is_some_and(|c| swift::is_letter(c) || swift::is_number(c));
        if keeps {
            name.push_str(g);
        } else if !name.ends_with('-') {
            name.push('-');
        }
    }
    let base = match name.trim_matches('-') {
        "" => "plan",
        n => n,
    };
    PlanExport {
        file_name: format!("{base}.md"),
        text: if markdown.starts_with('#') {
            markdown
        } else {
            format!("# {title}\n\n{markdown}")
        },
    }
}

/// An explanation of a settings section: what stays under it and what the page's info button
/// shows.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PageInfoSplit {
    pub inline: Option<String>,
    pub more: Option<String>,
}

const INLINE_LIMIT: usize = 90;

/// A text of 90 characters or less stays whole. A longer one keeps its first sentence when that
/// one is short, and the full text goes to the info button.
#[uniffi::export]
pub fn split_page_info(text: String) -> PageInfoSplit {
    let t = swift::trim(&text);
    let size = swift::count(t);
    if size <= INLINE_LIMIT {
        return PageInfoSplit {
            inline: (!t.is_empty()).then(|| t.into()),
            more: None,
        };
    }
    let first = t
        .as_bytes()
        .windows(2)
        .position(|w| b".?!".contains(&w[0]) && w[1] == b' ')
        .map(|i| swift::trim_spaces(&t[..=i]))
        .filter(|f| {
            let n = swift::count(f);
            n <= INLINE_LIMIT && n < size
        });
    PageInfoSplit {
        inline: first.map(Into::into),
        more: Some(t.into()),
    }
}

/// A thread's error as its banner shows it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThreadErrorText {
    /// The `message` of a JSON error body, else the text itself.
    pub collapsed: String,
    pub can_expand: bool,
}

#[uniffi::export]
pub fn thread_error_text(error: String) -> ThreadErrorText {
    let collapsed = swift::json_object(&error)
        .and_then(|o| {
            let m = o.get("error")?.as_object()?.get("message")?.as_str()?;
            (!swift::trim(m).is_empty()).then(|| m.to_string())
        })
        .unwrap_or_else(|| error.clone());
    ThreadErrorText {
        can_expand: collapsed != error
            || swift::count(&error) > 180
            || swift::has_line_feed(&error),
        collapsed,
    }
}

/// Title of a draft in the sidebar: its first line, else its attachments.
#[uniffi::export]
pub fn draft_preview(prompt: String, attachment_count: u32) -> String {
    let first = swift::split_line_feed(swift::trim(&prompt))
        .next()
        .unwrap_or_default()
        .trim_end_matches('\r');
    match (first, attachment_count) {
        ("", 0) => "New thread".into(),
        ("", 1) => "1 attachment".into(),
        ("", n) => format!("{n} attachments"),
        (text, _) => text.into(),
    }
}

/// What a screen reader says for a draft row.
#[uniffi::export]
pub fn draft_accessibility_label(preview: String) -> String {
    format!("{preview}, Unsent draft")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn composer_turns_off_text_the_user_did_not_type() {
        let p = composer_input_policy();
        assert!(!p.inline_predictions && !p.automatic_text_completion);
        assert!(p.continuous_spell_checking && p.automatic_spelling_correction);
    }

    #[test]
    fn marked_text_is_not_sent() {
        let c = |t: &str, at, n| committed_text(t.into(), at, n);
        assert_eq!(c("The ", Some(0), 4), "");
        assert_eq!(c("fix the build", Some(8), 5), "fix the ");
        assert_eq!(c("fix", None, 0), "fix");
        assert_eq!(c("fix", Some(2), 9), "fix");
        // UTF-16 offsets, never inside a pair.
        assert_eq!(c("😀ab", Some(2), 1), "😀b");
        assert_eq!(c("😀ab", Some(1), 1), "😀ab");
    }

    #[test]
    fn empty_or_whitespace_sends_nothing() {
        assert!(!has_sendable_text("".into()));
        assert!(!has_sendable_text("  \n\t ".into()));
        assert!(has_sendable_text(" The ".into()));
    }

    /// Written from `ProposedPlanCard`.
    #[test]
    fn plans_export_with_a_clean_name() {
        let e = plan_export(Some("  Fix: the API (v2)! ".into()), "Do it".into());
        assert_eq!(e.file_name, "fix-the-api-v2.md");
        assert_eq!(e.text, "#   Fix: the API (v2)! \n\nDo it");
        let e = plan_export(Some("!!".into()), "# Done".into());
        assert_eq!(
            (e.file_name.as_str(), e.text.as_str()),
            ("plan.md", "# Done")
        );
        assert_eq!(plan_export(None, "x".into()).file_name, "proposed-plan.md");
    }

    fn info(t: &str) -> (Option<String>, Option<String>) {
        let s = split_page_info(t.into());
        (s.inline, s.more)
    }

    #[test]
    fn short_text_stays_whole() {
        let t = "Number of unread notifications on the Dock icon.";
        assert_eq!(info(t), (Some(t.into()), None));
        assert_eq!(info("   "), (None, None));
    }

    #[test]
    fn long_text_keeps_its_first_sentence_and_hands_the_whole_text_on() {
        let t = "Repeats of the same event are grouped into one notice with a count. Reading a thread on one device clears its notifications on the others.";
        let first = "Repeats of the same event are grouped into one notice with a count.";
        assert_eq!(info(t), (Some(first.into()), Some(t.into())));
    }

    #[test]
    fn long_first_sentence_moves_entirely() {
        let t = "Values live in this Mac's Keychain and never in a chat, and an agent asks for a secret by name and gets it only after you approve that use.";
        assert_eq!(info(t), (None, Some(t.into())));
    }

    /// Written from `ThreadCopyRules.swift`.
    #[test]
    fn json_errors_collapse_to_their_message() {
        let e = thread_error_text(r#"{"error":{"message":"Too busy"}}"#.into());
        assert_eq!((e.collapsed.as_str(), e.can_expand), ("Too busy", true));
        let raw = r#"{"error":{"message":"  "}}"#;
        let e = thread_error_text(raw.into());
        assert_eq!((e.collapsed.as_str(), e.can_expand), (raw, false));
        assert!(thread_error_text("a\nb".into()).can_expand);
        assert!(!thread_error_text("a".repeat(180)).can_expand);
        assert!(thread_error_text("a".repeat(181)).can_expand);
    }

    #[test]
    fn drafts_show_their_first_line_or_their_files() {
        let p = |t: &str, n| draft_preview(t.into(), n);
        assert_eq!(p("  Hello\nworld", 3), "Hello");
        assert_eq!(
            (p(" ", 1), p("", 4), p("", 0)),
            (
                "1 attachment".into(),
                "4 attachments".into(),
                "New thread".into()
            )
        );
        assert_eq!(draft_accessibility_label("Hi".into()), "Hi, Unsent draft");
    }
}
