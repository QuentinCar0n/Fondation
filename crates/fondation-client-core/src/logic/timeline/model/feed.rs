//! A [`TimelineModel`] that follows the store of the client: only the items with another version, or
//! more text, are read again.

use std::collections::HashMap;
use std::sync::Arc;

use super::super::item::{Item, Thread, next_revision};
use super::super::page::Window;
use super::{Dirty, State, TimelineModel};

/// An item of the store. Its JSON is asked only when it is new here.
pub(crate) struct FeedItem<'a> {
    pub id: &'a str,
    pub version: u64,
    /// With the text streamed since the snapshot.
    pub text: &'a str,
    pub updated_at_ms: i64,
}

/// An open thread of the store.
pub(crate) struct FeedThread<'a> {
    pub id: &'a str,
    /// The `ThreadSummary`; none before the first page of the daemon.
    pub summary_json: Option<&'a str>,
    pub items: Vec<FeedItem<'a>>,
    pub has_earlier: bool,
    pub total_items: u64,
}

/// What the store gave last.
#[derive(Default)]
pub(super) struct Fed {
    summary: Option<String>,
    items: HashMap<String, Seen>,
    round: u64,
}

struct Seen {
    version: u64,
    text_len: usize,
    round: u64,
}

impl TimelineModel {
    /// `json` gives the JSON of an item. An item that cannot be read is left out.
    pub(crate) fn follow(&self, thread: &FeedThread, json: impl Fn(&str) -> Option<String>) {
        self.with(|s| s.follow(thread, json));
    }
}

impl State {
    fn follow(&mut self, thread: &FeedThread, json: impl Fn(&str) -> Option<String>) {
        if self.thread.id != thread.id {
            self.window = Window::default();
            self.setup = None;
            self.fed = Fed::default();
            self.thread = Thread {
                id: thread.id.into(),
                ..Thread::default()
            };
            self.touch_all();
        }
        if thread.summary_json != self.fed.summary.as_deref()
            && let Some(summary) = thread.summary_json
        {
            self.fed.summary = Some(summary.into());
            if let Ok(t) = serde_json::from_str(summary) {
                self.put_thread(t);
            }
        }
        self.fed.round += 1;
        let round = self.fed.round;
        for i in &thread.items {
            let seen = self.fed.items.get_mut(i.id);
            let held = match seen {
                Some(seen) if seen.version == i.version => {
                    let had = std::mem::replace(&mut seen.text_len, i.text.len());
                    seen.round = round;
                    if had == i.text.len() {
                        continue;
                    }
                    Some(had)
                }
                _ => None,
            };
            if let Some(had) = held
                && let Some(more) = i.text.get(had..)
                && self.append(i.id, had as u64, more, i.updated_at_ms)
            {
                continue;
            }
            self.fed.items.insert(
                i.id.into(),
                Seen {
                    version: i.version,
                    text_len: i.text.len(),
                    round,
                },
            );
            let Some(item) = json(i.id).and_then(|raw| Item::read(&raw).ok()) else {
                continue;
            };
            self.put(item);
        }
        if self.fed.items.len() > thread.items.len() {
            let fed = &mut self.fed.items;
            fed.retain(|_, seen| seen.round == round);
            self.window.items.retain(|i| fed.contains_key(&i.id));
            self.dirty = Dirty::All;
        }
        self.window.has_earlier = thread.has_earlier;
        self.window.total_items = thread.total_items;
    }

    /// The store decides which version is right: the item takes the place of the one here.
    fn put(&mut self, mut item: Item) {
        item.revision = next_revision();
        let items = &mut self.window.items;
        match items.binary_search_by_key(&(item.ordinal, item.id.as_str()), |i| {
            (i.ordinal, i.id.as_str())
        }) {
            Ok(at) => items[at] = Arc::new(item),
            Err(at) => {
                // The same item with another ordinal leaves its old place.
                let old = items.iter().rposition(|i| i.id == item.id);
                items.insert(at, Arc::new(item));
                if let Some(old) = old {
                    items.remove(if old >= at { old + 1 } else { old });
                }
            }
        }
        self.dirty = Dirty::All;
    }
}
