//! The reply text Claude Code sends while it writes it (`--include-partial-messages`): which
//! `stream_event` lines matter, the text of the message being written, and how often its row is
//! updated.

use std::time::{Duration, Instant};

use fondation_protocol::{TurnItem, TurnItemKind};
use serde_json::Value;

use crate::{ProviderEvent, TurnRequest, now_ms};

/// First Claude Code with `--include-partial-messages`: npm `@anthropic-ai/claude-code` 1.0.108
/// (1.0.107 and older have no such option and refuse it).
pub(crate) const PARTIAL_MESSAGES_SINCE: (u64, u64, u64) = (1, 0, 108);

/// Whether the CLI of `cli_version` (`claude --version`) takes `--include-partial-messages`.
/// An unknown version is taken as a current one.
pub(crate) fn supports_partial_messages(cli_version: Option<&str>) -> bool {
    cli_version
        .and_then(crate::model_catalog::parse_version)
        .is_none_or(|v| v >= PARTIAL_MESSAGES_SINCE)
}

/// Shortest time between two updates of the row.
const MIN_EVERY: Duration = Duration::from_millis(150);
/// Most bytes of row text written per second while a reply is written.
const BYTES_PER_SECOND: f64 = 200_000.0;

/// Time between two updates of a row of `shown_len` bytes: max(150 ms, bytes / 200 KB/s). Each
/// update carries the whole row (to the database and to every client), so a fixed interval
/// would cost the square of the reply's length: a 600 KB reply updated every 150 ms writes
/// gigabytes. Growing with the text, the updates write at most about 200 KB per second.
pub(crate) fn interval(shown_len: usize) -> Duration {
    MIN_EVERY.max(Duration::from_secs_f64(shown_len as f64 / BYTES_PER_SECOND))
}

/// What a `stream_event` line is for the turn.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum StreamEvent<'a> {
    /// A new API message starts: the text written so far for the message is dropped.
    MessageStart,
    /// Text of the reply.
    TextDelta(&'a str),
    /// Other content (a block starts, thinking, tool input): a sign of life, nothing to show.
    Content,
    /// The rest (`ping`, `message_delta`, block and message stops): not a sign of life, so a
    /// stream that opens and then says nothing is still caught by the first-output watchdog.
    Other,
}

/// The event of a `stream_event` line; `None` for any other line.
pub(crate) fn stream_event(val: &Value) -> Option<StreamEvent<'_>> {
    if val.get("type").and_then(Value::as_str) != Some("stream_event") {
        return None;
    }
    let ev = val.get("event");
    let kind = ev.and_then(|e| e.get("type")).and_then(Value::as_str);
    Some(match kind {
        Some("message_start") => StreamEvent::MessageStart,
        Some("content_block_start") => StreamEvent::Content,
        Some("content_block_delta") => {
            let delta = ev.and_then(|e| e.get("delta"));
            match delta.and_then(|d| d.get("type")).and_then(Value::as_str) {
                Some("text_delta") => delta
                    .and_then(|d| d.get("text"))
                    .and_then(Value::as_str)
                    .map_or(StreamEvent::Content, StreamEvent::TextDelta),
                _ => StreamEvent::Content,
            }
        }
        _ => StreamEvent::Other,
    })
}

/// The text of the message being written, and when its row was last updated.
#[derive(Debug, Default)]
pub(crate) struct LiveText {
    text: String,
    sent_at: Option<Instant>,
    unsent: bool,
}

impl LiveText {
    /// Some of this message's text reached its row.
    pub(crate) fn shown(&self) -> bool {
        self.sent_at.is_some()
    }
}

impl LiveText {
    /// A new message (or the whole one arrived): nothing written yet.
    pub(crate) fn clear(&mut self) {
        *self = Self::default();
    }

    pub(crate) fn push(&mut self, delta: &str) {
        if !delta.is_empty() {
            self.text.push_str(delta);
            self.unsent = true;
        }
    }

    pub(crate) fn text(&self) -> &str {
        &self.text
    }

    /// Text not shown yet.
    pub(crate) fn pending(&self) -> bool {
        self.unsent
    }

    /// The row (of `shown_len` bytes) should be updated now.
    pub(crate) fn due(&self, shown_len: usize, now: Instant) -> bool {
        self.unsent
            && self
                .sent_at
                .is_none_or(|at| now.duration_since(at) >= interval(shown_len))
    }

    pub(crate) fn mark_sent(&mut self, now: Instant) {
        self.sent_at = Some(now);
        self.unsent = false;
    }
}

/// The row's text: the finished text blocks of the segment, then the one being written, as
/// paragraphs (the same joining as the whole message gets).
pub(crate) fn shown(done: &str, live: &str) -> String {
    if done.is_empty() {
        live.to_string()
    } else {
        format!("{done}\n\n{live}")
    }
}

/// Length of [`shown`] without building it.
pub(crate) fn shown_len(done: &str, live: &str) -> usize {
    if done.is_empty() {
        live.len()
    } else {
        done.len() + 2 + live.len()
    }
}

/// The reply row of `id` back to the text that stands: still being written, or empty and done
/// when no text stands (there is no event that removes a row).
pub(crate) fn standing_row(req: &TurnRequest, id: &str, standing: &str) -> ProviderEvent {
    if !standing.is_empty() {
        return streaming_row(req, id, standing.to_string());
    }
    ProviderEvent::ItemUpserted(TurnItem {
        id: id.to_string(),
        thread_id: req.thread_id.clone(),
        run_id: req.run_id.clone(),
        ordinal: 0,
        created_at_ms: now_ms(),
        updated_at_ms: now_ms(),
        kind: TurnItemKind::AssistantMessage {
            text: String::new(),
            streaming: false,
        },
    })
}

/// The reply row of `id` with `text`, still being written.
pub(crate) fn streaming_row(req: &TurnRequest, id: &str, text: String) -> ProviderEvent {
    ProviderEvent::ItemUpserted(TurnItem {
        id: id.to_string(),
        thread_id: req.thread_id.clone(),
        run_id: req.run_id.clone(),
        ordinal: 0,
        created_at_ms: now_ms(),
        updated_at_ms: now_ms(),
        kind: TurnItemKind::AssistantMessage {
            text,
            streaming: true,
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn the_flag_is_given_from_1_0_108() {
        assert!(supports_partial_messages(None));
        assert!(supports_partial_messages(Some("2.1.355 (Claude Code)")));
        assert!(supports_partial_messages(Some("1.0.108 (Claude Code)")));
        assert!(!supports_partial_messages(Some("1.0.107 (Claude Code)")));
        assert!(!supports_partial_messages(Some("0.2.126")));
    }

    #[test]
    fn the_interval_grows_with_the_text() {
        assert_eq!(interval(0), MIN_EVERY);
        assert_eq!(interval(30_000), MIN_EVERY);
        assert_eq!(interval(200_000), Duration::from_secs(1));
        assert_eq!(interval(600_000), Duration::from_secs(3));
    }

    #[test]
    fn only_content_is_a_sign_of_life() {
        let ev = |e: Value| json!({"type": "stream_event", "event": e});
        let start = ev(json!({"type": "message_start", "message": {}}));
        assert_eq!(stream_event(&start), Some(StreamEvent::MessageStart));
        let text = ev(
            json!({"type": "content_block_delta", "delta": {"type": "text_delta", "text": "un"}}),
        );
        assert_eq!(stream_event(&text), Some(StreamEvent::TextDelta("un")));
        for content in [
            json!({"type": "content_block_start", "content_block": {"type": "text"}}),
            json!({"type": "content_block_delta", "delta": {"type": "thinking_delta", "thinking": "x"}}),
            json!({"type": "content_block_delta", "delta": {"type": "input_json_delta", "partial_json": "{"}}),
        ] {
            assert_eq!(stream_event(&ev(content)), Some(StreamEvent::Content));
        }
        for other in [
            "ping",
            "message_delta",
            "content_block_stop",
            "message_stop",
        ] {
            assert_eq!(
                stream_event(&ev(json!({ "type": other }))),
                Some(StreamEvent::Other)
            );
        }
        assert_eq!(stream_event(&json!({"type": "assistant"})), None);
    }

    #[test]
    fn live_text_is_due_once_per_interval() {
        let t0 = Instant::now();
        let mut live = LiveText::default();
        assert!(!live.due(0, t0));
        live.push("un");
        assert!(live.due(2, t0));
        live.mark_sent(t0);
        live.push(" deux");
        assert!(live.pending());
        assert!(!live.due(7, t0 + Duration::from_millis(100)));
        assert!(live.due(7, t0 + Duration::from_millis(150)));
        assert!(!live.due(600_000, t0 + Duration::from_secs(2)));
        assert_eq!(shown("a", live.text()), "a\n\nun deux");
        assert_eq!(shown_len("a", live.text()), shown("a", live.text()).len());
        live.clear();
        assert_eq!(live.text(), "");
        assert!(!live.pending());
    }
}
