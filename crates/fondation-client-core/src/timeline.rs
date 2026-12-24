//! Thread timelines: the page fetched by `open_thread`, then live `turn_item_upserted` events,
//! `stream_append` frames and `thread_truncated` / `thread_deleted` on top of it.
//!
//! Only opened threads are kept (at most `MAX_OPEN`, the least recently used goes first: a
//! thread evicted needs `open_thread` again). A live frame for a thread that is not open is
//! dropped. A frame the timeline cannot apply (an append for an item it does not hold, or one that
//! does not continue the text) asks the daemon for a whole snapshot (`stream_resync`) and marks
//! the thread for a page refetch: the page is the reconciliation point. Refetches are spaced
//! (`REFETCH_MIN_INTERVAL`) and capped (`REFETCH_STREAK`) until a frame applies again or a new
//! connection starts. A refetch never replaces an item with an older version of itself
//! (`updated_at_ms`), and drops the items inside the ordinal range of the page that it no longer
//! lists (a truncation seen late).
//!
//! Approvals: a timeline `ApprovalRequest` card announces itself once per `request_id`
//! (`ApprovalRequested`), for any thread, open or not (an approval of a thread the user is not
//! looking at is what a notification is for). The set of announced ids is kept across threads
//! and bounded (`MAX_ANNOUNCED`, oldest first); an `open_thread` remembers the pending ones
//! without announcing them. The `extension.notice` sources `approval_request` / `approval_resolved`
//! are extension approvals: they belong to no thread and are no timeline cards, so they are not
//! announced here.

use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use fondation_protocol::{ThreadSummary, TurnItem, TurnItemKind};
use serde::Deserialize;
use serde_json::Value;
use serde_json::value::RawValue;
use tokio::time::Instant;

use crate::client::{ClientEvent, FondationClient, lock};
use crate::error::ClientError;
use crate::ffi_types::{Described, ThreadView, TimelineItemView, TimelineKind, describe};
use crate::item_details::{self, ItemDetails};
use crate::logic::timeline::FeedItem;
use crate::paging::Window;

/// Timelines kept in memory.
const MAX_OPEN: usize = 32;
/// Request ids remembered as announced. Far more than can be pending at once; the oldest go
/// first, so a request that old and still pending could be announced a second time.
const MAX_ANNOUNCED: usize = 4096;
/// Least time between the end of a page fetch and the start of the next one, per thread.
const REFETCH_MIN_INTERVAL: Duration = Duration::from_millis(500);
/// Page fetches in a row (no frame applied in between) before waiting for the next snapshot.
const REFETCH_STREAK: u32 = 3;

/// Items of a thread kept for the offline page (`ThreadPageCache.maxItems`).
const CACHED_ITEMS: usize = 120;

/// `updated_at_ms` of an item shown from the cache: older than any real version, and dropped by
/// the first page merged.
const SEEDED: i64 = i64::MIN;

/// A `stream_append` frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Append {
    pub thread_id: String,
    pub item_id: String,
    pub updated_at_ms: i64,
    pub offset: u64,
    pub len: u64,
    pub text: String,
}

/// What applying a frame did.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Update {
    /// The visible timeline changed: `TimelineDelta`.
    pub changed: bool,
    /// Requests announced for the first time: `ApprovalRequested`.
    pub approvals: Vec<String>,
    /// The frame could not be applied: reload the page.
    pub refetch: bool,
    /// The frame could not be applied: ask the daemon for a whole snapshot of this item.
    pub resync: Option<String>,
}

/// An item as it came: read, and its JSON when it came as JSON.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Received {
    pub item: TurnItem,
    pub raw: Arc<str>,
}

/// What a timeline takes in: an item with its JSON, or a typed item alone (tests).
pub(crate) trait Incoming {
    fn item(&self) -> &TurnItem;
    fn raw(&self) -> Arc<str>;
}

impl Incoming for Received {
    fn item(&self) -> &TurnItem {
        &self.item
    }
    fn raw(&self) -> Arc<str> {
        Arc::clone(&self.raw)
    }
}

impl Incoming for TurnItem {
    fn item(&self) -> &TurnItem {
        self
    }
    fn raw(&self) -> Arc<str> {
        serde_json::to_string(self).unwrap_or_default().into()
    }
}

pub(crate) struct Entry {
    pub ordinal: u64,
    updated_at_ms: i64,
    created_at_ms: i64,
    run_id: String,
    shown: Described,
    pub item_type: String,
    pub details: Arc<ItemDetails>,
    /// The item as it came. The text streamed since is in `shown`.
    raw: Option<Arc<str>>,
    /// Another number for each snapshot of the item; the text streamed since does not count.
    version: u64,
    /// `updated_at_ms` of an item of the offline cache, for the time its turn took.
    cached_at_ms: i64,
}

fn next_version() -> u64 {
    static LAST: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    LAST.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
}

impl Entry {
    fn new(incoming: &impl Incoming) -> Self {
        let item = incoming.item();
        let raw = incoming.raw();
        let kind = serde_json::from_str::<Value>(&raw)
            .map(|mut v| v["kind"].take())
            .unwrap_or_default();
        Self {
            ordinal: item.ordinal,
            updated_at_ms: item.updated_at_ms,
            created_at_ms: item.created_at_ms,
            run_id: item.run_id.clone(),
            shown: describe(&item.kind),
            item_type: item_details::type_name(&kind),
            details: Arc::new(ItemDetails::from_kind(kind)),
            raw: Some(raw),
            version: next_version(),
            cached_at_ms: 0,
        }
    }

    /// What a `TimelineModel` reads of the item.
    pub fn feed<'a>(&'a self, id: &'a str) -> FeedItem<'a> {
        FeedItem {
            id,
            version: self.version,
            text: &self.shown.text,
            updated_at_ms: if self.is_cached() {
                self.cached_at_ms
            } else {
                self.updated_at_ms
            },
        }
    }

    pub fn is_cached(&self) -> bool {
        self.updated_at_ms == SEEDED
    }

    /// The JSON of an item of the offline cache, written again from its fields, without what the
    /// cache leaves out (the pages of the tools).
    fn json(&self, thread_id: &str, id: &str) -> String {
        let mut kind = self.details.to_kind();
        kind["type"] = self.item_type.clone().into();
        if matches!(
            self.item_type.as_str(),
            "user_message" | "assistant_message" | "reasoning"
        ) {
            kind["text"] = self.shown.text.clone().into();
        }
        serde_json::json!({
            "id": id, "thread_id": thread_id, "run_id": self.run_id, "ordinal": self.ordinal,
            "created_at_ms": self.created_at_ms, "updated_at_ms": self.cached_at_ms, "kind": kind,
        })
        .to_string()
    }

    fn same(&self, other: &Self) -> bool {
        self.ordinal == other.ordinal
            && self.shown == other.shown
            && self.item_type == other.item_type
            && self.details == other.details
    }

    fn view(&self, id: &str) -> TimelineItemView {
        let cached = self.updated_at_ms == SEEDED;
        TimelineItemView {
            id: id.to_string(),
            ordinal: self.ordinal,
            kind: self.shown.kind.clone(),
            text: self.shown.text.clone(),
            streaming: self.shown.streaming,
            cached,
            item_type: self.item_type.clone(),
            run_id: self.run_id.clone(),
            created_at_ms: self.created_at_ms,
            updated_at_ms: if cached { 0 } else { self.updated_at_ms },
            details: Some(self.details.as_ref().clone()),
        }
    }
}

#[derive(Default)]
pub(crate) struct Thread {
    pub items: HashMap<String, Entry>,
    /// The thread itself, from its page or a `thread_upserted`.
    pub summary: Option<ThreadView>,
    /// The same as JSON, for a `TimelineModel`.
    pub summary_json: Option<Arc<str>>,
    /// The summary came with an event of the present connection.
    pub summary_live: bool,
    pub has_earlier: bool,
    pub total_items: u64,
    /// Items with a hole before them (see `paging.rs`).
    pub gaps: HashSet<String>,
    touched: u64,
    refetching: bool,
    dirty: bool,
    /// Value of `Timelines::truncation_gen` at the last truncation: a page fetched before it may
    /// list items it removed.
    last_truncation: u64,
    /// Page fetches since a frame last applied.
    streak: u32,
    next_fetch: Option<Instant>,
}

/// Request ids already announced, oldest first.
#[derive(Default)]
struct Announced {
    seen: HashSet<String>,
    order: std::collections::VecDeque<String>,
}

impl Announced {
    /// Remembers `request_id`. Returns whether it was new.
    fn insert(&mut self, request_id: &str) -> bool {
        if !self.seen.insert(request_id.to_string()) {
            return false;
        }
        self.order.push_back(request_id.to_string());
        if self.order.len() > MAX_ANNOUNCED
            && let Some(old) = self.order.pop_front()
        {
            self.seen.remove(&old);
        }
        true
    }

    fn clear(&mut self) {
        self.seen.clear();
        self.order.clear();
    }
}

#[derive(Default)]
pub(crate) struct Timelines {
    pub threads: HashMap<String, Thread>,
    announced: Announced,
    clock: u64,
    /// Counts truncations of any thread and never resets (not on `clear`, not on re-track), so
    /// a thread dropped and opened again cannot repeat an earlier `last_truncation`.
    truncation_gen: u64,
}

/// The `request_id` of an approval card still waiting for a decision.
fn pending_approval(kind: &TurnItemKind) -> Option<&str> {
    match kind {
        TurnItemKind::ApprovalRequest {
            request_id,
            decision: None,
            ..
        } => Some(request_id),
        _ => None,
    }
}

impl Thread {
    /// Stores `item` unless a newer version is held. A change is the kind, the pending flag,
    /// the streaming flag, the text or the ordinal differing.
    fn put(
        &mut self,
        incoming: &impl Incoming,
        announce: bool,
        announced: &mut Announced,
        out: &mut Update,
    ) {
        let item = incoming.item();
        if self
            .items
            .get(&item.id)
            .is_some_and(|e| e.updated_at_ms > item.updated_at_ms)
        {
            return;
        }
        let mut entry = Entry::new(incoming);
        self.total_items = self.total_items.max(item.ordinal);
        let held = self.items.get(&item.id);
        let same = held.is_some_and(|e| e.same(&entry));
        if let Some(e) = held.filter(|e| same && e.updated_at_ms == entry.updated_at_ms) {
            entry.version = e.version;
        }
        self.items.insert(item.id.clone(), entry);
        if !same {
            out.changed = true;
        }
        if let Some(request_id) = pending_approval(&item.kind)
            && announced.insert(request_id)
            && announce
        {
            out.approvals.push(request_id.to_string());
        }
    }
}

impl Timelines {
    pub fn clear(&mut self) {
        self.threads.clear();
        self.announced.clear();
    }

    /// Shows a cached page in a thread just tracked and still empty, until the fetched page
    /// replaces it. Returns whether it was used.
    pub fn seed(&mut self, thread_id: &str, items: Vec<TimelineItemView>) -> bool {
        let Some(t) = self.threads.get_mut(thread_id) else {
            return false;
        };
        if !t.items.is_empty() {
            return false;
        }
        for i in items {
            t.total_items = t.total_items.max(i.ordinal);
            t.items.insert(
                i.id,
                Entry {
                    ordinal: i.ordinal,
                    updated_at_ms: SEEDED,
                    created_at_ms: i.created_at_ms,
                    run_id: i.run_id,
                    item_type: i.item_type,
                    details: Arc::new(i.details.unwrap_or_default()),
                    raw: None,
                    version: next_version(),
                    cached_at_ms: i.updated_at_ms,
                    // No spinner from a snapshot taken at some earlier time.
                    shown: Described {
                        kind: i.kind,
                        text: i.text,
                        streaming: false,
                    },
                },
            );
        }
        // Ordinals start at 1: a page that starts later has older items.
        t.has_earlier = t.items.values().all(|e| e.ordinal > 1);
        true
    }

    fn touch(&mut self, thread_id: &str) {
        self.clock += 1;
        let clock = self.clock;
        if let Some(t) = self.threads.get_mut(thread_id) {
            t.touched = clock;
        }
    }

    /// Starts keeping `thread_id`. Returns whether it was new.
    pub fn track(&mut self, thread_id: &str) -> bool {
        let new = !self.threads.contains_key(thread_id);
        if new {
            // A fresh mark, never seen before: a thread dropped and opened again while a page
            // loads always differs from what that load started with.
            self.truncation_gen += 1;
            self.threads.insert(
                thread_id.to_string(),
                Thread {
                    last_truncation: self.truncation_gen,
                    ..Thread::default()
                },
            );
        }
        self.touch(thread_id);
        if self.threads.len() > MAX_OPEN
            && let Some(oldest) = self
                .threads
                .iter()
                .filter(|(id, _)| id.as_str() != thread_id)
                .min_by_key(|(_, t)| t.touched)
                .map(|(id, _)| id.clone())
        {
            self.threads.remove(&oldest);
        }
        new
    }

    pub fn is_empty(&self, thread_id: &str) -> bool {
        let items = self.threads.get(thread_id).map(|t| t.items.len());
        items.is_none_or(|n| n == 0)
    }

    pub fn is_open(&self, thread_id: &str) -> bool {
        self.threads.contains_key(thread_id)
    }

    /// Generation of the last truncation of an open thread (0: none since it was opened).
    pub fn truncation_mark(&self, thread_id: &str) -> Option<u64> {
        self.threads.get(thread_id).map(|t| t.last_truncation)
    }

    /// Drops a thread whose first load failed (nothing was shown from it).
    pub fn untrack_if_empty(&mut self, thread_id: &str) {
        if self
            .threads
            .get(thread_id)
            .is_some_and(|t| t.items.is_empty())
        {
            self.threads.remove(thread_id);
        }
    }

    /// Drops a thread (deleted). Returns whether it was kept.
    pub fn remove_thread(&mut self, thread_id: &str) -> bool {
        self.threads.remove(thread_id).is_some()
    }

    pub fn open_ids(&self) -> Vec<String> {
        self.threads.keys().cloned().collect()
    }

    /// A new connection: frames may have been missed, the fetch budget starts over.
    pub fn reset_streaks(&mut self) {
        for t in self.threads.values_mut() {
            t.streak = 0;
            t.summary_live = false;
        }
    }

    pub fn view(&self, thread_id: &str) -> Vec<TimelineItemView> {
        let Some(t) = self.threads.get(thread_id) else {
            return Vec::new();
        };
        let mut items: Vec<_> = t.items.iter().map(|(id, e)| e.view(id)).collect();
        items.sort_by(|a, b| (a.ordinal, &a.id).cmp(&(b.ordinal, &b.id)));
        items
    }

    pub fn item_view(&self, thread_id: &str, item_id: &str) -> Option<TimelineItemView> {
        let entry = self.threads.get(thread_id)?.items.get(item_id)?;
        Some(entry.view(item_id))
    }

    /// The JSON of an item, with the text streamed since it came.
    pub fn item_json(&self, thread_id: &str, item_id: &str) -> Option<String> {
        let entry = self.threads.get(thread_id)?.items.get(item_id)?;
        let raw = entry.raw.as_ref()?;
        if entry.shown.kind != TimelineKind::Assistant {
            return Some(raw.to_string());
        }
        let mut v: Value = serde_json::from_str(raw).ok()?;
        if v["kind"]["text"] == entry.shown.text.as_str() {
            return Some(raw.to_string());
        }
        v["kind"]["text"] = entry.shown.text.clone().into();
        v["updated_at_ms"] = entry.updated_at_ms.into();
        Some(v.to_string())
    }

    /// `item_json`, or the item written again when it comes from the offline cache.
    pub fn model_json(&self, thread_id: &str, item_id: &str) -> Option<String> {
        let written = || {
            let entry = self.threads.get(thread_id)?.items.get(item_id)?;
            Some(entry.json(thread_id, item_id))
        };
        self.item_json(thread_id, item_id).or_else(written)
    }

    /// A whole `turn_item_upserted`. The item is dropped when the thread is not open, but a
    /// pending approval in it is still announced.
    pub fn apply_item(&mut self, incoming: &impl Incoming) -> Update {
        let item = incoming.item();
        let mut out = Update::default();
        self.touch(&item.thread_id);
        match self.threads.get_mut(&item.thread_id) {
            Some(t) => {
                t.streak = 0;
                t.put(incoming, true, &mut self.announced, &mut out);
            }
            None => {
                if let Some(request_id) = pending_approval(&item.kind)
                    && self.announced.insert(request_id)
                {
                    out.approvals.push(request_id.to_string());
                }
            }
        }
        out
    }

    /// A `stream_append`: continues the text of an item held at exactly `offset` bytes.
    pub fn apply_append(&mut self, a: &Append) -> Update {
        let mut out = Update::default();
        self.touch(&a.thread_id);
        let Some(t) = self.threads.get_mut(&a.thread_id) else {
            return out;
        };
        let applied = match t.items.get_mut(&a.item_id) {
            // The snapshot this append continues is not here yet.
            None => false,
            Some(e) if e.shown.kind != TimelineKind::Assistant => false,
            Some(e) => {
                let have = e.shown.text.len() as u64;
                if a.updated_at_ms < e.updated_at_ms || a.offset + a.text.len() as u64 <= have {
                    true // older than what is held, or already included: nothing to add
                } else if a.offset == have && have + a.text.len() as u64 == a.len {
                    e.shown.text.push_str(&a.text);
                    e.updated_at_ms = a.updated_at_ms;
                    out.changed = true;
                    true
                } else {
                    false // a gap, or a text that does not add up
                }
            }
        };
        if applied {
            t.streak = 0;
        } else {
            out.refetch = true;
            out.resync = Some(a.item_id.clone());
        }
        out
    }

    /// `thread_truncated`: every item from `from_ordinal` on is gone.
    pub fn apply_truncate(&mut self, thread_id: &str, from_ordinal: u64) -> Update {
        let mut out = Update::default();
        self.touch(thread_id);
        if let Some(t) = self.threads.get_mut(thread_id) {
            let before = t.items.len();
            t.items.retain(|_, e| e.ordinal < from_ordinal);
            let removed = before - t.items.len();
            out.changed = removed > 0;
            t.total_items = t.total_items.saturating_sub(removed as u64);
            let items = &t.items;
            t.gaps.retain(|id| items.contains_key(id));
            // A page in flight may predate this truncation: it must be fetched once more.
            self.truncation_gen += 1;
            t.last_truncation = self.truncation_gen;
            if t.refetching {
                t.dirty = true;
            }
        }
        out
    }

    /// Merges a fetched page. `announce`: whether new pending approvals are announced (a reload
    /// that catches up on missed frames) or only remembered (the user opening the thread).
    /// Items inside the ordinal range of the page that it does not list are dropped; when the
    /// page has no earlier items, that range starts at 0.
    pub fn merge_page(
        &mut self,
        thread_id: &str,
        items: &[impl Incoming],
        has_earlier: bool,
        announce: bool,
    ) -> Update {
        self.merge_items(thread_id, items, has_earlier, announce, Window::Newest)
    }

    /// `merge_page` for any window: a window of older items also has a last ordinal beyond which
    /// it says nothing.
    pub fn merge_items(
        &mut self,
        thread_id: &str,
        items: &[impl Incoming],
        has_earlier: bool,
        announce: bool,
        window: Window,
    ) -> Update {
        let mut out = Update::default();
        let Some(t) = self.threads.get_mut(thread_id) else {
            return out;
        };
        let before = t.items.len();
        t.items.retain(|_, e| e.updated_at_ms != SEEDED);
        out.changed = t.items.len() != before;
        for item in items {
            t.put(item, announce, &mut self.announced, &mut out);
        }
        let first = items.iter().map(Incoming::item).min_by_key(|i| i.ordinal);
        let last = items.iter().map(|i| i.item().ordinal).max();
        if let (Some(first), Some(max)) = (first, last) {
            let low = if has_earlier { first.ordinal } else { 0 };
            let listed: HashSet<&str> = items.iter().map(|i| i.item().id.as_str()).collect();
            let before = t.items.len();
            t.items
                .retain(|id, e| listed.contains(id.as_str()) || e.ordinal < low || e.ordinal > max);
            if t.items.len() != before {
                out.changed = true;
            }
            let state = (t.has_earlier, t.gaps.clone());
            t.note_window((first.ordinal, &first.id), max, window, has_earlier);
            out.changed |= state != (t.has_earlier, t.gaps.clone());
        } else if let Window::Before(_) = window {
            // Nothing older than where the window was asked.
            t.has_earlier = false;
        }
        out
    }

    /// The thread and the size of its timeline, from the newest page. Returns whether the thread
    /// changed. An event may overtake the page, whose state is the one of the request: the newer
    /// of the two is kept, else a turn that ended goes on "Working".
    pub fn note_page(&mut self, thread_id: &str, page: &Page) -> bool {
        let mut changed = false;
        if let Some(t) = self.threads.get_mut(thread_id) {
            let seq = |s: &Option<ThreadView>| s.as_ref().map(|s| s.last_seq);
            let older = t.summary_live && seq(&t.summary) > seq(&page.thread);
            if !older && let Some(thread) = &page.thread {
                changed = t.summary.as_ref() != Some(thread) || t.summary_json != page.thread_json;
                t.summary = Some(thread.clone());
                t.summary_json = page.thread_json.clone();
            }
            let held = t.items.values().map(|e| e.ordinal).max().unwrap_or(0);
            t.total_items = page.total_items.max(held);
        }
        changed
    }

    /// Whether a refetch of `thread_id` may start now. When one is running, it is flagged to run
    /// once more instead.
    pub fn begin_refetch(&mut self, thread_id: &str) -> bool {
        let Some(t) = self.threads.get_mut(thread_id) else {
            return false;
        };
        if t.refetching {
            t.dirty = true;
            return false;
        }
        t.refetching = true;
        true
    }

    /// Ends a refetch run. Returns true when it is over, false when it must run again.
    pub fn end_refetch(&mut self, thread_id: &str) -> bool {
        let Some(t) = self.threads.get_mut(thread_id) else {
            return true;
        };
        if std::mem::take(&mut t.dirty) {
            return false;
        }
        t.refetching = false;
        true
    }

    /// Returns whether another run was asked for meanwhile: a new stream does it while the page
    /// of the former one fails.
    pub fn abort_refetch(&mut self, thread_id: &str) -> bool {
        self.threads.get_mut(thread_id).is_some_and(|t| {
            t.refetching = false;
            std::mem::take(&mut t.dirty)
        })
    }

    /// Before a page fetch: how long to wait first, or `None` when the streak is used up.
    fn fetch_gate(&mut self, thread_id: &str, now: Instant) -> Option<Duration> {
        let t = self.threads.get_mut(thread_id)?;
        if t.streak >= REFETCH_STREAK {
            return None;
        }
        t.streak += 1;
        Some(
            t.next_fetch
                .map_or(Duration::ZERO, |at| at.saturating_duration_since(now)),
        )
    }

    fn fetch_done(&mut self, thread_id: &str, now: Instant) {
        if let Some(t) = self.threads.get_mut(thread_id) {
            t.next_fetch = Some(now + REFETCH_MIN_INTERVAL);
        }
    }
}

/// A fetched page, newest or earlier.
#[derive(Default)]
pub(crate) struct Page {
    pub thread: Option<ThreadView>,
    pub thread_json: Option<Arc<str>>,
    pub items: Vec<Received>,
    pub has_earlier: bool,
    pub total_items: u64,
}

/// `GET /api/threads/{id}`, with its items left as JSON text. An older machine may leave the last
/// three out.
#[derive(Deserialize)]
struct WirePage {
    thread: ThreadSummary,
    items: Option<Vec<Box<RawValue>>>,
    has_earlier: Option<bool>,
    total_items: Option<u64>,
}

impl From<WirePage> for Page {
    /// An item of a newer kind or another shape is skipped and logged. Failing the whole page
    /// blanked the thread, and made the app fetch it again forever.
    fn from(p: WirePage) -> Self {
        let read = |raw: Box<RawValue>| {
            let item = serde_json::from_str(raw.get())
                .inspect_err(|e: &serde_json::Error| {
                    tracing::warn!(kind = ?e.classify(), "skipped a timeline item that does not decode")
                })
                .ok()?;
            Some(Received {
                item,
                raw: raw.get().into(),
            })
        };
        let items: Vec<Received> = p.items.into_iter().flatten().filter_map(read).collect();
        Self {
            thread: Some(ThreadView::from(&p.thread)),
            thread_json: summary_json(&p.thread),
            has_earlier: p.has_earlier.unwrap_or(false),
            total_items: p.total_items.unwrap_or(items.len() as u64),
            items,
        }
    }
}

pub(crate) fn summary_json(thread: &ThreadSummary) -> Option<Arc<str>> {
    serde_json::to_string(thread).ok().map(Into::into)
}

/// The item of a `turn_item_upserted` event, which is the item with a `type`.
pub(crate) fn received(event: &Value) -> Option<Received> {
    let mut v = event.clone();
    v.as_object_mut()?.remove("type");
    Some(Received {
        raw: v.to_string().into(),
        item: serde_json::from_value(v).ok()?,
    })
}

/// Runs the page fetches of one thread (`begin_refetch` was granted): spaced, capped, and one
/// more run when asked again meanwhile. A failed fetch ends the run; the next unusable frame
/// asks again. Returns whether a run that failed was asked again before its end.
pub(crate) async fn refetch_loop<F, Fut>(
    timelines: &Mutex<Timelines>,
    thread_id: &str,
    mut fetch: F,
    mut publish: impl FnMut(Update),
) -> bool
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<Page, ClientError>>,
{
    loop {
        let wait = lock(timelines).fetch_gate(thread_id, Instant::now());
        let Some(wait) = wait else {
            lock(timelines).abort_refetch(thread_id);
            tracing::warn!("thread reload skipped: waiting for the next snapshot");
            return false;
        };
        if !wait.is_zero() {
            tokio::time::sleep(wait).await;
        }
        let page = fetch().await;
        let mut timelines = lock(timelines);
        timelines.fetch_done(thread_id, Instant::now());
        match page {
            Ok(page) => {
                let mut update =
                    timelines.merge_page(thread_id, &page.items, page.has_earlier, true);
                update.changed |= timelines.note_page(thread_id, &page);
                let done = timelines.end_refetch(thread_id);
                drop(timelines);
                publish(update);
                if done {
                    return false;
                }
            }
            Err(e) => {
                let again = timelines.abort_refetch(thread_id);
                drop(timelines);
                tracing::warn!("thread reload failed: {e}");
                return again;
            }
        }
    }
}

/// Thread ids go into a URL path: keep to the characters the daemon generates.
fn valid_thread_id(id: &str) -> bool {
    !id.is_empty()
        && id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.'))
}

/// The route of a thread's pages.
pub(crate) fn page_path(thread_id: &str) -> Result<String, ClientError> {
    if !valid_thread_id(thread_id) {
        return Err(ClientError::bad_argument("invalid thread id"));
    }
    Ok(format!("/api/threads/{thread_id}"))
}

#[uniffi::export]
impl FondationClient {
    /// Loads the timeline of a thread and keeps it current from the stream. A thread stays open
    /// until 32 others were used more recently: after that `timeline()` is empty and
    /// `open_thread` must be called again.
    pub async fn open_thread(&self, thread_id: String) -> Result<(), ClientError> {
        let (new, empty, truncations) = {
            let mut timelines = lock(&self.timelines);
            let new = timelines.track(&thread_id);
            // Also after an earlier call that was dropped before it showed anything.
            let empty = timelines.is_empty(&thread_id);
            (new, empty, timelines.truncation_mark(&thread_id))
        };
        let ctx = self.cache_ctx();
        if empty && let Some(key) = ctx.key.clone() {
            // The last page seen shows at once (and offline); the fetched page replaces it.
            let id = thread_id.clone();
            if let Some(Some(items)) = self.read_cache(move |c| c.load_page(&key, &id)).await {
                let mut timelines = lock(&self.timelines);
                // `attach` moves the generation before it clears the timelines: a page read
                // for the old daemon is never shown for the new one.
                if self.attach_gen.load(std::sync::atomic::Ordering::SeqCst) == ctx.generation {
                    timelines.seed(&thread_id, items);
                }
            }
        }
        match self.fetch_page(&thread_id).await {
            Ok(page) => {
                let epoch = self.stream_epoch.load(std::sync::atomic::Ordering::SeqCst);
                let (stale, update) = {
                    let mut timelines = lock(&self.timelines);
                    // Opening a thread already kept catches up on what was missed: announce it.
                    let mut update =
                        timelines.merge_page(&thread_id, &page.items, page.has_earlier, !new);
                    update.changed |= timelines.note_page(&thread_id, &page);
                    // Evicted or dropped meanwhile (a racing `attach`): not open, say so.
                    if !timelines.is_open(&thread_id) {
                        return Err(ClientError::ThreadClosed);
                    }
                    (timelines.truncation_mark(&thread_id) != truncations, update)
                };
                self.cache_thread(&thread_id, &ctx);
                if !new {
                    self.publish(&thread_id, update, epoch);
                }
                if stale {
                    // A truncation arrived while the page was in flight: the page may still
                    // list what it removed. One more run settles it.
                    self.spawn_refetch(vec![thread_id], epoch);
                }
                Ok(())
            }
            Err(e) => {
                if new {
                    lock(&self.timelines).untrack_if_empty(&thread_id);
                }
                Err(e)
            }
        }
    }

    /// The items of an opened thread in ordinal order. Empty when the thread is not open, or was
    /// evicted (see `open_thread`).
    pub fn timeline(&self, thread_id: String) -> Vec<TimelineItemView> {
        lock(&self.timelines).view(&thread_id)
    }
}

impl FondationClient {
    /// GET of the newest page. Refused when `attach` swapped the transport meanwhile: the answer
    /// belongs to another daemon or credential and must not be merged.
    async fn fetch_page(&self, thread_id: &str) -> Result<Page, ClientError> {
        self.fetch_page_at(&page_path(thread_id)?).await
    }

    /// `fetch_page` for a reload. Refused when its stream has ended: nobody would hear of what
    /// it brings, and the next stream would find nothing new.
    async fn fetch_page_of(&self, thread_id: &str, epoch: u64) -> Result<Page, ClientError> {
        let page = self.fetch_page(thread_id).await?;
        if epoch != self.stream_epoch.load(std::sync::atomic::Ordering::SeqCst) {
            return Err(ClientError::network(
                "the stream ended while the thread loaded",
            ));
        }
        Ok(page)
    }

    /// GET of a page of a thread (`page_path`, with the query of an older window).
    pub(crate) async fn fetch_page_at(&self, path: &str) -> Result<Page, ClientError> {
        let transport = self.attached()?;
        let path = path.to_string();
        let t = Arc::clone(&transport);
        let page: WirePage = self.authed(async move { t.get_json(&path).await }).await?;
        let same = lock(&self.transport)
            .as_ref()
            .is_some_and(|now| Arc::ptr_eq(now, &transport));
        if !same {
            return Err(ClientError::Network {
                detail: "attached again while the thread loaded".into(),
            });
        }
        Ok(page.into())
    }

    /// Stream task side: a whole item arrived.
    pub(crate) fn on_item(&self, received: &Received, epoch: u64) {
        let update = lock(&self.timelines).apply_item(received);
        self.publish(&received.item.thread_id, update, epoch);
    }

    /// Stream task side: an append arrived. Returns the item to ask a whole snapshot of, when the
    /// append could not be applied.
    pub(crate) fn on_append(&self, append: &Append, epoch: u64) -> Option<String> {
        let mut update = lock(&self.timelines).apply_append(append);
        let resync = update.resync.take();
        self.publish(&append.thread_id, update, epoch);
        resync
    }

    /// Saves the newest items of an open thread (an unopened one has none to save: its row goes).
    fn cache_thread(&self, thread_id: &str, ctx: &crate::client::CacheCtx) {
        let Some(cache) = self.cache.as_ref() else {
            return;
        };
        let items = {
            let timelines = lock(&self.timelines);
            timelines
                .is_open(thread_id)
                .then(|| timelines.view(thread_id))
        };
        match items {
            Some(mut items) => {
                items.drain(..items.len().saturating_sub(CACHED_ITEMS));
                self.cache_put_page(ctx, thread_id, items);
            }
            None => cache.delete_page(thread_id),
        }
    }

    pub(crate) fn on_truncate(&self, thread_id: &str, from_ordinal: u64, epoch: u64) {
        let update = lock(&self.timelines).apply_truncate(thread_id, from_ordinal);
        self.cache_thread(thread_id, &self.cache_ctx());
        self.publish(thread_id, update, epoch);
    }

    pub(crate) fn on_thread_deleted(&self, thread_id: &str, epoch: u64) {
        self.note_closed(thread_id, true);
        let update = Update {
            changed: lock(&self.timelines).remove_thread(thread_id),
            ..Update::default()
        };
        if let Some(cache) = self.cache.as_ref() {
            cache.delete_page(thread_id);
        }
        self.publish(thread_id, update, epoch);
    }

    /// Stream task side: a new connection started, frames may have been missed. Threads are
    /// reloaded one after the other.
    pub(crate) fn refetch_open_threads(&self, epoch: u64) {
        let ids = {
            let mut timelines = lock(&self.timelines);
            timelines.reset_streaks();
            timelines.open_ids()
        };
        self.spawn_refetch(ids, epoch);
    }

    fn publish(&self, thread_id: &str, update: Update, epoch: u64) {
        if update.changed {
            self.emit_live(
                ClientEvent::TimelineDelta {
                    thread_id: thread_id.to_string(),
                },
                epoch,
            );
        }
        for request_id in update.approvals {
            self.emit_live(
                ClientEvent::ApprovalRequested {
                    thread_id: thread_id.to_string(),
                    request_id,
                },
                epoch,
            );
        }
        if update.refetch {
            self.spawn_refetch(vec![thread_id.to_string()], epoch);
        }
    }

    /// Reloads thread pages in the background, one thread after the other.
    fn spawn_refetch(&self, ids: Vec<String>, epoch: u64) {
        let Some(rt) = self.runtime.as_ref() else {
            return;
        };
        if ids.is_empty() {
            return;
        }
        let weak = self.me.clone();
        rt.spawn(async move {
            for id in ids {
                let Some(client) = weak.upgrade() else {
                    return;
                };
                let mut epoch = epoch;
                while lock(&client.timelines).begin_refetch(&id) {
                    let ctx = client.cache_ctx();
                    let again = refetch_loop(
                        &client.timelines,
                        &id,
                        || client.fetch_page_of(&id, epoch),
                        |update| client.publish(&id, update, epoch),
                    )
                    .await;
                    client.cache_thread(&id, &ctx);
                    if !again {
                        break;
                    }
                    // For the stream that asked.
                    epoch = client
                        .stream_epoch
                        .load(std::sync::atomic::Ordering::SeqCst);
                }
            }
        });
    }
}

#[cfg(test)]
#[path = "timeline_tests.rs"]
mod tests;
