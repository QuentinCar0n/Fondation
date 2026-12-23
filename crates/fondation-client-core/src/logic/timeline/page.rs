//! Windows of a thread (`FondationAPI+TimelineGaps.swift`, `FondationAPI+StreamApply.swift`): how a
//! page joins the items already here, and which requests load the rest.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Arc;

use super::item::{Item, Page};

/// Items of a thread, in the order of their ordinals.
#[derive(Debug, Default)]
pub(crate) struct Window {
    pub items: Vec<Arc<Item>>,
    pub has_earlier: bool,
    pub gap_before_ordinal: Option<u64>,
    pub total_items: u64,
}

impl Window {
    /// The recent page came again (`keepingNewerItems`, then `keepingOlderWindows`): an item the
    /// stream updated since stays, so do the items above the page and the older windows.
    /// `from_cache`: what is here is the offline copy, it has nothing newer.
    pub fn refresh(&mut self, page: Page, from_cache: bool) {
        let old = std::mem::take(&mut self.items);
        let mut items: Vec<Arc<Item>> = page.items.into_iter().map(Arc::new).collect();
        self.total_items = page.total_items;
        self.has_earlier = page.has_earlier;
        self.gap_before_ordinal = page.gap_before_ordinal;
        if !from_cache {
            let tail = old.len().saturating_sub(items.len() + 8);
            let mine: HashMap<&str, &Arc<Item>> =
                old[tail..].iter().map(|i| (i.id.as_str(), i)).collect();
            for i in &mut items {
                if let Some(newer) = mine.get(i.id.as_str())
                    && newer.updated_at_ms > i.updated_at_ms
                {
                    *i = (*newer).clone();
                }
            }
            if let Some(last) = items.last().map(|i| i.ordinal) {
                let listed: HashSet<String> = items.iter().map(|i| i.id.clone()).collect();
                let above = old
                    .iter()
                    .filter(|i| i.ordinal > last && !listed.contains(&i.id));
                items.extend(above.cloned());
                items.sort_by_key(|i| i.ordinal);
                let top = items.last().map_or(0, |i| i.ordinal);
                self.total_items = self.total_items.max(top);
            }
        }
        if let Some(first) = items.first().map(|i| i.ordinal) {
            let older = old.into_iter().filter(|i| i.ordinal < first);
            let mut older: Vec<Arc<Item>> = older.collect();
            if !older.is_empty() {
                older.append(&mut items);
                items = older;
                self.starts_at(items[0].ordinal);
            }
        }
        self.items = items;
    }

    fn starts_at(&mut self, first: u64) {
        self.has_earlier = first > 1;
        self.gap_before_ordinal = (first > 1).then_some(first);
    }

    /// An earlier window joins (`mergingEarlier`): what is shown wins, the stream may have updated
    /// it, and the earliest window says whether there is more.
    pub fn merge_earlier(&mut self, page: Page) {
        let ids: HashSet<&str> = self.items.iter().map(|i| i.id.as_str()).collect();
        let ordinals: HashSet<u64> = self.items.iter().map(|i| i.ordinal).collect();
        let fetched_first = page.items.first().map_or(u64::MAX, |i| i.ordinal);
        let shown_first = self.items.first().map_or(u64::MAX, |i| i.ordinal);
        let added = page
            .items
            .into_iter()
            .filter(|i| !ids.contains(i.id.as_str()) && !ordinals.contains(&i.ordinal));
        let mut items: Vec<Arc<Item>> = added.map(Arc::new).collect();
        items.append(&mut self.items);
        items.sort_by_key(|i| i.ordinal);
        self.items = items;
        if fetched_first <= shown_first {
            self.has_earlier = page.has_earlier;
            self.gap_before_ordinal = page.gap_before_ordinal;
        }
        self.total_items = self.total_items.max(page.total_items);
    }

    /// A window around a far message, or skipped turns (`merge`): the new items win.
    pub fn merge_window(&mut self, page: Page) {
        let old = std::mem::take(&mut self.items);
        let new = page.items.into_iter().map(Arc::new);
        let by_ordinal: BTreeMap<u64, Arc<Item>> =
            old.into_iter().chain(new).map(|i| (i.ordinal, i)).collect();
        self.items = by_ordinal.into_values().collect();
        self.starts_at(self.items.first().map_or(1, |i| i.ordinal));
    }

    /// An item of the stream: replaces its older version, or takes its place in the order.
    pub fn upsert(&mut self, item: Item) -> bool {
        let held = self.items.iter().rposition(|i| i.id == item.id);
        if let Some(at) = held {
            if self.items[at].updated_at_ms > item.updated_at_ms {
                return false;
            }
            if self.items[at].ordinal == item.ordinal {
                self.items[at] = Arc::new(item);
                return true;
            }
            self.items.remove(at);
        } else {
            self.total_items = self.total_items.max(item.ordinal);
        }
        let after = self.items.iter().rposition(|i| i.ordinal <= item.ordinal);
        self.items
            .insert(after.map_or(0, |at| at + 1), Arc::new(item));
        true
    }

    /// "Edit from here" went through: the message and what follows leave at once.
    pub fn truncate(&mut self, ordinal: u64, removed: u64) {
        self.items.retain(|i| i.ordinal < ordinal);
        self.total_items = self.total_items.saturating_sub(removed);
    }
}

/// Which part of a thread to load.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TimelineLoad {
    /// The page the daemon chooses, at the end.
    Recent,
    /// The page before this ordinal (`TimelineUpdate.first_ordinal`).
    Earlier { before: u64 },
    /// Around a message far above.
    Around { ordinal: u64 },
    /// "Load skipped turns" of a `TimelineGap`, 200 at most.
    Skipped { after: u64, before: u64 },
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineLoadRequest {
    pub path: String,
    pub before_ordinal: Option<u64>,
    pub limit: Option<u64>,
}

/// `GET` of a part of a thread. The answer goes to `TimelineModel.load` with the same `load`.
#[uniffi::export]
pub fn timeline_load_request(thread_id: String, load: TimelineLoad) -> TimelineLoadRequest {
    let (before_ordinal, limit) = match load {
        TimelineLoad::Recent => (None, None),
        TimelineLoad::Earlier { before } => (Some(before), Some(80)),
        TimelineLoad::Around { ordinal } => (Some(ordinal + 20 / 2 + 1), Some(20)),
        TimelineLoad::Skipped { after, before } => {
            let missing = before.saturating_sub(after).saturating_sub(1);
            (Some(before), Some(missing.min(200)))
        }
    };
    TimelineLoadRequest {
        path: format!("/api/threads/{thread_id}"),
        before_ordinal,
        limit,
    }
}

/// Limits the apps use with the daemon and keep on the device.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineLimits {
    pub earlier_page: u32,
    /// Items read ahead for each of the `preloaded_threads` most recent threads.
    pub preload_page: u32,
    pub preloaded_threads: u32,
    pub around_window: u32,
    pub skipped_page: u32,
    /// Active threads after the 1000 of the shell, per page, and pages at most.
    pub threads_page: u32,
    pub threads_pages: u32,
    /// Offline copies: items per thread, threads per daemon.
    pub cached_items: u32,
    pub cached_threads: u32,
    pub threads_in_memory: u32,
}

#[uniffi::export]
pub fn timeline_limits() -> TimelineLimits {
    TimelineLimits {
        earlier_page: 80,
        preload_page: 60,
        preloaded_threads: 8,
        around_window: 20,
        skipped_page: 200,
        threads_page: 500,
        threads_pages: 100,
        cached_items: 120,
        cached_threads: 80,
        threads_in_memory: 24,
    }
}

/// "Edit from here": what goes to the daemon. The text and the files of the message go back to the
/// composer from the message itself; a refusal (409 a turn runs, 422) changes nothing.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct EditFromHereRequest {
    pub path: String,
    pub body_json: String,
    pub timeout_ms: u32,
}

#[uniffi::export]
pub fn edit_from_here_request(
    thread_id: String,
    ordinal: u64,
    revert_files: bool,
) -> EditFromHereRequest {
    let body = serde_json::json!({ "ordinal": ordinal, "revert_files": revert_files });
    EditFromHereRequest {
        path: format!("/api/threads/{thread_id}/edit-from-here"),
        body_json: body.to_string(),
        timeout_ms: 30_000,
    }
}

/// The answer of the daemon to "Edit from here".
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Deserialize, uniffi::Record)]
#[serde(default)]
pub struct EditFromHereResult {
    pub checkpoint_id: Option<String>,
    pub text: Option<String>,
    pub attachments: Vec<super::item::TimelineAsset>,
    /// Load the diff again.
    pub reverted: bool,
    /// Call `TimelineModel.truncate` with the ordinal of the message and `removed_items`.
    pub truncated: bool,
    pub removed_items: u64,
}

#[uniffi::export]
pub fn edit_from_here_result(status: u16, body: String) -> Option<EditFromHereResult> {
    if !(200..300).contains(&status) {
        return None;
    }
    serde_json::from_str(&body).ok()
}
