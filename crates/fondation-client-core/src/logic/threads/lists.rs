//! The lists of issues and pull requests (`ActivityListCache.swift`): the last answer shows at
//! once from the disk, a list already scrolled comes back as it was, and a detail read ahead is
//! used once.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, SystemTime};

use crate::logic::swift;

/// Older entries are not shown.
const MAX_AGE: Duration = Duration::from_secs(7 * 24 * 3600);
/// Life of a detail read ahead.
const DETAIL_TTL_MS: i64 = 45_000;

/// The raw answer of the machine: a field it adds later does not spoil the cache.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CachedList {
    pub json: String,
    /// When the machine gave it (Unix ms).
    pub saved_at_ms: i64,
}

/// A list kept for the session, with the number of rows it was asked for.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SessionList {
    pub json: String,
    pub limit: u32,
}

#[derive(uniffi::Object)]
pub struct ActivityLists {
    folder: PathBuf,
    session: Mutex<HashMap<String, SessionList>>,
    details: Mutex<HashMap<String, i64>>,
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|p| p.into_inner())
}

fn session_key(base_url: &str, kind: &str, state: &str) -> String {
    format!("{}|{kind}|{state}", base_url.to_lowercase())
}

impl ActivityLists {
    fn file(&self, base_url: &str, kind: &str, state: &str, limit: u32) -> PathBuf {
        let raw = format!("{}|{limit}", session_key(base_url, kind, state));
        let key: String = raw
            .chars()
            .map(|c| {
                if swift::is_letter(c) || swift::is_number(c) {
                    c
                } else {
                    '_'
                }
            })
            .collect();
        self.folder.join(format!("{key}.json"))
    }
}

#[uniffi::export]
impl ActivityLists {
    /// `cache_dir`: the folder of the app the system may clear.
    #[uniffi::constructor]
    pub fn new(cache_dir: String) -> Arc<Self> {
        Arc::new(ActivityLists {
            folder: PathBuf::from(cache_dir).join("activity-lists"),
            session: Mutex::default(),
            details: Mutex::default(),
        })
    }

    /// Keeps the first page of a list. Writes a file: call it off the UI thread.
    pub fn save(&self, base_url: String, kind: String, state: String, limit: u32, json: String) {
        let file = self.file(&base_url, &kind, &state, limit);
        let part = file.with_extension("part");
        let done = std::fs::create_dir_all(&self.folder)
            .and_then(|()| std::fs::write(&part, json))
            .and_then(|()| std::fs::rename(&part, &file));
        if let Err(e) = done {
            tracing::warn!("activity list not cached: {}", e.kind());
        }
    }

    /// The page kept less than 7 days ago, to show before the machine answers.
    pub fn load(
        &self,
        base_url: String,
        kind: String,
        state: String,
        limit: u32,
    ) -> Option<CachedList> {
        let file = self.file(&base_url, &kind, &state, limit);
        let saved = std::fs::metadata(&file).ok()?.modified().ok()?;
        // A date in the future (the clock moved back) counts as new.
        let age = SystemTime::now().duration_since(saved).unwrap_or_default();
        if age >= MAX_AGE {
            return None;
        }
        let json = std::fs::read_to_string(&file).ok()?;
        let at = saved.duration_since(SystemTime::UNIX_EPOCH).ok()?;
        serde_json::from_str::<serde::de::IgnoredAny>(&json).ok()?;
        Some(CachedList {
            json,
            saved_at_ms: at.as_millis() as i64,
        })
    }

    /// Keeps a list for the session, with every row the user scrolled to.
    pub fn remember(
        &self,
        base_url: String,
        kind: String,
        state: String,
        limit: u32,
        json: String,
    ) {
        lock(&self.session).insert(
            session_key(&base_url, &kind, &state),
            SessionList { json, limit },
        );
    }

    /// The list of the session, only when it covers more than `beyond` rows. Show it, then read
    /// the machine again.
    pub fn recall(
        &self,
        base_url: String,
        kind: String,
        state: String,
        beyond: u32,
    ) -> Option<SessionList> {
        lock(&self.session)
            .get(&session_key(&base_url, &kind, &state))
            .filter(|l| l.limit > beyond)
            .cloned()
    }

    /// The pointer is over a row: `true` means read its detail now and keep the request. `kind`
    /// tells issues from pull requests.
    pub fn should_prefetch(
        &self,
        kind: String,
        project_id: String,
        number: u64,
        now_ms: i64,
    ) -> bool {
        let mut d = lock(&self.details);
        let key = format!("{kind}|{project_id}#{number}");
        if d.get(&key).is_some_and(|at| now_ms - at < DETAIL_TTL_MS) {
            return false;
        }
        d.insert(key, now_ms);
        true
    }

    /// The row opens: `true` means use the request kept by `should_prefetch`. It serves once,
    /// and only for 45 s.
    pub fn take_prefetched(
        &self,
        kind: String,
        project_id: String,
        number: u64,
        now_ms: i64,
    ) -> bool {
        lock(&self.details)
            .remove(&format!("{kind}|{project_id}#{number}"))
            .is_some_and(|at| now_ms - at < DETAIL_TTL_MS)
    }

    /// After any change (close, merge): no detail read before it may show.
    pub fn clear_prefetched(&self) {
        lock(&self.details).clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lists() -> (tempfile::TempDir, Arc<ActivityLists>) {
        let dir = tempfile::tempdir().unwrap();
        let l = ActivityLists::new(dir.path().to_string_lossy().to_string());
        (dir, l)
    }
    const URL: &str = "http://Mac:7433";

    /// Written from `ActivityListCache`.
    #[test]
    fn the_first_page_comes_back_for_a_week() {
        let (_dir, l) = lists();
        let load = |limit| l.load(URL.into(), "issues".into(), "open".into(), limit);
        assert_eq!(load(50), None);
        l.save(
            URL.into(),
            "issues".into(),
            "open".into(),
            50,
            r#"{"items":[]}"#.into(),
        );
        assert_eq!(load(50).unwrap().json, r#"{"items":[]}"#);
        assert_eq!(load(100), None);
        let file = l.file(URL, "issues", "open", 50);
        assert_eq!(
            file.file_name().unwrap(),
            "http___mac_7433_issues_open_50.json"
        );
        let old = SystemTime::now() - MAX_AGE;
        std::fs::File::options()
            .write(true)
            .open(&file)
            .unwrap()
            .set_modified(old)
            .unwrap();
        assert_eq!(load(50), None);
        l.save(
            URL.into(),
            "issues".into(),
            "open".into(),
            50,
            "cut {".into(),
        );
        assert_eq!(load(50), None);
    }

    /// Written from `ActivityListSession`.
    #[test]
    fn a_scrolled_list_is_recalled_only_when_longer() {
        let (_dir, l) = lists();
        l.remember(URL.into(), "pulls".into(), "open".into(), 100, "[]".into());
        let recall = |beyond| l.recall(URL.to_lowercase(), "pulls".into(), "open".into(), beyond);
        assert_eq!(recall(50).unwrap().limit, 100);
        assert_eq!(recall(100), None);
    }

    /// Written from `ActivityDetailPrefetch`.
    #[test]
    fn a_detail_read_ahead_serves_once() {
        let (_dir, l) = lists();
        let ask = |now| l.should_prefetch("pull".into(), "p".into(), 7, now);
        let take = |now| l.take_prefetched("pull".into(), "p".into(), 7, now);
        assert!(ask(0) && !ask(44_999));
        assert!(take(44_999) && !take(44_999));
        assert!(ask(50_000) && ask(95_000));
        assert!(!take(140_000));
        ask(200_000);
        l.clear_prefetched();
        assert!(!take(200_001));
    }
}
