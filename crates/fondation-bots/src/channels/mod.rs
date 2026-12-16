//! External channels (P3): Telegram and iMessage. Shared types, message splitting and the
//! text of the report sent back to the sender.
//!
//! A channel only ever sends text: captures never leave the Mac except toward the bot's model
//! (spec 4.2), so the report goes out as plain text, split to the channel's limits.

use async_trait::async_trait;
use serde::{Deserialize, Serialize};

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
    #[error("{0}")]
    PermissionMissing(String),
    #[error("{0}")]
    Remote(String),
    #[error("helper unavailable")]
    HelperUnavailable,
    #[error("not allowed")]
    NotAllowed,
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
    pub last_error: Option<String>,
    pub ignored_unknown: u64,
    pub unsupported: u64,
    pub last_message_ms: Option<i64>,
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

/// Splits `text` into at most `max_chunks` messages of at most `max_utf16` UTF-16 units each.
/// Cuts on the last `\n\n` of the part that fits, else `\n`, else a space (only when it sits
/// in the second half of that part), else hard on a `char` boundary; the separator is dropped.
/// Past `max_chunks`, the last message is truncated and ends with
/// `… (full report in the Fondation app)`. An empty text gives no message.
pub fn split_message(text: &str, max_utf16: usize, max_chunks: usize) -> Vec<String> {
    let max_chunks = max_chunks.max(1);
    let mut out = Vec::new();
    let mut rest = text;
    while !rest.is_empty() {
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
        let half = end / 2;
        let cut = ["\n\n", "\n", " "].iter().find_map(|sep| {
            prefix
                .rfind(sep)
                .filter(|&i| i > half)
                .map(|i| (i, sep.len()))
        });
        match cut {
            Some((i, sep_len)) => {
                out.push(rest[..i].to_string());
                rest = &rest[i + sep_len..];
            }
            None => {
                out.push(prefix.to_string());
                rest = &rest[end..];
            }
        }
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
/// text at `MAX_BODY_CHARS` and tells the bot where its report goes.
pub fn channel_body(kind: ChannelKind, sender_label: &str, text: &str) -> String {
    let label = kind.label();
    let sender = truncate_chars(sender_label, MAX_SENDER_CHARS);
    let text = truncate_chars(text, MAX_BODY_CHARS);
    format!(
        "Message via {label} from {sender}:\n\n{text}\n\n\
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
