//! Thread timelines: the page fetched by `open_thread`, then live `turn_item_upserted` events
//! and `stream_append` frames on top of it.
//!
//! Only opened threads are kept (at most `MAX_OPEN`, the least recently opened goes first).
//! A live frame for a thread that is not open is dropped. A frame the timeline cannot apply (an
//! append for an item it does not hold, or one that does not continue the text) marks the thread
//! for a page refetch: the page is the reconciliation point. A refetch never replaces an item
//! with an older version of itself (`updated_at_ms`), so an append that raced with the fetch
//! is not lost.
//!
//! Approvals: a timeline `ApprovalRequest` card announces itself once per `request_id`
//! (`ApprovalRequested`). The `extension.notice` sources `approval_request` / `approval_resolved`
//! are extension approvals: they belong to no thread and are no timeline cards, so they are not
//! announced here.

use std::collections::{HashMap, HashSet};

use fondation_protocol::{TimelinePage, TurnItem, TurnItemKind};

use crate::client::{ClientEvent, FondationClient, lock};
use crate::error::ClientError;
use crate::ffi_types::{TimelineItemView, TimelineKind, describe};

/// Timelines kept in memory.
const MAX_OPEN: usize = 32;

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
}

struct Entry {
    ordinal: u64,
    updated_at_ms: i64,
    kind: TimelineKind,
    text: String,
}

#[derive(Default)]
struct Thread {
    items: HashMap<String, Entry>,
    announced: HashSet<String>,
    touched: u64,
    refetching: bool,
    dirty: bool,
}

#[derive(Default)]
pub(crate) struct Timelines {
    threads: HashMap<String, Thread>,
    clock: u64,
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
    /// Stores `item` unless an equal or newer version is held. Returns whether it changed.
    fn put(&mut self, item: &TurnItem, announce: bool, out: &mut Update) {
        if self
            .items
            .get(&item.id)
            .is_some_and(|e| e.updated_at_ms > item.updated_at_ms)
        {
            return;
        }
        let (kind, text) = describe(&item.kind);
        let entry = Entry {
            ordinal: item.ordinal,
            updated_at_ms: item.updated_at_ms,
            kind,
            text,
        };
        let same = self.items.get(&item.id).is_some_and(|e| {
            e.ordinal == entry.ordinal && e.kind == entry.kind && e.text == entry.text
        });
        self.items.insert(item.id.clone(), entry);
        if !same {
            out.changed = true;
        }
        if let Some(request_id) = pending_approval(&item.kind)
            && self.announced.insert(request_id.to_string())
            && announce
        {
            out.approvals.push(request_id.to_string());
        }
    }
}

impl Timelines {
    pub fn clear(&mut self) {
        self.threads.clear();
    }

    /// Starts keeping `thread_id`. Returns whether it was new.
    pub fn track(&mut self, thread_id: &str) -> bool {
        self.clock += 1;
        let clock = self.clock;
        let new = !self.threads.contains_key(thread_id);
        self.threads
            .entry(thread_id.to_string())
            .or_default()
            .touched = clock;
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

    pub fn open_ids(&self) -> Vec<String> {
        self.threads.keys().cloned().collect()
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
                kind: e.kind.clone(),
                text: e.text.clone(),
            })
            .collect();
        items.sort_by(|a, b| (a.ordinal, &a.id).cmp(&(b.ordinal, &b.id)));
        items
    }

    /// A whole `turn_item_upserted`. Dropped when the thread is not open.
    pub fn apply_item(&mut self, item: &TurnItem) -> Update {
        let mut out = Update::default();
        if let Some(t) = self.threads.get_mut(&item.thread_id) {
            t.put(item, true, &mut out);
        }
        out
    }

    /// A `stream_append`: continues the text of an item held at exactly `offset` bytes.
    pub fn apply_append(&mut self, a: &Append) -> Update {
        let mut out = Update::default();
        let Some(t) = self.threads.get_mut(&a.thread_id) else {
            return out;
        };
        let Some(e) = t.items.get_mut(&a.item_id) else {
            out.refetch = true; // the snapshot this append continues is not here yet
            return out;
        };
        let have = e.text.len() as u64;
        if e.kind != TimelineKind::Assistant {
            out.refetch = true;
        } else if a.updated_at_ms < e.updated_at_ms || a.offset + a.text.len() as u64 <= have {
            // Older than what is held, or already included: nothing to add.
        } else if a.offset == have && have + a.text.len() as u64 == a.len {
            e.text.push_str(&a.text);
            e.updated_at_ms = a.updated_at_ms;
            out.changed = true;
        } else {
            out.refetch = true; // a gap, or a text that does not add up
        }
        out
    }

    /// Merges a fetched page. `announce`: whether new pending approvals are announced (a reload
    /// that catches up on missed frames) or only remembered (the user opening the thread).
    pub fn merge_page(&mut self, thread_id: &str, items: &[TurnItem], announce: bool) -> Update {
        let mut out = Update::default();
        if let Some(t) = self.threads.get_mut(thread_id) {
            for item in items {
                t.put(item, announce, &mut out);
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
    /// Loads the timeline of a thread and keeps it current from the stream.
    pub async fn open_thread(&self, thread_id: String) -> Result<(), ClientError> {
        let new = lock(&self.timelines).track(&thread_id);
        match self.fetch_page(&thread_id).await {
            Ok(page) => {
                lock(&self.timelines).merge_page(&thread_id, &page.items, false);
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

    /// The items of an opened thread in ordinal order (empty when it is not open).
    pub fn timeline(&self, thread_id: String) -> Vec<TimelineItemView> {
        lock(&self.timelines).view(&thread_id)
    }
}

impl FondationClient {
    async fn fetch_page(&self, thread_id: &str) -> Result<TimelinePage, ClientError> {
        if !valid_thread_id(thread_id) {
            return Err(ClientError::Server {
                code: 400,
                message: "invalid thread id".into(),
            });
        }
        let transport = lock(&self.transport)
            .clone()
            .ok_or_else(|| ClientError::Network {
                detail: "not attached".into(),
            })?;
        let path = format!("/api/threads/{thread_id}");
        self.authed(async move { transport.get_json(&path).await })
            .await
    }

    /// Stream task side: a whole item arrived.
    pub(crate) fn on_item(&self, item: &TurnItem, epoch: u64) {
        let update = lock(&self.timelines).apply_item(item);
        self.publish(&item.thread_id, update, epoch);
    }

    /// Stream task side: an append arrived.
    pub(crate) fn on_append(&self, append: &Append, epoch: u64) {
        let update = lock(&self.timelines).apply_append(append);
        self.publish(&append.thread_id, update, epoch);
    }

    /// Stream task side: a new connection started, frames may have been missed.
    pub(crate) fn refetch_open_threads(&self, epoch: u64) {
        let ids = lock(&self.timelines).open_ids();
        for id in ids {
            self.refetch(id, epoch);
        }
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
            self.refetch(thread_id.to_string(), epoch);
        }
    }

    /// Reloads a thread page in the background: one run per thread at a time, one more when
    /// asked again meanwhile. A failure is dropped; the next unusable frame asks again.
    fn refetch(&self, thread_id: String, epoch: u64) {
        let Some(rt) = self.runtime.as_ref() else {
            return;
        };
        if !lock(&self.timelines).begin_refetch(&thread_id) {
            return;
        }
        let weak = self.me.clone();
        rt.spawn(async move {
            loop {
                let Some(client) = weak.upgrade() else {
                    return;
                };
                let page = client.fetch_page(&thread_id).await;
                let (update, done) = {
                    let mut timelines = lock(&client.timelines);
                    match page {
                        Ok(page) => (
                            timelines.merge_page(&thread_id, &page.items, true),
                            timelines.end_refetch(&thread_id),
                        ),
                        Err(e) => {
                            timelines.abort_refetch(&thread_id);
                            tracing::warn!("thread reload failed: {e}");
                            return;
                        }
                    }
                };
                client.publish_reloaded(&thread_id, update, epoch);
                if done {
                    return;
                }
            }
        });
    }

    /// Like `publish`, without chaining another reload.
    fn publish_reloaded(&self, thread_id: &str, mut update: Update, epoch: u64) {
        update.refetch = false;
        self.publish(thread_id, update, epoch);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_protocol::ApprovalDecision;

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
        t.merge_page("t1", &[reply("b", 20, 1, "second")], false);
        assert_eq!(texts(&t), ["first", "second", "third"]);
    }

    #[test]
    fn a_stale_page_does_not_undo_newer_text() {
        let mut t = Timelines::default();
        t.track("t1");
        t.apply_item(&reply("a", 1, 1, "He"));
        t.apply_append(&append("a", 5, 2, "llo"));
        let u = t.merge_page("t1", &[reply("a", 1, 1, "He")], true);
        assert!(!u.changed);
        assert_eq!(texts(&t), ["Hello"]);
        let u = t.merge_page("t1", &[reply("a", 1, 9, "Hello world")], true);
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
            t.merge_page("t1", &[approval("i1", "r1", None)], true)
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
    fn opening_a_thread_remembers_pending_approvals_without_announcing() {
        let mut t = Timelines::default();
        t.track("t1");
        let u = t.merge_page("t1", &[approval("i1", "r1", None)], false);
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
}
