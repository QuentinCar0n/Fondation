//! Several threads open at the same time, and the windows of a long one.
//!
//! `open_thread` loads the newest page. Older items come in windows: `load_earlier` (the button at
//! the top), `load_around` (a jump to a message far back) and `load_gap` (the dotted line where a
//! jump left a hole). Every window is merged by ordinal; an item already held stays when it is
//! newer; the newest page read again keeps the older windows. Rules of `FondationAPI+TimelineGaps`
//! and `mergingEarlier` in the Apple apps.

use std::collections::HashSet;

use fondation_protocol::ThreadSummary;
use serde_json::Value;

use crate::client::{ClientEvent, FondationClient, lock};
use crate::error::ClientError;
use crate::ffi_types::{ThreadView, TimelineItemView};
use crate::timeline::{Page, Thread, Timelines, Update, page_path, summary_json};

/// Items of an earlier window (`load_earlier`).
const EARLIER: u64 = 80;
/// Most items one `load_gap` brings.
const GAP: u64 = 200;
/// Items of a window around a message.
const AROUND: u64 = 20;

/// What is known of an open thread beside its items.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThreadPageView {
    /// The thread itself, also when it is settled or archived and so not in the shell. `None`
    /// until the daemon's first page (the items may already show from the offline cache).
    pub thread: Option<ThreadView>,
    /// Older items exist: offer `load_earlier`.
    pub has_earlier: bool,
    /// Items of the whole thread, loaded or not.
    pub total_items: u64,
    /// Items with a hole just before them: draw the dotted line there, with `load_gap`.
    pub gaps: Vec<ThreadGap>,
    /// Shown from the offline cache, not yet confirmed by the daemon.
    pub cached: bool,
    /// Messages sent into the running turn that the agent has not read yet ("waiting to be
    /// read").
    pub unread_steer_ids: Vec<String>,
    /// Ordinals of the checkpoints whose files can be restored.
    pub checkpoint_ordinals: Vec<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThreadGap {
    /// The first item after the hole.
    pub item_id: String,
    /// How many items are missing.
    pub missing: u64,
}

/// Where a window was asked.
#[derive(Clone, Copy)]
pub(crate) enum Window {
    /// The newest items.
    Newest,
    /// The items just before this ordinal.
    Before(u64),
}

impl Thread {
    fn neighbours(&self, min: u64, max: u64) -> (Option<u64>, Option<(u64, String)>) {
        let before = self
            .items
            .values()
            .map(|e| e.ordinal)
            .filter(|o| *o < min)
            .max();
        let after = self
            .items
            .iter()
            .filter(|(_, e)| e.ordinal > max)
            .min_by_key(|(_, e)| e.ordinal)
            .map(|(id, e)| (e.ordinal, id.clone()));
        (before, after)
    }

    /// Notes the holes around a window just merged. `first`: its first item. A window lists
    /// every item between its first one and where it was asked, so only what lies outside of
    /// that range is unknown.
    pub(crate) fn note_window(
        &mut self,
        first: (u64, &str),
        last: u64,
        window: Window,
        has_earlier: bool,
    ) {
        let (before, after) = self.neighbours(first.0, last);
        match before {
            Some(b) if has_earlier && b + 1 < first.0 => {
                self.gaps.insert(first.1.to_string());
            }
            Some(_) => {
                self.gaps.remove(first.1);
            }
            // The earliest window says whether there is more before it.
            None => self.has_earlier = has_earlier,
        }
        if let (Window::Before(end), Some((ordinal, id))) = (window, after) {
            if ordinal > end.max(last + 1) {
                self.gaps.insert(id);
            } else {
                self.gaps.remove(&id);
            }
        }
        let items = &self.items;
        self.gaps.retain(|id| items.contains_key(id));
    }

    fn first_ordinal(&self) -> Option<u64> {
        self.items.values().map(|e| e.ordinal).min()
    }

    /// The hole before `item_id`: the ordinals on both sides.
    fn hole(&self, item_id: &str) -> Option<(u64, u64)> {
        let before = self.items.get(item_id)?.ordinal;
        let after = self
            .items
            .values()
            .map(|e| e.ordinal)
            .filter(|o| *o < before)
            .max()
            .unwrap_or(0);
        (after + 1 < before).then_some((after, before))
    }

    fn page_view(&self) -> ThreadPageView {
        let running = self.summary.as_ref().is_some_and(|t| {
            matches!(
                t.status.as_str(),
                "running" | "starting" | "compacting" | "awaiting_checkpoint"
            )
        });
        let mut steers: Vec<(u64, &String)> = Vec::new();
        let mut checkpoints = Vec::new();
        let mut last_agent = 0;
        for (id, e) in &self.items {
            let details = &e.details;
            if e.item_type != "user_message" {
                last_agent = last_agent.max(e.ordinal);
            } else if details.is_steer == Some(true) {
                steers.push((e.ordinal, id));
            }
            if e.item_type == "checkpoint" && details.git_ref.as_deref() != Some("none") {
                checkpoints.push(e.ordinal);
            }
        }
        steers.retain(|(o, _)| running && *o > last_agent);
        steers.sort();
        checkpoints.sort_unstable();
        let mut gaps: Vec<(u64, ThreadGap)> = self
            .gaps
            .iter()
            .filter_map(|id| {
                let (after, before) = self.hole(id)?;
                Some((
                    before,
                    ThreadGap {
                        item_id: id.clone(),
                        missing: before - after - 1,
                    },
                ))
            })
            .collect();
        gaps.sort_by_key(|(o, _)| *o);
        ThreadPageView {
            thread: self.summary.clone(),
            has_earlier: self.has_earlier,
            total_items: self.total_items,
            gaps: gaps.into_iter().map(|(_, g)| g).collect(),
            cached: self.summary.is_none() && !self.items.is_empty(),
            unread_steer_ids: steers.into_iter().map(|(_, id)| id.clone()).collect(),
            checkpoint_ordinals: checkpoints,
        }
    }
}

impl Timelines {
    /// A window of older items. Returns what changed, or `None` when the thread was closed or
    /// truncated since `mark` was read: the page may list what is gone.
    fn merge_window(
        &mut self,
        thread_id: &str,
        page: &Page,
        window: Window,
        mark: Option<u64>,
    ) -> Option<Update> {
        if self.truncation_mark(thread_id) != mark || mark.is_none() {
            return None;
        }
        Some(self.merge_items(thread_id, &page.items, page.has_earlier, false, window))
    }

    fn page_info(&self, thread_id: &str) -> Option<ThreadPageView> {
        self.threads.get(thread_id).map(Thread::page_view)
    }

    /// Keeps the summary of an open thread current. Returns whether it changed.
    fn set_summary(&mut self, thread: &ThreadSummary) -> bool {
        let Some(t) = self.threads.get_mut(&thread.id) else {
            return false;
        };
        let next = Some(ThreadView::from(thread));
        let changed = t.summary != next;
        t.summary = next;
        t.summary_live = true;
        let json = summary_json(thread);
        // The model reads fields the view does not have.
        let changed = changed || t.summary_json != json;
        t.summary_json = json;
        changed
    }
}

/// One window on its way: a second request for it is dropped.
struct Loading<'a> {
    client: &'a FondationClient,
    key: String,
}

impl<'a> Loading<'a> {
    fn begin(client: &'a FondationClient, thread_id: &str, before: u64) -> Option<Self> {
        let key = format!("{thread_id}:{before}");
        // Built only when the window is ours: dropping one frees its key.
        let new = lock(&client.windows).insert(key.clone());
        new.then(|| Self { client, key })
    }
}

impl Drop for Loading<'_> {
    fn drop(&mut self) {
        lock(&self.client.windows).remove(&self.key);
    }
}

pub(crate) type Windows = HashSet<String>;

#[uniffi::export]
impl FondationClient {
    /// Loads the 80 items before the oldest one held, and returns whether older ones remain. The
    /// thread must be open (`ThreadClosed`). Does nothing when there is nothing older, or when the
    /// same window is already on its way. `TimelineDelta` comes with the items.
    pub async fn load_earlier(&self, thread_id: String) -> Result<bool, ClientError> {
        let (first, more) = {
            let timelines = lock(&self.timelines);
            let t = timelines
                .threads
                .get(&thread_id)
                .ok_or(ClientError::ThreadClosed)?;
            (t.first_ordinal(), t.has_earlier)
        };
        if let Some(first) = first.filter(|_| more) {
            self.load_window(&thread_id, first, EARLIER).await?;
        }
        Ok(self.thread_page(thread_id).is_some_and(|p| p.has_earlier))
    }

    /// Loads the items around `ordinal` (a search hit, a link to an old message). What lies
    /// between them and the items already held is a gap of `thread_page`.
    pub async fn load_around(&self, thread_id: String, ordinal: u64) -> Result<(), ClientError> {
        if !lock(&self.timelines).is_open(&thread_id) {
            return Err(ClientError::ThreadClosed);
        }
        self.load_window(&thread_id, ordinal + AROUND / 2 + 1, AROUND)
            .await
    }

    /// Fills the hole before `item_id` (one of `ThreadPageView::gaps`), at most 200 items at a
    /// time, the newest first: what is still missing is a new gap.
    pub async fn load_gap(&self, thread_id: String, item_id: String) -> Result<(), ClientError> {
        let hole = lock(&self.timelines)
            .threads
            .get(&thread_id)
            .ok_or(ClientError::ThreadClosed)?
            .hole(&item_id);
        match hole {
            Some((after, before)) => {
                self.load_window(&thread_id, before, (before - after - 1).min(GAP))
                    .await
            }
            None => Ok(()),
        }
    }

    /// Stops keeping a thread: its items are freed and its events ignored. The offline page stays.
    /// Threads are independent: any number up to 32 can be open, each with its own window. When
    /// two windows show the same thread, close it with the last one.
    pub fn close_thread(&self, thread_id: String) {
        lock(&self.timelines).remove_thread(&thread_id);
    }

    /// The threads kept now, in no order.
    pub fn open_threads(&self) -> Vec<String> {
        lock(&self.timelines).open_ids()
    }

    /// What is known of an open thread beside its items; `None` when it is not open. Changes come
    /// with `TimelineDelta`.
    pub fn thread_page(&self, thread_id: String) -> Option<ThreadPageView> {
        let mut page = lock(&self.timelines).page_info(&thread_id)?;
        if let Some(t) = page.thread.as_mut() {
            self.visits
                .apply(&self.visit_env(), std::iter::once(&mut *t));
        }
        Some(page)
    }

    /// One item of an open thread.
    pub fn timeline_item(&self, thread_id: String, item_id: String) -> Option<TimelineItemView> {
        lock(&self.timelines).item_view(&thread_id, &item_id)
    }

    /// The item as the daemon sent it, a JSON object, with the text streamed so far: for what
    /// `TimelineItemView` does not carry (`html`, `app_html`, kinds this build does not know).
    /// `None` for an item shown from the offline cache.
    pub fn timeline_item_json(&self, thread_id: String, item_id: String) -> Option<String> {
        lock(&self.timelines).item_json(&thread_id, &item_id)
    }
}

impl FondationClient {
    async fn load_window(
        &self,
        thread_id: &str,
        before: u64,
        limit: u64,
    ) -> Result<(), ClientError> {
        let Some(_loading) = Loading::begin(self, thread_id, before) else {
            return Ok(());
        };
        let path = format!(
            "{}?before_ordinal={before}&limit={limit}",
            page_path(thread_id)?
        );
        // A truncation while the page was on its way: the page is read again.
        for _ in 0..3 {
            let mark = lock(&self.timelines).truncation_mark(thread_id);
            if mark.is_none() {
                return Err(ClientError::ThreadClosed);
            }
            let page = self.fetch_page_at(&path).await?;
            let merged =
                lock(&self.timelines).merge_window(thread_id, &page, Window::Before(before), mark);
            if let Some(update) = merged {
                if update.changed || page.items.is_empty() {
                    self.emit(ClientEvent::TimelineDelta {
                        thread_id: thread_id.to_string(),
                    });
                }
                return Ok(());
            }
        }
        Err(ClientError::network(
            "the thread kept changing while it loaded",
        ))
    }

    /// Stream task side: a `thread_upserted` event. The shell is reloaded for all of them; the
    /// summary of an open thread follows at once.
    pub(crate) fn on_thread_upserted(&self, event: &Value, epoch: u64) {
        let Some(id) = event["id"].as_str() else {
            return;
        };
        let closed = !(event["archived_at_ms"].is_null() && event["settled_at_ms"].is_null());
        self.note_closed(id, closed);
        if !lock(&self.timelines).is_open(id) {
            return;
        }
        let Ok(thread) = serde_json::from_value::<ThreadSummary>(event.clone()) else {
            return;
        };
        if lock(&self.timelines).set_summary(&thread) {
            self.emit_live(
                ClientEvent::TimelineDelta {
                    thread_id: thread.id,
                },
                epoch,
            );
        }
    }
}
