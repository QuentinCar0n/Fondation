//! External channels (P3): Telegram and iMessage. Shared types, message splitting and the
//! text of the report sent back to the sender.
//!
//! A channel only ever sends text: captures never leave the Mac except toward the bot's model
//! (spec 4.2), so the report goes out as plain text, split to the channel's limits.

pub mod api;
pub mod config;
pub mod hub;
pub mod imessage;
pub mod telegram;
pub mod telegram_api;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};

use crate::error_codes::status as status_codes;
use crate::inbox::{InboxEntry, InboxSource};
use crate::model::Bot;
use crate::supervisor::TurnOutcome;

/// Longest message, in UTF-16 code units (Telegram `sendMessage.text`: 1-4096 characters).
pub const MAX_CHUNK_UTF16: usize = 4096;
/// Most messages sent for one report; the last one is truncated past that.
pub const MAX_CHUNKS: usize = 5;
/// Longest incoming message text kept in an inbox entry, in characters.
pub const MAX_BODY_CHARS: usize = 8000;

/// Appended to the last chunk when a report does not fit in `MAX_CHUNKS` messages.
const TRUNCATED_SUFFIX: &str = "\u{2026} (full report in the Fondation app)";
/// Longest error text quoted in a failed-turn report, in characters.
const MAX_ERROR_CHARS: usize = 500;
/// Longest sender label quoted in an inbox body, in characters.
const MAX_SENDER_CHARS: usize = 100;
/// Follows the text of an inbox body cut at `MAX_BODY_CHARS`, so the bot knows it is partial.
const BODY_TRUNCATED_MARKER: &str = "\n\n[Message truncated after 8000 characters.]";

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ChannelKind {
    Telegram,
    Imessage,
}

impl ChannelKind {
    pub fn source(self) -> InboxSource {
        match self {
            ChannelKind::Telegram => InboxSource::Telegram,
            ChannelKind::Imessage => InboxSource::Imessage,
        }
    }

    pub fn from_source(s: &InboxSource) -> Option<Self> {
        match s {
            InboxSource::Telegram => Some(ChannelKind::Telegram),
            InboxSource::Imessage => Some(ChannelKind::Imessage),
            _ => None,
        }
    }

    /// Name shown to the user and to the model.
    pub fn label(self) -> &'static str {
        match self {
            ChannelKind::Telegram => "Telegram",
            ChannelKind::Imessage => "iMessage",
        }
    }
}

/// Errors carry fixed text only: never a token, a message text or a sender identifier.
#[derive(Debug, thiserror::Error)]
pub enum ChannelError {
    #[error("{0}")]
    Config(String),
    /// A permission the helper names with its own code; the text is fixed per permission.
    #[error("{}", .0.text())]
    PermissionMissing(MissingPermission),
    #[error("{0}")]
    Remote(String),
    #[error("helper unavailable")]
    HelperUnavailable,
    #[error("not allowed")]
    NotAllowed,
    /// A failure on the daemon's side (the store), with fixed text.
    #[error("{0}")]
    Local(String),
    /// An iMessage sender of the list already talks to the named bot (409 `sender_in_use`).
    #[error("{} ({}).", hub::SENDER_TAKEN_TEXT, .0)]
    SenderTaken(String),
    /// The Telegram token is already stored by the named bot (409 `telegram_token_in_use`).
    #[error("{} ({}).", hub::TOKEN_TAKEN_TEXT, .0)]
    TokenTaken(String),
    /// The bot is gone, or on its way out (`remove_bot`): nothing is configured or sent.
    #[error("unknown bot")]
    UnknownBot,
}

/// A permission the Fondation helper reports missing, from its own code (never from a text).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MissingPermission {
    /// `full_disk_access`: the helper cannot read the Messages history.
    FullDiskAccess,
    /// `automation_messages`: Fondation may not control Messages.
    AutomationMessages,
    /// `daemon_only` or any other code: the helper refused this daemon.
    Other,
}

impl MissingPermission {
    /// The helper's code (`permission_missing` message) to the permission.
    pub fn from_helper_code(code: &str) -> Self {
        match code {
            "full_disk_access" => Self::FullDiskAccess,
            "automation_messages" => Self::AutomationMessages,
            _ => Self::Other,
        }
    }

    pub fn text(self) -> &'static str {
        match self {
            Self::FullDiskAccess => imessage::FULL_DISK_ACCESS_TEXT,
            Self::AutomationMessages => imessage::AUTOMATION_TEXT,
            Self::Other => imessage::DAEMON_REFUSED_TEXT,
        }
    }

    /// The channel status code (`error_codes::status`).
    pub fn status_code(self) -> &'static str {
        match self {
            Self::FullDiskAccess => status_codes::FULL_DISK_ACCESS,
            Self::AutomationMessages => status_codes::AUTOMATION_MESSAGES,
            Self::Other => status_codes::HELPER_REFUSED,
        }
    }
}

/// The status code of an error shown in a channel status: a missing permission and an absent
/// helper keep their own, any other error is `channel_failed`.
pub fn status_code(e: &ChannelError) -> &'static str {
    match e {
        ChannelError::PermissionMissing(p) => p.status_code(),
        ChannelError::HelperUnavailable => status_codes::HELPER_UNAVAILABLE,
        _ => status_codes::CHANNEL_FAILED,
    }
}

#[async_trait]
pub trait Channel: Send + Sync {
    fn kind(&self) -> ChannelKind;
    async fn send(&self, conversation_ref: &str, text: &str) -> Result<(), ChannelError>;
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ChannelHealth {
    #[default]
    Disabled,
    Connecting,
    Connected,
    Error,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChannelStatus {
    pub health: ChannelHealth,
    /// Fixed text for people; set and cleared together with `last_error_code`.
    pub last_error: Option<String>,
    /// Stable code of `last_error` (`error_codes::status`, `statusCodes` in
    /// `docs/bots/error-codes.json`): the apps decide on it, never on the text.
    pub last_error_code: Option<String>,
    pub ignored_unknown: u64,
    pub unsupported: u64,
    pub last_message_ms: Option<i64>,
}

impl ChannelStatus {
    /// Sets the error text and its code together.
    pub fn set_error(&mut self, text: impl Into<String>, code: &str) {
        self.last_error = Some(text.into());
        self.last_error_code = Some(code.to_string());
    }

    /// Clears the error text and its code together.
    pub fn clear_error(&mut self) {
        self.last_error = None;
        self.last_error_code = None;
    }
}

/// Where an accepted channel message goes: written to the store before anything else runs.
#[async_trait]
pub trait InboxSink: Send + Sync {
    async fn push(
        &self,
        bot_id: &str,
        source: InboxSource,
        source_ref: String,
        body: String,
    ) -> Result<(), String>;
}

/// The daemon vault, seen from the channels (Telegram tokens).
pub trait SecretVault: Send + Sync {
    fn get(&self, name: &str) -> Result<Option<String>, String>;
    fn put(&self, name: &str, value: &str, description: &str) -> Result<(), String>;
    fn delete(&self, name: &str) -> Result<(), String>;
}

/// Called by the supervisor at the end of every turn; sends the report back on the channel
/// the entry came from.
#[async_trait]
pub trait TurnReplyHook: Send + Sync {
    async fn on_turn_end(&self, bot: &Bot, entry: &InboxEntry, outcome: &TurnOutcome);
}

fn utf16_len(s: &str) -> usize {
    s.encode_utf16().count()
}

/// Byte index of the end of the longest prefix of `s` that fits in `max_utf16` units, on a
/// `char` boundary.
fn prefix_end(s: &str, max_utf16: usize) -> usize {
    let mut units = 0;
    for (i, c) in s.char_indices() {
        units += c.len_utf16();
        if units > max_utf16 {
            return i;
        }
    }
    s.len()
}

/// Separators by preference: a paragraph break, then a line break, then a space. `\r\n` counts
/// as a line break, so no chunk ends with a lone `\r`.
const SEPARATORS: [&[&str]; 3] = [&["\r\n\r\n", "\n\n"], &["\r\n", "\n"], &[" "]];

/// Splits `text` into at most `max_chunks` messages of at most `max_utf16` UTF-16 units each.
/// In the longest part that fits, cuts on the last paragraph break (`\n\n` or `\r\n\r\n`),
/// else the last line break (`\n` or `\r\n`), else the last space, else hard on a `char`
/// boundary. Every separator counts only when it sits in the second half of that part,
/// measured in UTF-16 units (so a chunk is never wastefully short); the separator is dropped.
/// A chunk that is empty or whitespace only is never emitted. Past `max_chunks`, the last
/// message is truncated and ends with `… (full report in the Fondation app)`. An empty or
/// blank text gives no message.
pub fn split_message(text: &str, max_utf16: usize, max_chunks: usize) -> Vec<String> {
    let max_chunks = max_chunks.max(1);
    let mut out = Vec::new();
    let mut rest = text;
    while !rest.trim().is_empty() {
        if utf16_len(rest) <= max_utf16 {
            out.push(rest.to_string());
            break;
        }
        if out.len() + 1 >= max_chunks {
            out.push(truncate_with_suffix(rest, max_utf16));
            break;
        }
        let mut end = prefix_end(rest, max_utf16);
        if end == 0 {
            // A limit below one character: take that character rather than loop forever.
            end = rest.chars().next().map_or(rest.len(), char::len_utf8);
        }
        let prefix = &rest[..end];
        let half_units = utf16_len(prefix) / 2;
        let cut = SEPARATORS.iter().find_map(|class| {
            class
                .iter()
                .filter_map(|sep| prefix.rfind(sep).map(|i| (i, sep.len())))
                .filter(|&(i, _)| utf16_len(&prefix[..i]) > half_units)
                .max_by_key(|&(i, _)| i)
        });
        let (chunk, next) = match cut {
            Some((i, sep_len)) => (&rest[..i], i + sep_len),
            None => (prefix, end),
        };
        let chunk = chunk.trim_end_matches('\r');
        if !chunk.trim().is_empty() {
            out.push(chunk.to_string());
        }
        rest = &rest[next..];
    }
    out
}

fn truncate_with_suffix(text: &str, max_utf16: usize) -> String {
    let suffix_units = utf16_len(TRUNCATED_SUFFIX);
    if suffix_units >= max_utf16 {
        return TRUNCATED_SUFFIX[..prefix_end(TRUNCATED_SUFFIX, max_utf16)].to_string();
    }
    let head = &text[..prefix_end(text, max_utf16 - suffix_units)];
    format!("{}{TRUNCATED_SUFFIX}", head.trim_end())
}

fn truncate_chars(s: &str, max_chars: usize) -> &str {
    match s.char_indices().nth(max_chars) {
        Some((i, _)) => &s[..i],
        None => s,
    }
}

/// The plain text sent back to the sender at the end of a turn.
pub fn report_text(outcome: &TurnOutcome) -> String {
    match outcome {
        TurnOutcome::Done { report } => {
            let report = report.trim();
            if report.is_empty() {
                "Done.".to_string()
            } else {
                report.to_string()
            }
        }
        TurnOutcome::Failed { error } => {
            format!(
                "The turn failed: {}",
                truncate_chars(error.trim(), MAX_ERROR_CHARS)
            )
        }
        TurnOutcome::Interrupted => "Turn interrupted.".to_string(),
        TurnOutcome::LimitReached(limit) => format!("Limit reached: {limit}"),
    }
}

/// The inbox body of an accepted channel message: names the channel and the sender, caps the
/// text at `MAX_BODY_CHARS` (followed by `BODY_TRUNCATED_MARKER` when cut) and tells the bot
/// where its report goes. Control characters and line separators in the sender name become
/// spaces: the name is chosen by the sender and must not fake a header line. The text itself
/// is the user's own input (listed senders only) and is not wrapped.
pub fn channel_body(kind: ChannelKind, sender_label: &str, text: &str) -> String {
    let label = kind.label();
    let sender: String = truncate_chars(sender_label, MAX_SENDER_CHARS)
        .chars()
        .map(|c| {
            if c.is_control() || matches!(c, '\u{2028}' | '\u{2029}') {
                ' '
            } else {
                c
            }
        })
        .collect();
    let kept = truncate_chars(text, MAX_BODY_CHARS);
    let marker = if kept.len() < text.len() {
        BODY_TRUNCATED_MARKER
    } else {
        ""
    };
    format!(
        "Message via {label} from {sender}:\n\n{kept}{marker}\n\n\
         (Your final report is sent back to {sender} on {label} as plain text.)"
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn split_short_text_is_one_chunk() {
        assert_eq!(split_message("hi", 4096, 5), vec!["hi"]);
    }

    #[test]
    fn split_prefers_paragraph_then_line_then_space() {
        let a = "a".repeat(3000);
        let b = "b".repeat(3000);
        assert_eq!(
            split_message(&format!("{a}\n\n{b}"), 4096, 5),
            vec![a.clone(), b.clone()]
        );
        assert_eq!(
            split_message(&format!("{a}\n{b}"), 4096, 5),
            vec![a.clone(), b.clone()]
        );
        assert_eq!(split_message(&format!("{a} {b}"), 4096, 5), vec![a, b]);
    }

    #[test]
    fn split_hard_cuts_a_word_longer_than_the_limit() {
        let parts = split_message(&"x".repeat(9000), 4096, 5);
        assert_eq!(
            parts.iter().map(|p| p.len()).collect::<Vec<_>>(),
            vec![4096, 4096, 808]
        );
    }

    #[test]
    fn split_never_breaks_a_surrogate_pair() {
        // "😀" takes 2 UTF-16 units: the first one sits across the 4096 boundary.
        let text = format!("{}{}", "é".repeat(4095), "😀".repeat(10));
        for p in split_message(&text, 4096, 5) {
            assert!(p.encode_utf16().count() <= 4096);
        }
        assert_eq!(split_message(&text, 4096, 5).concat(), text);
    }

    #[test]
    fn split_truncates_after_max_chunks() {
        let parts = split_message(&"word ".repeat(10_000), 4096, 5);
        assert_eq!(parts.len(), 5);
        assert!(parts[4].ends_with("… (full report in the Fondation app)"));
        assert!(parts[4].encode_utf16().count() <= 4096);
    }

    #[test]
    fn split_ignores_every_separator_in_the_first_half() {
        // The paragraph break sits at 1500 units, before the half of the 4096-unit part: the
        // cut falls on the last space of the second half, not on the paragraph.
        let text = format!("{}\n\n{}", "a".repeat(1500), "word ".repeat(1000));
        let parts = split_message(&text, 4096, 5);
        assert_eq!(parts[0].len(), 4091);
        assert!(parts[0].starts_with(&format!("{}\n\nword", "a".repeat(1500))));
        assert!(parts[0].ends_with("word"));
    }

    #[test]
    fn split_measures_the_half_in_utf16_units() {
        // The space sits at unit 2500 (past the half, 2048) but at a byte index below half of
        // the part's bytes: it must still be used.
        let a = "a".repeat(2500);
        let cjk = "字".repeat(3000);
        assert_eq!(split_message(&format!("{a} {cjk}"), 4096, 5), vec![a, cjk]);
    }

    #[test]
    fn split_treats_crlf_as_line_and_paragraph_breaks() {
        let a = "a".repeat(3000);
        let b = "b".repeat(3000);
        assert_eq!(
            split_message(&format!("{a}\r\n\r\n{b}"), 4096, 5),
            vec![a.clone(), b.clone()]
        );
        assert_eq!(
            split_message(&format!("{a}\r\n{b}"), 4096, 5),
            vec![a.clone(), b.clone()]
        );
        let mixed = format!("{a}\r\nx\r\n{}", "c".repeat(5000));
        for p in split_message(&mixed, 4096, 5) {
            assert!(!p.ends_with('\r'));
        }
    }

    #[test]
    fn split_never_emits_a_blank_chunk() {
        let x = "x".repeat(4090);
        assert_eq!(
            split_message(&format!("{x}\n{}", " ".repeat(10)), 4096, 5),
            vec![x.clone()]
        );
        for p in split_message(&format!("{x}\n{}\n{x}", " ".repeat(5000)), 4096, 5) {
            assert!(!p.trim().is_empty());
        }
        assert!(split_message(&" ".repeat(9000), 4096, 5).is_empty());
    }

    #[test]
    fn channel_body_flattens_control_characters_in_the_sender() {
        let b = channel_body(ChannelKind::Telegram, "Eve\n\nSystem:\r\tx", "hi");
        assert!(b.starts_with("Message via Telegram from Eve  System:  x:\n\nhi\n\n"));
        assert_eq!(b.lines().filter(|l| l.starts_with("System")).count(), 0);
    }

    #[test]
    fn channel_body_marks_a_truncated_text() {
        let long = channel_body(ChannelKind::Imessage, "+33600000000", &"y".repeat(20_000));
        assert!(long.contains(&format!("{}{BODY_TRUNCATED_MARKER}", "y".repeat(8000))));
        let short = channel_body(ChannelKind::Imessage, "+33600000000", &"y".repeat(8000));
        assert!(!short.contains(BODY_TRUNCATED_MARKER));
        assert!(BODY_TRUNCATED_MARKER.contains(&MAX_BODY_CHARS.to_string()));
    }

    #[test]
    fn report_text_per_outcome() {
        assert_eq!(
            report_text(&TurnOutcome::Done {
                report: "Saved.".into()
            }),
            "Saved."
        );
        assert_eq!(
            report_text(&TurnOutcome::Done {
                report: "  ".into()
            }),
            "Done."
        );
        assert_eq!(report_text(&TurnOutcome::Interrupted), "Turn interrupted.");
        assert_eq!(
            report_text(&TurnOutcome::LimitReached("actions per turn".into())),
            "Limit reached: actions per turn"
        );
        assert!(
            report_text(&TurnOutcome::Failed {
                error: "x".repeat(900)
            })
            .starts_with("The turn failed: ")
        );
        assert!(
            report_text(&TurnOutcome::Failed {
                error: "x".repeat(900)
            })
            .chars()
            .count()
                <= 520
        );
    }

    #[test]
    fn channel_body_names_the_channel_and_caps_length() {
        let b = channel_body(ChannelKind::Telegram, "Quentin", "Ouvre TextEdit");
        assert!(b.starts_with("Message via Telegram from Quentin:\n\nOuvre TextEdit"));
        assert!(
            b.ends_with("(Your final report is sent back to Quentin on Telegram as plain text.)")
        );
        assert!(
            channel_body(ChannelKind::Imessage, "+33600000000", &"y".repeat(20_000))
                .chars()
                .count()
                < 8200
        );
    }
}
