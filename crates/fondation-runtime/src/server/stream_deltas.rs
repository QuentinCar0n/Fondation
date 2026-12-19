//! Streaming replies as appended text on the event socket (design/perf/chat-perf-2026-12-15.md).
//!
//! A streaming assistant reply is committed as a whole `TurnItemUpserted` about 20 times a second,
//! each carrying the whole text so far. A client that opts in (`?stream_deltas=1` on `/ws` or
//! `/ws-json`) gets `StreamAppend` frames instead: only the bytes added since the snapshot this
//! connection sent last. The first snapshot of an item, every `FULL_EVERY`-th one, any snapshot that
//! does not extend the previous text (a provider that rewrote it), the final text and every other
//! event still go out whole. A client that misses an append asks for `StreamResync` and gets the next
//! snapshot whole.
//!
//! Older apps do not send the query parameter and keep receiving whole items; older daemons ignore it
//! and never send `StreamAppend`, so both sides stay compatible.

use std::collections::HashMap;

use fondation_protocol::{DomainEvent, FramePayload, TurnItemKind};

/// Query parameter of `/ws` and `/ws-json` that asks for `StreamAppend` frames.
pub const QUERY_PARAM: &str = "stream_deltas";

/// A whole snapshot after this many appends, so a client that drifted resyncs by itself
/// (about every 3 s at the default 50 ms coalescing).
pub const FULL_EVERY: u64 = 64;

/// Streaming items tracked per connection (oldest dropped past this; its next snapshot goes whole).
const MAX_ITEMS: usize = 32;

/// Whether the query string of the upgrade request asks for appends.
pub fn wants_deltas(query: &HashMap<String, String>) -> bool {
    matches!(
        query.get(QUERY_PARAM).map(String::as_str),
        Some("1") | Some("true")
    )
}

struct Sent {
    /// Text this connection holds for the item, as sent last.
    text: String,
    /// Appends since the last whole snapshot.
    version: u64,
    /// Order of last use, for eviction.
    touched: u64,
}

/// Per connection: the text of each streaming reply as last sent.
#[derive(Default)]
pub struct StreamDeltas {
    items: HashMap<String, Sent>,
    clock: u64,
}

impl StreamDeltas {
    /// The frame to send for event `seq`: a `StreamAppend` when the event extends a streaming reply
    /// this connection already holds, else the whole `EventDelta`.
    pub fn frame(&mut self, seq: u64, event: DomainEvent) -> FramePayload {
        let DomainEvent::TurnItemUpserted(item) = &event else {
            return FramePayload::EventDelta { seq, event };
        };
        let TurnItemKind::AssistantMessage { text, streaming } = &item.kind else {
            self.items.remove(&item.id);
            return FramePayload::EventDelta { seq, event };
        };
        if !*streaming {
            // Final text: always whole, and the item is done.
            self.items.remove(&item.id);
            return FramePayload::EventDelta { seq, event };
        }
        self.clock += 1;
        let clock = self.clock;
        if let Some(sent) = self.items.get_mut(&item.id)
            && sent.version < FULL_EVERY
            && text.len() >= sent.text.len()
            && text.as_bytes().starts_with(sent.text.as_bytes())
        {
            let offset = sent.text.len();
            // `offset` is a char boundary: the old text is a whole string and a prefix of the new one.
            let appended = text[offset..].to_string();
            sent.text.push_str(&appended);
            sent.version += 1;
            sent.touched = clock;
            return FramePayload::StreamAppend {
                seq,
                thread_id: item.thread_id.clone(),
                item_id: item.id.clone(),
                run_id: item.run_id.clone(),
                ordinal: item.ordinal,
                updated_at_ms: item.updated_at_ms,
                offset: offset as u64,
                len: text.len() as u64,
                text: appended,
                version: sent.version,
            };
        }
        self.items.insert(
            item.id.clone(),
            Sent {
                text: text.clone(),
                version: 0,
                touched: clock,
            },
        );
        if self.items.len() > MAX_ITEMS
            && let Some(oldest) = self
                .items
                .iter()
                .min_by_key(|(_, s)| s.touched)
                .map(|(id, _)| id.clone())
        {
            self.items.remove(&oldest);
        }
        FramePayload::EventDelta { seq, event }
    }

    /// The client lost track of `item_id`: its next snapshot goes whole.
    pub fn resync(&mut self, item_id: &str) {
        self.items.remove(item_id);
    }

    /// Events were skipped (lagging subscriber): every next snapshot goes whole.
    pub fn reset(&mut self) {
        self.items.clear();
    }

    #[cfg(test)]
    fn tracked(&self) -> usize {
        self.items.len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_protocol::{TurnItem, WireFrame};

    fn reply(id: &str, text: &str, streaming: bool, at: i64) -> DomainEvent {
        DomainEvent::TurnItemUpserted(TurnItem {
            id: id.into(),
            thread_id: "t1".into(),
            run_id: "r1".into(),
            ordinal: 7,
            created_at_ms: 1,
            updated_at_ms: at,
            kind: TurnItemKind::AssistantMessage {
                text: text.into(),
                streaming,
            },
        })
    }

    /// What a client holding whole items and appends rebuilds, as the apps do.
    #[derive(Default)]
    struct Client {
        text: HashMap<String, String>,
        version: HashMap<String, u64>,
        gaps: Vec<String>,
    }

    impl Client {
        fn apply(&mut self, frame: &FramePayload) {
            match frame {
                FramePayload::EventDelta {
                    event: DomainEvent::TurnItemUpserted(item),
                    ..
                } => {
                    if let TurnItemKind::AssistantMessage { text, .. } = &item.kind {
                        self.text.insert(item.id.clone(), text.clone());
                        self.version.insert(item.id.clone(), 0);
                    }
                }
                FramePayload::StreamAppend {
                    item_id,
                    offset,
                    text,
                    len,
                    version,
                    ..
                } => {
                    let mine = self.text.get(item_id).cloned().unwrap_or_default();
                    let expected = self.version.get(item_id).map(|v| v + 1);
                    if mine.len() as u64 != *offset || expected != Some(*version) {
                        self.gaps.push(item_id.clone());
                        return;
                    }
                    let next = mine + text;
                    assert_eq!(next.len() as u64, *len);
                    self.text.insert(item_id.clone(), next);
                    self.version.insert(item_id.clone(), *version);
                }
                _ => {}
            }
        }
    }

    #[test]
    fn appends_rebuild_the_same_text_as_whole_snapshots() {
        let full =
            "Héllo **wörld** 🚀\n\n```rust\nfn main() {}\n```\n| a | b |\n|---|---|\n| 1 | 2 |\n";
        let mut d = StreamDeltas::default();
        let mut c = Client::default();
        let mut appends = 0;
        let cuts: Vec<usize> = (1..=full.len())
            .filter(|i| full.is_char_boundary(*i))
            .step_by(3)
            .chain([full.len()])
            .collect();
        for (n, cut) in cuts.iter().enumerate() {
            let f = d.frame(n as u64 + 1, reply("a1", &full[..*cut], true, n as i64));
            if matches!(f, FramePayload::StreamAppend { .. }) {
                appends += 1;
            }
            c.apply(&f);
            assert_eq!(c.text["a1"], full[..*cut]);
        }
        assert!(c.gaps.is_empty());
        assert!(appends > cuts.len() / 2, "most frames are appends");
        // The final text goes whole and the item is forgotten.
        let f = d.frame(999, reply("a1", full, false, 999));
        assert!(matches!(f, FramePayload::EventDelta { .. }));
        assert_eq!(d.tracked(), 0);
    }

    #[test]
    fn first_snapshot_rewrites_and_periodic_snapshots_go_whole() {
        let mut d = StreamDeltas::default();
        assert!(matches!(
            d.frame(1, reply("a", "abc", true, 1)),
            FramePayload::EventDelta { .. }
        ));
        let f = d.frame(2, reply("a", "abcdef", true, 2));
        let FramePayload::StreamAppend {
            offset,
            text,
            len,
            version,
            ..
        } = f
        else {
            panic!("append expected")
        };
        assert_eq!((offset, text.as_str(), len, version), (3, "def", 6, 1));
        // A provider that rewrote the text: whole again, versions restart.
        assert!(matches!(
            d.frame(3, reply("a", "xyz", true, 3)),
            FramePayload::EventDelta { .. }
        ));
        let mut text = String::from("xyz");
        let mut whole = 0;
        for i in 0..(FULL_EVERY * 2 + 2) {
            text.push('.');
            if matches!(
                d.frame(10 + i, reply("a", &text, true, 10 + i as i64)),
                FramePayload::EventDelta { .. }
            ) {
                whole += 1;
            }
        }
        assert_eq!(whole, 2, "one whole snapshot every {FULL_EVERY} appends");
    }

    #[test]
    fn resync_and_lag_send_the_next_snapshot_whole() {
        let mut d = StreamDeltas::default();
        d.frame(1, reply("a", "ab", true, 1));
        d.frame(2, reply("b", "cd", true, 1));
        d.resync("a");
        assert!(matches!(
            d.frame(3, reply("a", "abc", true, 2)),
            FramePayload::EventDelta { .. }
        ));
        assert!(matches!(
            d.frame(4, reply("b", "cde", true, 2)),
            FramePayload::StreamAppend { .. }
        ));
        d.reset();
        assert!(matches!(
            d.frame(5, reply("b", "cdef", true, 3)),
            FramePayload::EventDelta { .. }
        ));
    }

    #[test]
    fn a_client_that_missed_an_append_sees_a_gap() {
        let mut d = StreamDeltas::default();
        let mut c = Client::default();
        c.apply(&d.frame(1, reply("a", "one", true, 1)));
        let _lost = d.frame(2, reply("a", "one two", true, 2));
        c.apply(&d.frame(3, reply("a", "one two three", true, 3)));
        assert_eq!(c.gaps, vec!["a".to_string()]);
        // The client asks, the next snapshot is whole and it is in sync again.
        d.resync("a");
        c.apply(&d.frame(4, reply("a", "one two three four", true, 4)));
        c.apply(&d.frame(5, reply("a", "one two three four five", true, 5)));
        assert_eq!(c.text["a"], "one two three four five");
        assert_eq!(c.gaps.len(), 1);
    }

    #[test]
    fn other_events_pass_whole_and_items_stay_bounded() {
        let mut d = StreamDeltas::default();
        let ev = DomainEvent::ThreadDeleted {
            thread_id: "t".into(),
        };
        assert_eq!(
            d.frame(1, ev.clone()),
            FramePayload::EventDelta { seq: 1, event: ev }
        );
        for i in 0..(MAX_ITEMS + 10) {
            d.frame(i as u64, reply(&format!("i{i}"), "x", true, 1));
        }
        assert_eq!(d.tracked(), MAX_ITEMS);
    }

    #[test]
    fn opt_in_query_and_wire_shape() {
        let mut q = HashMap::new();
        assert!(!wants_deltas(&q));
        q.insert(QUERY_PARAM.to_string(), "1".to_string());
        assert!(wants_deltas(&q));
        let mut d = StreamDeltas::default();
        d.frame(1, reply("a", "ab", true, 1));
        let frame = WireFrame {
            protocol_version: fondation_protocol::PROTOCOL_VERSION,
            request_id: None,
            payload: d.frame(2, reply("a", "abc", true, 2)),
        };
        let v = serde_json::to_value(&frame).unwrap();
        assert_eq!(v["payload"]["frame"], "stream_append");
        assert_eq!(v["payload"]["item_id"], "a");
        assert_eq!(v["payload"]["offset"], 2);
        assert_eq!(v["payload"]["text"], "c");
        assert_eq!(v["payload"]["len"], 3);
        assert_eq!(v["payload"]["version"], 1);
        assert_eq!(
            WireFrame::decode(&frame.encode().unwrap()).unwrap(),
            frame,
            "binary socket too"
        );
        let resync: WireFrame = serde_json::from_str(
            r#"{"protocol_version":2,"request_id":null,"payload":{"frame":"stream_resync","item_id":"a"}}"#,
        )
        .unwrap();
        assert_eq!(
            resync.payload,
            FramePayload::StreamResync {
                item_id: "a".into()
            }
        );
    }
}
