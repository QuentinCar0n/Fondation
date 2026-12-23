//! Where the reader is (`TimelineFollowRule.swift`, `ThreadScrollPosition.swift`,
//! `ThreadScrollMemory.swift`): follow the end while a reply streams, and come back to the same row
//! after a crash.

use std::collections::HashMap;
use std::sync::{Mutex, PoisonError};

use serde::{Deserialize, Serialize};

/// A scroll view, in points.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct ScrollGeometry {
    pub offset: f64,
    /// Height of the content.
    pub height: f64,
    /// Height of the visible part.
    pub container: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct ScrollFollow {
    /// "Scroll to end" shows when false.
    pub follow: bool,
    /// Go back to the end now.
    pub repin: bool,
}

/// Points from the end within which the reader is at the end.
const AT_END: f64 = 60.0;

/// `TimelineFollowRule.next`, after each change of the scroll view. Only the reader moving up lets
/// go: growth below, and rows that settle their height, keep the end. `user_scrolling`: the reader
/// moves the view. After a message sent to this thread from this device, start again with
/// `following` true and go to the end.
#[uniffi::export]
pub fn timeline_follow(
    following: bool,
    old: ScrollGeometry,
    new: ScrollGeometry,
    user_scrolling: bool,
) -> ScrollFollow {
    let distance = (new.height - new.offset - new.container).max(0.0).round();
    let at_end = distance <= AT_END;
    let moved_up = new.offset.round() < old.offset.round() - 0.5;
    let shrank = new.height.round() < old.height.round() - 0.5;
    if !following || moved_up && !shrank && user_scrolling {
        return ScrollFollow {
            follow: at_end,
            repin: false,
        };
    }
    ScrollFollow {
        follow: true,
        repin: distance > 0.5,
    }
}

/// The row at the top of the screen of a thread.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct ThreadScrollPosition {
    pub thread_id: String,
    #[serde(rename = "baseURL")]
    pub base_url: String,
    /// `TimelineRow.id`.
    pub row_id: String,
    /// First item of the row and its ordinal: they find the row again when its id changed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub item_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ordinal: Option<u64>,
    /// Points from the top of the row to the top of the screen, positive once the row is partly
    /// above.
    pub offset: f64,
    /// At the end: nothing to restore.
    pub at_end: bool,
    pub saved_at_ms: i64,
}

impl ThreadScrollPosition {
    fn key(&self) -> String {
        key(&self.base_url, &self.thread_id)
    }

    /// Under one point of difference is the same place.
    fn same_place(&self, other: &Self) -> bool {
        self.row_id == other.row_id
            && self.at_end == other.at_end
            && (self.at_end || (self.offset - other.offset).abs() < 1.0)
    }
}

fn key(base_url: &str, thread_id: &str) -> String {
    format!("{base_url}\n{thread_id}")
}

/// Why a launch restores the last place.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ScrollRestoreTrigger {
    /// The last run crashed or was killed on screen.
    Crash,
    /// The last run went to the background shortly before: the system took its memory back.
    Evicted,
}

/// `last_clean_end_ms`: when the last run went to the background. `window_ms`: how long an app in
/// the background keeps its screen. None: a normal launch.
#[uniffi::export]
pub fn scroll_restore_trigger(
    unclean_exit: bool,
    last_clean_end_ms: Option<i64>,
    now_ms: i64,
    window_ms: i64,
) -> Option<ScrollRestoreTrigger> {
    if unclean_exit {
        return Some(ScrollRestoreTrigger::Crash);
    }
    let since = now_ms - last_clean_end_ms?;
    (0..=window_ms)
        .contains(&since)
        .then_some(ScrollRestoreTrigger::Evicted)
}

/// A row of the page on screen.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ScrollRow {
    pub id: String,
    pub item_ids: Vec<String>,
}

/// The page on screen while a place is restored.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ScrollRestorePage {
    pub rows: Vec<ScrollRow>,
    pub first_ordinal: Option<u64>,
    pub has_earlier: bool,
    /// The offline copy.
    pub from_cache: bool,
    pub waited_ms: i64,
    /// Earlier pages loaded so far.
    pub earlier_loads: u32,
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum ScrollRestorePlan {
    /// Put this row at the top, scrolled `offset` points past its top.
    Row { id: String, offset: f64 },
    /// The row is older than the page.
    LoadEarlier,
    /// Wait for the page of the daemon.
    Wait,
    /// Give up: the thread stays at its end.
    Bottom,
}

/// Earlier pages loaded at most to reach the row.
const MAX_EARLIER_LOADS: u32 = 5;
/// How long the offline copy is trusted to be replaced.
const LIVE_WAIT_MS: i64 = 4_000;

/// `ThreadScrollRestore.plan`, asked again after each step.
#[uniffi::export]
pub fn scroll_restore_plan(
    saved: ThreadScrollPosition,
    page: ScrollRestorePage,
) -> ScrollRestorePlan {
    if saved.at_end {
        return ScrollRestorePlan::Bottom;
    }
    let by_id = page.rows.iter().find(|r| r.id == saved.row_id);
    // The row may have been grouped otherwise: its item is still there, the offset is approximate.
    let row = by_id.or_else(|| {
        let item = saved.item_id.as_ref()?;
        page.rows.iter().find(|r| r.item_ids.contains(item))
    });
    if let Some(row) = row {
        return ScrollRestorePlan::Row {
            id: row.id.clone(),
            offset: saved.offset,
        };
    }
    if page.from_cache && page.waited_ms < LIVE_WAIT_MS {
        return ScrollRestorePlan::Wait;
    }
    let older = saved
        .ordinal
        .zip(page.first_ordinal)
        .is_some_and(|(o, f)| o < f);
    if page.has_earlier && older && page.earlier_loads < MAX_EARLIER_LOADS {
        ScrollRestorePlan::LoadEarlier
    } else {
        ScrollRestorePlan::Bottom
    }
}

#[derive(Default)]
struct Positions {
    stored: HashMap<String, ThreadScrollPosition>,
    pending: HashMap<String, ThreadScrollPosition>,
    /// Thread whose place waits to be restored, and until when.
    armed: Option<(String, i64)>,
}

/// Saved places, one per daemon and thread, 60 at most. The app keeps the JSON (key
/// `fondation.scrollPositions.v1`): it writes what `flush` returns, half a second after a `note`
/// that says so, and at once when it goes to the background.
#[derive(uniffi::Object)]
pub struct ThreadScrollPositions {
    state: Mutex<Positions>,
    max_entries: usize,
}

#[uniffi::export]
impl ThreadScrollPositions {
    /// `json`: what was kept, if anything. Unreadable: starts empty.
    #[uniffi::constructor]
    pub fn new(json: Option<String>) -> Self {
        Self::with_capacity(json.as_deref(), 60)
    }

    /// The memory of a computer (`ThreadScrollMemory`): 50 threads, key `fondation.threadScroll`. Arm
    /// the thread that was open when the last run ended badly; a clean quit arms nothing.
    #[uniffi::constructor]
    pub fn for_desktop(json: Option<String>) -> Self {
        Self::with_capacity(json.as_deref(), 50)
    }

    pub fn position(&self, thread_id: String, base_url: String) -> Option<ThreadScrollPosition> {
        self.with(|s| find(s, &key(&base_url, &thread_id)).cloned())
    }

    /// The screen moved. True: call `flush` in 500 ms, unless a call waits already.
    pub fn note(&self, position: ThreadScrollPosition, now_ms: i64) -> bool {
        self.with(|s| {
            // What the thread shows before the restore does not replace the place to restore.
            if is_armed(s, &position.thread_id, now_ms) {
                return false;
            }
            let key = position.key();
            if find(s, &key).is_some_and(|last| last.same_place(&position)) {
                return false;
            }
            s.pending.insert(key, position);
            true
        })
    }

    /// The JSON to write; none when nothing changed.
    pub fn flush(&self) -> Option<String> {
        self.with(|s| {
            if s.pending.is_empty() {
                return None;
            }
            let pending = std::mem::take(&mut s.pending);
            s.stored.extend(pending);
            while s.stored.len() > self.max_entries {
                let oldest = s.stored.iter().min_by_key(|(_, p)| p.saved_at_ms);
                let key = oldest.map(|(k, _)| k.clone())?;
                s.stored.remove(&key);
            }
            to_json(s)
        })
    }

    /// The thread is gone. Returns the JSON to write, if it was kept.
    pub fn forget(&self, thread_id: String, base_url: String) -> Option<String> {
        self.with(|s| {
            let key = key(&base_url, &thread_id);
            s.pending.remove(&key);
            s.stored.remove(&key)?;
            to_json(s)
        })
    }

    /// This launch reopens the thread: keep its place until `finish_restore`, 30 s at most.
    pub fn arm(&self, thread_id: String, now_ms: i64) {
        self.with(|s| s.armed = Some((thread_id, now_ms + 30_000)));
    }

    /// The place to restore, for the armed thread. At the end there is nothing to restore.
    pub fn restore_target(
        &self,
        thread_id: String,
        base_url: String,
        now_ms: i64,
    ) -> Option<ThreadScrollPosition> {
        self.with(|s| {
            if !is_armed(s, &thread_id, now_ms) {
                return None;
            }
            let found = find(s, &key(&base_url, &thread_id)).filter(|p| !p.at_end);
            let found = found.cloned();
            if found.is_none() {
                s.armed = None;
            }
            found
        })
    }

    /// The restore is done or given up: places are saved again.
    pub fn finish_restore(&self, thread_id: String) {
        self.with(|s| {
            s.armed.take_if(|(t, _)| *t == thread_id);
        });
    }
}

impl ThreadScrollPositions {
    pub(crate) fn with_capacity(json: Option<&str>, max_entries: usize) -> Self {
        let list: Vec<ThreadScrollPosition> = json
            .and_then(|j| serde_json::from_str(j).ok())
            .unwrap_or_default();
        let mut state = Positions::default();
        for p in list {
            let key = p.key();
            let newer = |held: &ThreadScrollPosition| held.saved_at_ms >= p.saved_at_ms;
            if !state.stored.get(&key).is_some_and(newer) {
                state.stored.insert(key, p);
            }
        }
        Self {
            state: Mutex::new(state),
            max_entries,
        }
    }

    fn with<T>(&self, f: impl FnOnce(&mut Positions) -> T) -> T {
        f(&mut self.state.lock().unwrap_or_else(PoisonError::into_inner))
    }

    #[cfg(test)]
    pub(crate) fn armed(&self, thread_id: &str, now_ms: i64) -> bool {
        self.with(|s| is_armed(s, thread_id, now_ms))
    }
}

fn find<'a>(s: &'a Positions, key: &str) -> Option<&'a ThreadScrollPosition> {
    s.pending.get(key).or_else(|| s.stored.get(key))
}

fn is_armed(s: &mut Positions, thread_id: &str, now_ms: i64) -> bool {
    s.armed
        .take_if(|(t, until)| t == thread_id && now_ms > *until);
    s.armed.as_ref().is_some_and(|(t, _)| t == thread_id)
}

fn to_json(s: &Positions) -> Option<String> {
    let mut list: Vec<&ThreadScrollPosition> = s.stored.values().collect();
    list.sort_by_key(|p| p.saved_at_ms);
    serde_json::to_string(&list).ok()
}
