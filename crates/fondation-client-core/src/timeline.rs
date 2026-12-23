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

use fondation_protocol::{TurnItem, TurnItemKind};
use tokio::time::Instant;

use crate::client::{ClientEvent, FondationClient, lock};
use crate::error::ClientError;
use crate::ffi_types::{Described, TimelineItemView, TimelineKind, describe};

/// Timelines kept in memory.
const MAX_OPEN: usize = 32;
/// Request ids remembered as announced. Far more than can be pending at once; the oldest go
/// first, so a request that old and still pending could be announced a second time.
const MAX_ANNOUNCED: usize = 4096;
/// Least time between the end of a page fetch and the start of the next one, per thread.
const REFETCH_MIN_INTERVAL: Duration = Duration::from_millis(500);
/// Page fetches in a row (no frame applied in between) before waiting for the next snapshot.
const REFETCH_STREAK: u32 = 3;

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

struct Entry {
    ordinal: u64,
    updated_at_ms: i64,
    shown: Described,
}

#[derive(Default)]
struct Thread {
    items: HashMap<String, Entry>,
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
    threads: HashMap<String, Thread>,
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
        item: &TurnItem,
        announce: bool,
        announced: &mut Announced,
        out: &mut Update,
    ) {
        if self
            .items
            .get(&item.id)
            .is_some_and(|e| e.updated_at_ms > item.updated_at_ms)
        {
            return;
        }
        let entry = Entry {
            ordinal: item.ordinal,
            updated_at_ms: item.updated_at_ms,
            shown: describe(&item.kind),
        };
        let same = self
            .items
            .get(&item.id)
            .is_some_and(|e| e.ordinal == entry.ordinal && e.shown == entry.shown);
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
            t.items.insert(
                i.id,
                Entry {
                    ordinal: i.ordinal,
                    updated_at_ms: SEEDED,
                    // No spinner from a snapshot taken at some earlier time.
                    shown: Described {
                        kind: i.kind,
                        text: i.text,
                        streaming: false,
                    },
                },
            );
        }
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
        }
    }

    pub fn view(&self, thread_id: &str) -> Vec<TimelineItemView> {
        let Some(t) = self.threads.get(thread_id) else {
            return Vec::new();
        };
        let mut items: Vec<_> = t
            .items
            .iter()
            .map(|(id, e)| TimelineItemView {
                id: id.clone(),
                ordinal: e.ordinal,
                kind: e.shown.kind.clone(),
                text: e.shown.text.clone(),
                streaming: e.shown.streaming,
                cached: e.updated_at_ms == SEEDED,
            })
            .collect();
        items.sort_by(|a, b| (a.ordinal, &a.id).cmp(&(b.ordinal, &b.id)));
        items
    }

    /// A whole `turn_item_upserted`. The item is dropped when the thread is not open, but a
    /// pending approval in it is still announced.
    pub fn apply_item(&mut self, item: &TurnItem) -> Update {
        let mut out = Update::default();
        self.touch(&item.thread_id);
        match self.threads.get_mut(&item.thread_id) {
            Some(t) => {
                t.streak = 0;
                t.put(item, true, &mut self.announced, &mut out);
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
            out.changed = t.items.len() != before;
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
        items: &[TurnItem],
        has_earlier: bool,
        announce: bool,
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
        if let (Some(min), Some(max)) = (
            items.iter().map(|i| i.ordinal).min(),
            items.iter().map(|i| i.ordinal).max(),
        ) {
            let low = if has_earlier { min } else { 0 };
            let listed: HashSet<&str> = items.iter().map(|i| i.id.as_str()).collect();
            let before = t.items.len();
            t.items
                .retain(|id, e| listed.contains(id.as_str()) || e.ordinal < low || e.ordinal > max);
            if t.items.len() != before {
                out.changed = true;
            }
        }
        out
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

    pub fn abort_refetch(&mut self, thread_id: &str) {
        if let Some(t) = self.threads.get_mut(thread_id) {
            t.refetching = false;
            t.dirty = false;
        }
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

/// A fetched page: its items and whether older ones exist.
pub(crate) type Page = (Vec<TurnItem>, bool);

/// Runs the page fetches of one thread (`begin_refetch` was granted): spaced, capped, and one
/// more run when asked again meanwhile. A failed fetch ends the run; the next unusable frame
/// asks again.
pub(crate) async fn refetch_loop<F, Fut>(
    timelines: &Mutex<Timelines>,
    thread_id: &str,
    mut fetch: F,
    mut publish: impl FnMut(Update),
) where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<Page, ClientError>>,
{
    loop {
        let wait = lock(timelines).fetch_gate(thread_id, Instant::now());
        let Some(wait) = wait else {
            lock(timelines).abort_refetch(thread_id);
            tracing::warn!("thread reload skipped: waiting for the next snapshot");
            return;
        };
        if !wait.is_zero() {
            tokio::time::sleep(wait).await;
        }
        let page = fetch().await;
        let mut timelines = lock(timelines);
        timelines.fetch_done(thread_id, Instant::now());
        match page {
            Ok((items, has_earlier)) => {
                let update = timelines.merge_page(thread_id, &items, has_earlier, true);
                let done = timelines.end_refetch(thread_id);
                drop(timelines);
                publish(update);
                if done {
                    return;
                }
            }
            Err(e) => {
                timelines.abort_refetch(thread_id);
                drop(timelines);
                tracing::warn!("thread reload failed: {e}");
                return;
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

#[uniffi::export]
impl FondationClient {
    /// Loads the timeline of a thread and keeps it current from the stream. A thread stays open
    /// until 32 others were used more recently: after that `timeline()` is empty and
    /// `open_thread` must be called again.
    pub async fn open_thread(&self, thread_id: String) -> Result<(), ClientError> {
        let (new, truncations) = {
            let mut timelines = lock(&self.timelines);
            let new = timelines.track(&thread_id);
            (new, timelines.truncation_mark(&thread_id))
        };
        let ctx = self.cache_ctx();
        if new && let Some(key) = ctx.key.clone() {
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
            Ok((items, has_earlier)) => {
                let stale = {
                    let mut timelines = lock(&self.timelines);
                    // Opening a thread already kept catches up on what was missed: announce it.
                    timelines.merge_page(&thread_id, &items, has_earlier, !new);
                    // Evicted or dropped meanwhile (a racing `attach`): not open, say so.
                    if !timelines.is_open(&thread_id) {
                        return Err(ClientError::ThreadClosed);
                    }
                    timelines.truncation_mark(&thread_id) != truncations
                };
                self.cache_thread(&thread_id, &ctx);
                if stale {
                    // A truncation arrived while the page was in flight: the page may still
                    // list what it removed. One more run settles it.
                    let epoch = self.stream_epoch.load(std::sync::atomic::Ordering::SeqCst);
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
        if !valid_thread_id(thread_id) {
            return Err(ClientError::Server {
                code: 400,
                detail: "invalid thread id".into(),
            });
        }
        let transport = lock(&self.transport)
            .clone()
            .ok_or_else(|| ClientError::InvalidState {
                detail: "not attached".into(),
            })?;
        let path = format!("/api/threads/{thread_id}");
        let t = Arc::clone(&transport);
        let crate::logic::models::wire::LossyPage(page) =
            self.authed(async move { t.get_json(&path).await }).await?;
        let same = lock(&self.transport)
            .as_ref()
            .is_some_and(|now| Arc::ptr_eq(now, &transport));
        if !same {
            return Err(ClientError::Network {
                detail: "attached again while the thread loaded".into(),
            });
        }
        Ok((page.items, page.has_earlier))
    }

    /// Stream task side: a whole item arrived.
    pub(crate) fn on_item(&self, item: &TurnItem, epoch: u64) {
        let update = lock(&self.timelines).apply_item(item);
        self.publish(&item.thread_id, update, epoch);
    }

    /// Stream task side: an append arrived. Returns the item to ask a whole snapshot of, when the
    /// append could not be applied.
    pub(crate) fn on_append(&self, append: &Append, epoch: u64) -> Option<String> {
        let mut update = lock(&self.timelines).apply_append(append);
        let resync = update.resync.take();
        self.publish(&append.thread_id, update, epoch);
        resync
    }

    /// Saves the page of an open thread (an unopened one has none to save: its row goes).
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
            Some(items) => self.cache_put_page(ctx, thread_id, items),
            None => cache.delete_page(thread_id),
        }
    }

    pub(crate) fn on_truncate(&self, thread_id: &str, from_ordinal: u64, epoch: u64) {
        let update = lock(&self.timelines).apply_truncate(thread_id, from_ordinal);
        self.cache_thread(thread_id, &self.cache_ctx());
        self.publish(thread_id, update, epoch);
    }

    pub(crate) fn on_thread_deleted(&self, thread_id: &str, epoch: u64) {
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
                if !lock(&client.timelines).begin_refetch(&id) {
                    continue;
                }
                let ctx = client.cache_ctx();
                refetch_loop(
                    &client.timelines,
                    &id,
                    || client.fetch_page(&id),
                    |update| client.publish(&id, update, epoch),
                )
                .await;
                client.cache_thread(&id, &ctx);
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_protocol::ApprovalDecision;
    use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};

    fn item(id: &str, ordinal: u64, at: i64, kind: TurnItemKind) -> TurnItem {
        TurnItem {
            id: id.into(),
            thread_id: "t1".into(),
            run_id: "r1".into(),
            ordinal,
            created_at_ms: 1,
            updated_at_ms: at,
            kind,
        }
    }

    fn reply(id: &str, ordinal: u64, at: i64, text: &str) -> TurnItem {
        item(
            id,
            ordinal,
            at,
            TurnItemKind::AssistantMessage {
                text: text.into(),
                streaming: true,
            },
        )
    }

    fn approval(id: &str, request_id: &str, decision: Option<ApprovalDecision>) -> TurnItem {
        item(
            id,
            5,
            1,
            TurnItemKind::ApprovalRequest {
                request_id: request_id.into(),
                title: "Run".into(),
                command: None,
                hook_digest: None,
                subagent_name: None,
                decision,
                preview_path: None,
                preview_target: None,
            },
        )
    }

    fn append(item_id: &str, at: i64, offset: u64, text: &str) -> Append {
        Append {
            thread_id: "t1".into(),
            item_id: item_id.into(),
            updated_at_ms: at,
            offset,
            len: offset + text.len() as u64,
            text: text.into(),
        }
    }

    fn texts(t: &Timelines) -> Vec<String> {
        t.view("t1").into_iter().map(|i| i.text).collect()
    }

    fn cached_view(id: &str, ordinal: u64, text: &str) -> TimelineItemView {
        TimelineItemView {
            id: id.into(),
            ordinal,
            kind: TimelineKind::Assistant,
            text: text.into(),
            streaming: true,
            cached: false,
        }
    }

    #[test]
    fn a_seeded_page_is_marked_cached_and_dropped_by_the_first_merge() {
        let mut t = Timelines::default();
        t.track("t1");
        assert!(t.seed(
            "t1",
            vec![cached_view("old1", 0, "x"), cached_view("old2", 1, "y")]
        ));
        let shown = t.view("t1");
        assert_eq!(shown.len(), 2);
        assert!(shown.iter().all(|i| i.cached && !i.streaming));

        let update = t.merge_page("t1", &[reply("new", 0, 10, "fresh")], true, false);
        assert!(update.changed);
        let shown = t.view("t1");
        assert_eq!(shown.len(), 1, "seeded items do not survive the page");
        assert_eq!(shown[0].id, "new");
        assert!(!shown[0].cached);
    }

    #[test]
    fn a_live_item_replaces_its_seeded_version() {
        let mut t = Timelines::default();
        t.track("t1");
        t.seed("t1", vec![cached_view("a", 0, "old")]);
        t.apply_item(&reply("a", 0, 5, "live"));
        let shown = t.view("t1");
        assert_eq!(shown[0].text, "live");
        assert!(!shown[0].cached);
    }

    #[test]
    fn seeding_needs_an_open_empty_thread() {
        let mut t = Timelines::default();
        assert!(!t.seed("t1", vec![cached_view("a", 0, "x")]), "not open");
        t.track("t1");
        t.apply_item(&reply("b", 0, 5, "live"));
        assert!(!t.seed("t1", vec![cached_view("a", 1, "x")]), "not empty");
        assert_eq!(texts(&t), vec!["live".to_string()]);
    }

    #[test]
    fn frames_for_unopened_threads_are_dropped() {
        let mut t = Timelines::default();
        assert_eq!(t.apply_item(&reply("a", 1, 1, "x")), Update::default());
        assert_eq!(t.apply_append(&append("a", 2, 1, "y")), Update::default());
        assert!(t.view("t1").is_empty());
    }

    #[test]
    fn appends_extend_and_are_idempotent() {
        let mut t = Timelines::default();
        t.track("t1");
        t.apply_item(&reply("a", 1, 1, "Hel"));
        assert!(t.apply_append(&append("a", 2, 3, "lo")).changed);
        assert_eq!(texts(&t), ["Hello"]);
        // A duplicate adds nothing.
        assert_eq!(t.apply_append(&append("a", 2, 3, "lo")), Update::default());
        assert_eq!(texts(&t), ["Hello"]);
    }

    #[test]
    fn gap_or_unknown_item_asks_for_a_reload() {
        let mut t = Timelines::default();
        t.track("t1");
        assert!(
            t.apply_append(&append("a", 1, 3, "lo")).refetch,
            "unknown item"
        );
        t.apply_item(&reply("a", 1, 1, "He"));
        assert!(t.apply_append(&append("a", 2, 5, "x")).refetch, "gap");
        assert_eq!(texts(&t), ["He"]);
    }

    #[test]
    fn items_come_out_in_ordinal_order_whatever_the_arrival_order() {
        let mut t = Timelines::default();
        t.track("t1");
        t.apply_item(&reply("c", 30, 1, "third"));
        t.apply_item(&reply("a", 10, 1, "first"));
        t.merge_page("t1", &[reply("b", 20, 1, "second")], true, false);
        assert_eq!(texts(&t), ["first", "second", "third"]);
    }

    #[test]
    fn a_stale_page_does_not_undo_newer_text() {
        let mut t = Timelines::default();
        t.track("t1");
        t.apply_item(&reply("a", 1, 1, "He"));
        t.apply_append(&append("a", 5, 2, "llo"));
        let u = t.merge_page("t1", &[reply("a", 1, 1, "He")], true, true);
        assert!(!u.changed);
        assert_eq!(texts(&t), ["Hello"]);
        let u = t.merge_page("t1", &[reply("a", 1, 9, "Hello world")], true, true);
        assert!(u.changed);
        assert_eq!(texts(&t), ["Hello world"]);
    }

    #[test]
    fn an_approval_is_announced_once() {
        let mut t = Timelines::default();
        t.track("t1");
        let u = t.apply_item(&approval("i1", "r1", None));
        assert_eq!(u.approvals, ["r1"]);
        // The same request again (an update, then a page reload): no second announcement.
        assert!(
            t.apply_item(&approval("i1", "r1", None))
                .approvals
                .is_empty()
        );
        assert!(
            t.merge_page("t1", &[approval("i1", "r1", None)], true, true)
                .approvals
                .is_empty()
        );
        // A decided request is not announced.
        let decided = Some(ApprovalDecision::ApproveOnce);
        assert!(
            t.apply_item(&approval("i2", "r2", decided))
                .approvals
                .is_empty()
        );
    }

    #[test]
    fn an_approval_in_a_thread_that_is_not_open_is_announced_once() {
        let mut t = Timelines::default();
        // Not tracked: nothing is kept, the approval is still announced.
        let u = t.apply_item(&approval("i1", "r1", None));
        assert_eq!(u.approvals, ["r1"]);
        assert!(!u.changed);
        assert!(!t.is_open("t1"));
        assert!(
            t.apply_item(&approval("i1", "r1", None))
                .approvals
                .is_empty()
        );
        // Opening the thread afterwards does not announce it again, nor does a page reload.
        t.track("t1");
        assert!(
            t.merge_page("t1", &[approval("i1", "r1", None)], true, true)
                .approvals
                .is_empty()
        );
        // A decided request is not announced, tracked or not.
        let decided = Some(ApprovalDecision::ApproveOnce);
        assert!(
            t.apply_item(&approval("i9", "r9", decided))
                .approvals
                .is_empty()
        );
    }

    #[test]
    fn announced_requests_are_remembered_up_to_a_bound() {
        let mut a = Announced::default();
        assert!(a.insert("first"));
        assert!(!a.insert("first"));
        for n in 0..MAX_ANNOUNCED {
            a.insert(&format!("r{n}"));
        }
        assert!(a.seen.len() <= MAX_ANNOUNCED);
        // The oldest was forgotten, the newest is kept.
        assert!(a.insert("first"));
        assert!(!a.insert(&format!("r{}", MAX_ANNOUNCED - 1)));
    }

    #[test]
    fn opening_a_thread_remembers_pending_approvals_without_announcing() {
        let mut t = Timelines::default();
        t.track("t1");
        let u = t.merge_page("t1", &[approval("i1", "r1", None)], true, false);
        assert!(u.approvals.is_empty());
        assert!(
            t.apply_item(&approval("i1", "r1", None))
                .approvals
                .is_empty()
        );
    }

    #[test]
    fn only_the_most_recent_threads_are_kept() {
        let mut t = Timelines::default();
        for n in 0..=MAX_OPEN {
            t.track(&format!("t{n}"));
        }
        assert_eq!(t.open_ids().len(), MAX_OPEN);
        assert!(!t.open_ids().contains(&"t0".to_string()));
    }

    #[test]
    fn refetch_runs_are_coalesced() {
        let mut t = Timelines::default();
        t.track("t1");
        assert!(t.begin_refetch("t1"));
        assert!(!t.begin_refetch("t1"));
        assert!(!t.begin_refetch("t1"));
        assert!(!t.end_refetch("t1"), "asked again meanwhile: one more run");
        assert!(t.end_refetch("t1"));
        assert!(t.begin_refetch("t1"));
    }

    #[test]
    fn invalid_thread_ids_are_refused() {
        assert!(valid_thread_id("thr_0198-a.b"));
        assert!(!valid_thread_id(""));
        assert!(!valid_thread_id("a/../b"));
        assert!(!valid_thread_id("a?x=1"));
    }

    fn decided(id: &str, request_id: &str) -> TurnItem {
        let mut i = approval(id, request_id, Some(ApprovalDecision::ApproveOnce));
        i.updated_at_ms = 2;
        i
    }

    #[test]
    fn a_decision_and_the_end_of_streaming_are_changes() {
        let mut t = Timelines::default();
        t.track("t1");
        t.apply_item(&approval("i1", "r1", None));
        assert!(matches!(
            t.view("t1")[0].kind,
            TimelineKind::Approval { pending: true, .. }
        ));
        let u = t.apply_item(&decided("i1", "r1"));
        assert!(u.changed && u.approvals.is_empty());
        assert!(matches!(
            t.view("t1")[0].kind,
            TimelineKind::Approval { pending: false, .. }
        ));
        // Same text, streaming off.
        t.apply_item(&reply("a", 9, 1, "done"));
        assert!(t.view("t1").iter().any(|i| i.id == "a" && i.streaming));
        let mut fin = reply("a", 9, 2, "done");
        fin.kind = TurnItemKind::AssistantMessage {
            text: "done".into(),
            streaming: false,
        };
        assert!(t.apply_item(&fin).changed);
        assert!(t.view("t1").iter().any(|i| i.id == "a" && !i.streaming));
    }

    #[test]
    fn truncate_during_a_page_fetch_runs_one_more_fetch() {
        let mut t = Timelines::default();
        t.track("thr");
        assert!(t.begin_refetch("thr"));
        t.apply_truncate("thr", 3);
        assert!(!t.end_refetch("thr"), "a second run is due");
        assert!(t.end_refetch("thr"));
        // Without a fetch in flight nothing is owed.
        t.apply_truncate("thr", 1);
        assert!(t.begin_refetch("thr"));
        assert!(t.end_refetch("thr"));
    }

    #[test]
    fn truncation_marks_never_repeat_across_a_re_track() {
        let mut t = Timelines::default();
        assert_eq!(t.truncation_mark("thr"), None);
        t.track("thr");
        let opened = t.truncation_mark("thr").unwrap();
        t.track("thr"); // already open: unchanged
        assert_eq!(t.truncation_mark("thr"), Some(opened));
        t.apply_truncate("thr", 0);
        let first = t.truncation_mark("thr").unwrap();
        assert!(first > opened);
        // Dropped and opened again (no truncation in between): still a new mark.
        t.remove_thread("thr");
        t.track("thr");
        let again = t.truncation_mark("thr").unwrap();
        assert!(again > first);
        t.apply_truncate("thr", 0);
        assert!(t.truncation_mark("thr").unwrap() > again);
        // Other threads do not matter to this one's mark being different from before.
        t.apply_truncate("other", 0);
        assert!(t.truncation_mark("other").is_none());
    }

    #[test]
    fn a_page_for_a_thread_no_longer_open_is_not_kept() {
        let mut t = Timelines::default();
        t.track("thr");
        t.remove_thread("thr");
        let up = t.merge_page("thr", &[reply("a", 1, 1, "x")], false, true);
        assert_eq!(up, Update::default());
        assert!(!t.is_open("thr"));
        assert!(t.view("thr").is_empty());
    }

    #[test]
    fn truncate_drops_items_from_the_ordinal() {
        let mut t = Timelines::default();
        t.track("t1");
        for (n, o) in [("a", 1), ("b", 2), ("c", 3)] {
            t.apply_item(&reply(n, o, 1, n));
        }
        let u = t.apply_truncate("t1", 2);
        assert!(u.changed);
        assert_eq!(texts(&t), ["a"]);
        assert!(!t.apply_truncate("t1", 2).changed);
        assert!(!t.apply_truncate("other", 0).changed);
        assert!(t.remove_thread("t1"));
        assert!(!t.remove_thread("t1"));
    }

    #[test]
    fn a_page_drops_items_it_no_longer_lists_inside_its_range() {
        let mut t = Timelines::default();
        t.track("t1");
        for (n, o) in [("a", 1), ("b", 2), ("c", 3), ("d", 4)] {
            t.apply_item(&reply(n, o, 1, n));
        }
        // Page of 2..=3 with earlier items: "c" is gone, "a" (below) and "d" (above) stay.
        let page = [reply("b", 2, 1, "b"), reply("e", 3, 1, "e")];
        let u = t.merge_page("t1", &page, true, true);
        assert!(u.changed);
        assert_eq!(texts(&t), ["a", "b", "e", "d"]);
        // Without earlier items the range starts at 0: "a" goes too.
        t.merge_page("t1", &page, false, true);
        assert_eq!(texts(&t), ["b", "e", "d"]);
        // An empty page proves nothing.
        assert!(!t.merge_page("t1", &[], false, true).changed);
    }

    #[test]
    fn use_keeps_a_thread_from_being_evicted() {
        let mut t = Timelines::default();
        t.track("hot");
        for n in 0..MAX_OPEN - 1 {
            t.track(&format!("t{n}"));
        }
        t.apply_item(&{
            let mut i = reply("a", 1, 1, "x");
            i.thread_id = "hot".into();
            i
        });
        t.track("newcomer");
        assert!(t.open_ids().contains(&"hot".to_string()));
        assert!(!t.open_ids().contains(&"t0".to_string()));
    }

    /// Fetches that keep being asked for: spaced by 500 ms, three in a row at most.
    #[tokio::test(start_paused = true)]
    async fn refetches_are_spaced_and_capped() {
        let timelines = Mutex::new(Timelines::default());
        lock(&timelines).track("t1");
        let calls = Arc::new(AtomicUsize::new(0));
        let started = Instant::now();
        let stamps = Mutex::new(Vec::new());
        assert!(lock(&timelines).begin_refetch("t1"));
        let fetch = || {
            calls.fetch_add(1, SeqCst);
            lock(&stamps).push(started.elapsed());
            // Asked again while this one runs.
            lock(&timelines).begin_refetch("t1");
            async { Ok::<Page, ClientError>((vec![], false)) }
        };
        refetch_loop(&timelines, "t1", fetch, |_| {}).await;
        assert_eq!(calls.load(SeqCst), REFETCH_STREAK as usize);
        let stamps = lock(&stamps).clone();
        for w in stamps.windows(2) {
            assert!(w[1] - w[0] >= REFETCH_MIN_INTERVAL, "{stamps:?}");
        }
        // The cap holds until something applies, then fetches work again.
        assert!(lock(&timelines).begin_refetch("t1"));
        let before = calls.load(SeqCst);
        refetch_loop(
            &timelines,
            "t1",
            || {
                calls.fetch_add(1, SeqCst);
                async { Ok::<Page, ClientError>((vec![], false)) }
            },
            |_| {},
        )
        .await;
        assert_eq!(calls.load(SeqCst), before, "capped: no fetch");
        lock(&timelines).apply_item(&reply("a", 1, 1, "x"));
        assert!(lock(&timelines).begin_refetch("t1"));
        refetch_loop(
            &timelines,
            "t1",
            || {
                calls.fetch_add(1, SeqCst);
                async { Ok::<Page, ClientError>((vec![], false)) }
            },
            |_| {},
        )
        .await;
        assert_eq!(calls.load(SeqCst), before + 1);
    }

    /// The foreign `Logger` runs inside `tracing` events: none may fire under the timelines lock.
    #[tokio::test(start_paused = true)]
    async fn a_failed_reload_logs_after_the_timelines_lock_is_released() {
        use tracing_subscriber::layer::SubscriberExt;
        struct Probe {
            timelines: Arc<Mutex<Timelines>>,
            held: Arc<AtomicUsize>,
            seen: Arc<AtomicUsize>,
        }
        impl<S: tracing::Subscriber> tracing_subscriber::Layer<S> for Probe {
            fn on_event(
                &self,
                _: &tracing::Event<'_>,
                _: tracing_subscriber::layer::Context<'_, S>,
            ) {
                self.seen.fetch_add(1, SeqCst);
                if self.timelines.try_lock().is_err() {
                    self.held.fetch_add(1, SeqCst);
                }
            }
        }
        let timelines = Arc::new(Mutex::new(Timelines::default()));
        let (held, seen) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
        let probe = Probe {
            timelines: Arc::clone(&timelines),
            held: Arc::clone(&held),
            seen: Arc::clone(&seen),
        };
        let _default = tracing::subscriber::set_default(tracing_subscriber::registry().with(probe));
        lock(&timelines).track("t1");
        assert!(lock(&timelines).begin_refetch("t1"));
        refetch_loop(
            &timelines,
            "t1",
            || async {
                Err::<Page, ClientError>(ClientError::Network {
                    detail: "down".into(),
                })
            },
            |_| {},
        )
        .await;
        assert!(seen.load(SeqCst) >= 1, "the failure is logged");
        assert_eq!(held.load(SeqCst), 0, "logged while the lock was held");
    }

    #[test]
    fn describe_has_text_for_every_row_kind() {
        let todo = TurnItemKind::TodoList {
            items: vec![
                fondation_protocol::TodoEntry {
                    title: "a".into(),
                    status: "completed".into(),
                },
                fondation_protocol::TodoEntry {
                    title: "b".into(),
                    status: "pending".into(),
                },
            ],
        };
        assert_eq!(describe(&todo).text, "Todo list: 1/2 done");
        let sub = TurnItemKind::Subagent {
            subagent_id: "s1".into(),
            role: "reviewer".into(),
            child_thread_id: None,
            status: "running".into(),
            title: None,
            started_at_ms: None,
            ended_at_ms: None,
            pending_request_kind: None,
        };
        assert_eq!(describe(&sub).text, "Subagent reviewer (running)");
        let report = TurnItemKind::SubagentReport {
            child_thread_id: "c1".into(),
            title: "Check the tests".into(),
            outcome: "completed".into(),
            summary: "All pass.".into(),
        };
        assert_eq!(
            describe(&report).text,
            "Check the tests (completed): All pass."
        );
        let q = TurnItemKind::UserInputRequest {
            request_id: "q1".into(),
            prompt: "Which one?".into(),
            options: vec![],
            answer: None,
            answer_attachments: vec![],
            multi_select: false,
            questions: vec![],
            answers: Default::default(),
            dismissible: false,
        };
        let d = describe(&q);
        assert_eq!(d.text, "Which one?");
        assert_eq!(
            d.kind,
            TimelineKind::Question {
                request_id: "q1".into(),
                pending: true
            }
        );
    }
}
