//! The reply text Claude Code sends while it writes it (`--include-partial-messages`): which
//! `stream_event` lines matter, the reply row they fill, and how often that row is updated.

use std::time::{Duration, Instant};

use fondation_protocol::{TurnItem, TurnItemKind};
use serde_json::Value;

use crate::{ProviderEvent, TurnRequest, now_ms};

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
    /// The API message is finished: what it said stands.
    MessageStop,
    /// The rest (`ping`, `message_delta`, block stops): not a sign of life, so a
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
        Some("message_stop") => StreamEvent::MessageStop,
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

/// API message id of an `assistant` line or of a `message_start` event.
pub(crate) fn message_id(val: &Value) -> Option<&str> {
    val.pointer("/message/id")
        .or_else(|| val.pointer("/event/message/id"))
        .and_then(Value::as_str)
}

/// The CLI's own error text ("Not logged in · Please run /login", "API Error: 529"), printed as an
/// assistant message before the error result: the failure row says it, not a reply. Claude Code
/// 2.1.89 to 2.1.112 print it without `is_api_error_message`: an `error` on a message of the model
/// `<synthetic>` (read from 2.1.100).
pub(crate) fn is_api_error(val: &Value) -> bool {
    val.get("is_api_error_message").and_then(Value::as_bool) == Some(true)
        || (val.get("error").is_some_and(|e| !e.is_null())
            && val.pointer("/message/model").and_then(Value::as_str) == Some("<synthetic>"))
}

/// The text of the message being written, and when its row was last updated.
#[derive(Debug, Default)]
struct LiveText {
    text: String,
    sent_at: Option<Instant>,
    unsent: bool,
}

impl LiveText {
    /// Some of this message's text reached its row.
    fn shown(&self) -> bool {
        self.sent_at.is_some()
    }

    /// A new message (or the whole one arrived): nothing written yet.
    fn clear(&mut self) {
        *self = Self::default();
    }

    fn push(&mut self, delta: &str) {
        if !delta.is_empty() {
            self.text.push_str(delta);
            self.unsent = true;
        }
    }

    /// The row (of `shown_len` bytes) should be updated now.
    fn due(&self, shown_len: usize, now: Instant) -> bool {
        self.unsent
            && self
                .sent_at
                .is_none_or(|at| now.duration_since(at) >= interval(shown_len))
    }

    fn mark_sent(&mut self, now: Instant) {
        self.sent_at = Some(now);
        self.unsent = false;
    }
}

/// An API message that is not finished yet.
#[derive(Debug)]
struct Attempt {
    id: Option<String>,
    /// Length of [`ReplyRow::done`] when it started.
    from: usize,
}

/// The reply row of a segment of the turn. A tool call closes the segment and the text after it
/// opens a new row, so text and tools keep their true order; the text blocks of one segment are
/// paragraphs of the same row. The methods return the update to send, if any.
#[derive(Debug)]
pub(crate) struct ReplyRow {
    id: String,
    /// The finished text blocks.
    done: String,
    /// The block being written, shown after `done` until the whole one takes its place.
    live: LiveText,
    /// A row of this id was sent: it has its place in the thread for good.
    sent: bool,
    /// The row as last sent is still streaming.
    open: bool,
    /// The row as last sent holds text that was dropped since.
    stale: bool,
    attempt: Option<Attempt>,
}

impl ReplyRow {
    pub(crate) fn new() -> Self {
        Self {
            id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
            done: String::new(),
            live: LiveText::default(),
            sent: false,
            open: false,
            stale: false,
            attempt: None,
        }
    }

    fn update(&mut self, req: &TurnRequest, streaming: bool) -> ProviderEvent {
        self.sent = true;
        self.open = streaming;
        self.stale = false;
        ProviderEvent::ItemUpserted(TurnItem {
            id: self.id.clone(),
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
            ordinal: 0,
            created_at_ms: now_ms(),
            updated_at_ms: now_ms(),
            kind: TurnItemKind::AssistantMessage {
                text: self.text(),
                streaming,
            },
        })
    }

    /// The finished blocks, then the one being written, as paragraphs.
    fn text(&self) -> String {
        match (self.done.as_str(), self.live.text.as_str()) {
            (done, "") => done.to_string(),
            ("", live) => live.to_string(),
            (done, live) => format!("{done}\n\n{live}"),
        }
    }

    /// Text of the reply came, written at `now`: shown when the row is due.
    pub(crate) fn delta(
        &mut self,
        req: &TurnRequest,
        text: &str,
        now: Instant,
    ) -> Option<ProviderEvent> {
        self.live.push(text);
        let len = self.done.len() + self.live.text.len();
        self.live.due(len, now).then(|| self.show_live(req, now))
    }

    fn show_live(&mut self, req: &TurnRequest, now: Instant) -> ProviderEvent {
        self.live.mark_sent(now);
        self.update(req, true)
    }

    /// The text not shown yet, before a line that is not its next delta: it never waits for a
    /// delta that does not come.
    pub(crate) fn flush(&mut self, req: &TurnRequest, now: Instant) -> Option<ProviderEvent> {
        self.live.unsent.then(|| self.show_live(req, now))
    }

    /// A new API message starts (`message_start`). One that was not finished is dropped: it is
    /// tried again.
    pub(crate) fn message_start(
        &mut self,
        req: &TurnRequest,
        id: Option<&str>,
    ) -> Option<ProviderEvent> {
        self.drop_attempt();
        self.attempt = Some(Attempt {
            id: id.map(String::from),
            from: self.done.len(),
        });
        self.take_back(req)
    }

    /// The CLI's error text ends the message being written: its finished blocks stand.
    pub(crate) fn api_error(&mut self, req: &TurnRequest) -> Option<ProviderEvent> {
        self.drop_live();
        self.take_back(req)
    }

    /// The API message is finished (`message_stop`, or its tool results come): it stands.
    pub(crate) fn message_stands(&mut self) {
        self.attempt = None;
    }

    /// A whole message (one line for each of its blocks) takes the place of its deltas. A message
    /// of another id than the one being written replaces it, with its finished blocks: the CLI
    /// fell back to a request without a stream, which has no `message_start`.
    pub(crate) fn whole_message(&mut self, id: Option<&str>) {
        let other = self
            .attempt
            .as_ref()
            .and_then(|a| a.id.as_deref())
            .is_some_and(|a| id.is_some_and(|id| id != a));
        if other {
            self.drop_attempt();
        } else {
            self.drop_live();
        }
    }

    fn drop_live(&mut self) {
        self.stale |= self.live.shown();
        self.live.clear();
    }

    fn drop_attempt(&mut self) {
        self.drop_live();
        if let Some(a) = self.attempt.take()
            && a.from < self.done.len()
        {
            self.done.truncate(a.from);
            self.stale = true;
        }
    }

    /// A row that shows dropped text goes back to the text that stands: still being written, or
    /// empty and done when no text stands (there is no event that removes a row).
    fn take_back(&mut self, req: &TurnRequest) -> Option<ProviderEvent> {
        self.stale.then(|| self.update(req, !self.done.is_empty()))
    }

    /// A finished text block: its own paragraph, not glued to the previous one ("relance
    /// sûre.La commande", pilot 2026-12-15).
    pub(crate) fn text_block(&mut self, req: &TurnRequest, text: &str) -> Option<ProviderEvent> {
        if text.is_empty() {
            return None;
        }
        if !self.done.is_empty() {
            self.done.push_str("\n\n");
        }
        self.done.push_str(text);
        Some(self.update(req, true))
    }

    /// Before a reasoning row, and after the blocks of a whole message: a row in which nothing
    /// stands any more is closed, so the text to come gets its own row below what comes first.
    pub(crate) fn settle(&mut self, req: &TurnRequest) -> Option<ProviderEvent> {
        if self.done.is_empty() && self.live.text.is_empty() {
            self.close(req)
        } else {
            self.take_back(req)
        }
    }

    /// The segment is over (a tool call, a stop hook, the end of the process): its row stops
    /// streaming with all its text, and the text to come gets a new row.
    pub(crate) fn close(&mut self, req: &TurnRequest) -> Option<ProviderEvent> {
        let event =
            (self.open || self.stale || !self.text().is_empty()).then(|| self.update(req, false));
        if self.sent {
            let attempt = self.attempt.take().map(|a| Attempt { from: 0, ..a });
            *self = Self::new();
            self.attempt = attempt;
        }
        event
    }

    /// The turn's `result`. It repeats the last text: `only_text` is given when no text came.
    pub(crate) fn result(
        &mut self,
        req: &TurnRequest,
        only_text: Option<&str>,
    ) -> Option<ProviderEvent> {
        if let Some(t) = only_text.filter(|t| !t.is_empty()) {
            self.done = t.to_string();
        }
        if !self.done.is_empty() {
            self.live.clear();
        }
        self.close(req)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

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
        for other in ["ping", "message_delta", "content_block_stop"] {
            assert_eq!(
                stream_event(&ev(json!({ "type": other }))),
                Some(StreamEvent::Other)
            );
        }
        assert_eq!(stream_event(&json!({"type": "assistant"})), None);
    }

    #[test]
    fn the_error_line_of_every_cli_is_known() {
        assert!(is_api_error(
            &json!({"type": "assistant", "is_api_error_message": true})
        ));
        let old = |error: Value, model: &str| json!({"type": "assistant", "error": error, "message": {"model": model}});
        assert!(is_api_error(&old(json!("unknown"), "<synthetic>")));
        assert!(!is_api_error(&old(Value::Null, "<synthetic>")));
        assert!(!is_api_error(&old(json!("unknown"), "claude-haiku-5-5")));
    }

    fn request() -> TurnRequest {
        TurnRequest {
            thread_id: "t".into(),
            run_id: "r".into(),
            cwd: Default::default(),
            text: String::new(),
            model_id: None,
            provider_session_id: None,
            runtime_mode: fondation_protocol::RuntimeMode::Auto,
            interaction_mode: fondation_protocol::InteractionMode::Default,
            mcp_endpoint_url: None,
            session_mcp: Default::default(),
            handoff_context: None,
            model_options: None,
            env: Vec::new(),
            lost_session_replay: None,
            memory_context: None,
        }
    }

    /// `(text, streaming)` of an update.
    fn sent(e: Option<ProviderEvent>) -> Option<(String, bool)> {
        match e?.item_kind() {
            TurnItemKind::AssistantMessage { text, streaming } => Some((text, streaming)),
            k => panic!("{k:?}"),
        }
    }

    trait ItemKind {
        fn item_kind(self) -> TurnItemKind;
    }

    impl ItemKind for ProviderEvent {
        fn item_kind(self) -> TurnItemKind {
            match self {
                ProviderEvent::ItemUpserted(it) => it.kind,
                e => panic!("{e:?}"),
            }
        }
    }

    #[test]
    fn a_row_is_updated_once_per_interval() {
        let (req, t0) = (request(), Instant::now());
        let at = |ms| t0 + Duration::from_millis(ms);
        let on = |t: &str| Some((t.to_string(), true));
        let mut row = ReplyRow::new();
        assert_eq!(sent(row.delta(&req, "", at(0))), None);
        assert_eq!(sent(row.delta(&req, "un", at(0))), on("un"));
        assert_eq!(sent(row.delta(&req, " deux", at(149))), None);
        assert_eq!(
            sent(row.delta(&req, " trois", at(150))),
            on("un deux trois")
        );
        // What waits goes out before another line, once.
        assert_eq!(sent(row.delta(&req, " fin", at(160))), None);
        assert_eq!(sent(row.flush(&req, at(161))), on("un deux trois fin"));
        assert_eq!(sent(row.flush(&req, at(162))), None);
        assert_eq!(
            sent(row.close(&req)),
            Some(("un deux trois fin".into(), false))
        );
        assert_eq!(sent(row.close(&req)), None, "closed once");
    }

    #[test]
    fn a_burst_of_deltas_gives_one_update() {
        let (req, t0) = (request(), Instant::now());
        let mut row = ReplyRow::new();
        let updates = (0..50)
            .filter(|ms| {
                row.delta(&req, "x", t0 + Duration::from_millis(*ms))
                    .is_some()
            })
            .count();
        assert_eq!(updates, 1);
        row.whole_message(None);
        assert_eq!(
            sent(row.text_block(&req, &"x".repeat(50))),
            Some(("x".repeat(50), true))
        );
    }

    /// A 600 KB reply written over 3 s. Each update carries the whole row and an update of L bytes
    /// comes at least L / 200 KB/s after the one before: together they carry at most 600 KB, plus
    /// the ones below 30 KB (150 ms apart: at most one of them, since the text passes 30 KB in
    /// 150 ms). A fixed 150 ms interval would carry about 6 MB.
    #[test]
    fn a_long_reply_writes_a_bounded_total() {
        let (req, t0) = (request(), Instant::now());
        let mut row = ReplyRow::new();
        let chunk = "y".repeat(100);
        let total: usize = (0..6000u64)
            .filter_map(|i| sent(row.delta(&req, &chunk, t0 + Duration::from_micros(i * 500))))
            .map(|(t, _)| t.len())
            .sum();
        assert!(total <= 630_000, "{total} bytes");
        assert_eq!(sent(row.close(&req)).unwrap().0.len(), 600_000);
    }

    /// A finished block of a message that stands is kept by the next message.
    #[test]
    fn only_an_unfinished_message_is_dropped() {
        let req = request();
        let mut row = ReplyRow::new();
        assert_eq!(sent(row.message_start(&req, Some("m1"))), None);
        row.whole_message(Some("m1"));
        row.text_block(&req, "A");
        row.message_stands();
        assert_eq!(sent(row.message_start(&req, Some("m2"))), None);
        row.whole_message(Some("m2"));
        assert_eq!(
            sent(row.text_block(&req, "B")),
            Some(("A\n\nB".into(), true))
        );
        // m2 was not finished: m3 drops its block, and A stands.
        assert_eq!(
            sent(row.message_start(&req, Some("m3"))),
            Some(("A".into(), true))
        );
    }
}
