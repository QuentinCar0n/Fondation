//! The open threads of the client, given to the [`TimelineModel`] that draws them.

use std::sync::Arc;

use crate::client::{FondationClient, lock};
use crate::logic::timeline::{FeedThread, TimelineModel};

/// What `feed_timeline` found.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct TimelineFeed {
    /// False: the thread is closed, or never opened. The model keeps what it had.
    pub open: bool,
    /// The items come from the offline cache, the daemon did not confirm them yet: show them, do
    /// not act on them.
    pub cached: bool,
}

#[uniffi::export]
impl FondationClient {
    /// Brings `model` up to date with an open thread; `TimelineModel.update` then gives the rows
    /// that changed. Call it after `open_thread` and at each `TimelineDelta` (25 times a second is
    /// enough), off the UI thread. Only what changed since the last call is read again.
    pub fn feed_timeline(&self, thread_id: String, model: Arc<TimelineModel>) -> TimelineFeed {
        let timelines = lock(&self.timelines);
        let Some(t) = timelines.threads.get(&thread_id) else {
            return TimelineFeed {
                open: false,
                cached: false,
            };
        };
        // Close to the order of the timeline: each new item goes at the end. The ordinal is kept
        // beside the item: this runs at each delta, under the lock of the stream.
        let numbered = t.items.iter().map(|(id, e)| (e.ordinal, e.feed(id)));
        let mut items: Vec<_> = numbered.collect();
        items.sort_unstable_by_key(|(ordinal, _)| *ordinal);
        let items = items.into_iter().map(|(_, i)| i).collect();
        let thread = FeedThread {
            id: &thread_id,
            summary_json: t.summary_json.as_deref(),
            items,
            has_earlier: t.has_earlier,
            total_items: t.total_items,
        };
        model.follow(&thread, |id| timelines.model_json(&thread_id, id));
        TimelineFeed {
            open: true,
            cached: t.items.values().any(crate::timeline::Entry::is_cached),
        }
    }
}
