//! The daemon's stream events that have no typed form: handed to the app as JSON, only for the
//! names it asked for, so a busy stream never crosses the FFI for nothing.
//!
//! The name of an `event_delta` is the `type` of its event (`settings_updated`, `bot.updated`,
//! `extension.notice`...); any other frame goes by its frame name (`terminal_grid_diff`,
//! `command_output_chunk`, `terminal_snapshot_data`...). A name this build has never heard of
//! passes like the others.
//!
//! Order and loss. Events come in the order the daemon sent them. The daemon keeps no backlog for
//! a client: what happened while no connection was up is not sent later, on any platform. It
//! sends a whole `shell` frame when a stream opens and when it had to skip events, and the Apple
//! apps then read again what they show. `ClientEvent::StreamResynced` is that moment: events
//! before it may be missing, every event after it is newer than it. So an app that subscribes
//! to a name fetches the matching list at each `StreamResynced`, then applies the events.

use std::collections::HashSet;

use serde_json::Value;

use crate::client::{ClientEvent, FondationClient, lock};

/// Names the client handles itself, at the rate of a streaming reply. `*` leaves them out; an
/// app that asks for one by its name gets it.
const TYPED: [&str; 3] = ["turn_item_upserted", "stream_append", "thread_truncated"];
/// Frames that are the connection's own business: never handed out.
const INTERNAL: [&str; 3] = ["shell", "ping", "pong"];

#[derive(Default)]
pub(crate) struct EventFilter {
    all: bool,
    names: HashSet<String>,
    /// `bot.*` is kept as `bot.`.
    prefixes: Vec<String>,
}

impl EventFilter {
    fn new(names: Vec<String>) -> Self {
        let mut f = Self::default();
        for n in names {
            match n.strip_suffix('*') {
                Some("") => f.all = true,
                Some(prefix) => f.prefixes.push(prefix.to_string()),
                None => {
                    f.names.insert(n);
                }
            }
        }
        f
    }

    fn wants(&self, name: &str) -> bool {
        !INTERNAL.contains(&name)
            && (self.names.contains(name)
                || self.prefixes.iter().any(|p| name.starts_with(p))
                || (self.all && !TYPED.contains(&name)))
    }
}

/// Name and content of a frame.
fn named(frame: &Value) -> Option<(&str, &Value)> {
    let payload = &frame["payload"];
    match payload["frame"].as_str()? {
        "event_delta" => Some((payload["event"]["type"].as_str()?, &payload["event"])),
        name => Some((name, payload)),
    }
}

/// The thread an event is about: its `thread_id`, or its `id` when it is a thread.
fn thread_of(name: &str, content: &Value) -> Option<String> {
    content["thread_id"]
        .as_str()
        .or_else(|| {
            (name == "thread_upserted")
                .then(|| content["id"].as_str())
                .flatten()
        })
        .map(str::to_string)
}

#[uniffi::export]
impl FondationClient {
    /// Chooses the stream events that come as `ClientEvent::StreamEvent`. Replaces the earlier
    /// choice, holds across reconnections and attaches; an empty list (the start value) wants
    /// none. A name is exact (`settings_updated`), a prefix (`bot.*`), or `*` for all but
    /// `turn_item_upserted`, `stream_append` and `thread_truncated`, which the timeline applies.
    pub fn subscribe_events(&self, names: Vec<String>) {
        *lock(&self.event_filter) = EventFilter::new(names);
    }
}

impl FondationClient {
    /// Stream task side: hands `frame` to the app if it asked for it.
    pub(crate) fn on_frame(&self, frame: &Value, epoch: u64) {
        let Some((name, content)) = named(frame) else {
            return;
        };
        if !lock(&self.event_filter).wants(name) {
            return;
        }
        self.emit_live(
            ClientEvent::StreamEvent {
                name: name.to_string(),
                thread_id: thread_of(name, content),
                payload_json: content.to_string(),
            },
            epoch,
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn filter(names: &[&str]) -> EventFilter {
        EventFilter::new(names.iter().map(|n| n.to_string()).collect())
    }

    #[test]
    fn names_prefixes_and_star() {
        assert!(!filter(&[]).wants("bot.updated"));
        let f = filter(&["settings_updated", "bot.*"]);
        assert!(f.wants("settings_updated") && f.wants("bot.journal"));
        assert!(!f.wants("bots.stopped") && !f.wants("thread_upserted"));
        let all = filter(&["*"]);
        assert!(all.wants("from_the_future") && all.wants("terminal_grid_diff"));
        assert!(!all.wants("stream_append") && !all.wants("shell"));
        assert!(filter(&["stream_append"]).wants("stream_append"));
        assert!(!filter(&["shell"]).wants("shell"));
    }

    #[test]
    fn a_frame_gives_its_name_thread_and_content() {
        let delta = json!({"payload": {"frame": "event_delta", "seq": 1,
            "event": {"type": "thread_upserted", "id": "t1"}}});
        let (name, content) = named(&delta).unwrap();
        assert_eq!(
            (name, content["id"].as_str()),
            ("thread_upserted", Some("t1"))
        );
        assert_eq!(thread_of(name, content).as_deref(), Some("t1"));
        let diff = json!({"payload": {"frame": "terminal_grid_diff", "terminal_id": "x"}});
        let (name, content) = named(&diff).unwrap();
        assert_eq!(
            (name, thread_of(name, content)),
            ("terminal_grid_diff", None)
        );
        assert!(named(&json!({"payload": {}})).is_none());
    }
}
