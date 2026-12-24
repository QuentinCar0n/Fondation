//! Read state of the threads, kept on this device as the Apple apps keep it: nothing of it is on
//! the daemon.
//!
//! - iPhone (`MobileThreadVisits`): the `last_seq` seen at the last visit. A thread is unread when
//!   its `last_seq` moved past it (never visited: 0). The list shows it as "Done", and only for
//!   a thread whose turn is complete. "Mark unread" forgets the visit.
//! - Mac (`ThreadSnoozeStore.unread`): a mark set by hand ("Mark as Unread"), removed when the
//!   thread is opened. It is the blue dot, whatever the activity.
//!
//! Both are given (`ThreadView::unread`, `ThreadView::marked_unread`); the screen picks its own.
//! The file is `thread-visits.json` in the client's folder, by environment id: thread ids and
//! numbers, no content. A file that cannot be read starts empty.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Mutex;

use serde::{Deserialize, Serialize};

use crate::client::{ClientEvent, FondationClient, lock};
use crate::ffi_types::ThreadView;

const FILE_NAME: &str = "thread-visits.json";
/// Threads remembered per environment, the last changed first.
const MAX_THREADS: usize = 5000;

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
struct Visit {
    seq: u64,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    marked: bool,
    /// Order of the changes, to forget the oldest.
    at: u64,
}

type Threads = HashMap<String, Visit>;

#[derive(Default)]
pub(crate) struct Visits {
    path: Option<PathBuf>,
    environments: Mutex<HashMap<String, Threads>>,
}

impl Visits {
    pub fn open(dir: &str) -> Self {
        let path = PathBuf::from(dir).join(FILE_NAME);
        let environments = std::fs::read(&path)
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default();
        Self {
            path: Some(path),
            environments: Mutex::new(environments),
        }
    }

    /// `(unread, marked)` of a thread whose activity is at `last_seq`.
    pub fn of(&self, env: &str, thread_id: &str, last_seq: u64) -> (bool, bool) {
        let all = lock(&self.environments);
        let visit = all.get(env).and_then(|t| t.get(thread_id));
        (
            last_seq > visit.map_or(0, |v| v.seq),
            visit.is_some_and(|v| v.marked),
        )
    }

    pub fn apply<'a>(&self, env: &str, threads: impl Iterator<Item = &'a mut ThreadView>) {
        for t in threads {
            (t.unread, t.marked_unread) = self.of(env, &t.id, t.last_seq);
        }
    }

    /// Returns whether something changed.
    fn set(&self, env: &str, thread_id: &str, seq: u64, marked: bool) -> bool {
        let mut all = lock(&self.environments);
        let threads = all.entry(env.to_string()).or_default();
        let old = threads.get(thread_id);
        if old.is_some_and(|v| v.seq == seq && v.marked == marked) {
            return false;
        }
        let at = threads.values().map(|v| v.at).max().unwrap_or(0) + 1;
        threads.insert(thread_id.to_string(), Visit { seq, marked, at });
        if threads.len() > MAX_THREADS
            && let Some(oldest) = threads
                .iter()
                .min_by_key(|(_, v)| v.at)
                .map(|(id, _)| id.clone())
        {
            threads.remove(&oldest);
        }
        self.save(&all);
        true
    }

    /// Forgets an environment (its pairing is gone).
    pub fn forget(&self, env: &str) {
        let mut all = lock(&self.environments);
        if all.remove(env).is_some() {
            self.save(&all);
        }
    }

    /// Forgets every environment but these.
    pub fn keep_only(&self, envs: &[String]) {
        let mut all = lock(&self.environments);
        let before = all.len();
        all.retain(|env, _| envs.contains(env));
        if all.len() != before {
            self.save(&all);
        }
    }

    /// Replaces the file whole. A failed write costs a mark at the next start, no more.
    fn save(&self, all: &HashMap<String, Threads>) {
        let Some(path) = &self.path else { return };
        let write = || -> std::io::Result<()> {
            if let Some(dir) = path.parent() {
                std::fs::create_dir_all(dir)?;
            }
            crate::logic::private_file::replace(path, &serde_json::to_vec(all)?)
        };
        if let Err(e) = write() {
            tracing::warn!("thread visits not saved: {:?}", e.kind());
        }
    }
}

#[uniffi::export]
impl FondationClient {
    /// The user sees the thread now: it is read up to its present activity and loses its unread
    /// mark. Call it when the thread is shown, and again when activity comes while it is.
    /// `ShellChanged` follows when that changes a list. Writes a small file.
    pub fn mark_thread_visited(&self, thread_id: String) {
        let seen = self.known_seq(&thread_id).unwrap_or(0);
        self.set_visit(&thread_id, seen, false);
    }

    /// "Mark unread".
    pub fn mark_thread_unread(&self, thread_id: String) {
        self.set_visit(&thread_id, 0, true);
    }

    /// `ThreadView::unread` for a thread the app read by itself (a settled or archived list from
    /// `request`): whether activity came after the last visit.
    pub fn is_thread_unread(&self, thread_id: String, last_seq: u64) -> bool {
        self.visits.of(&self.visit_env(), &thread_id, last_seq).0
    }
}

impl FondationClient {
    fn set_visit(&self, thread_id: &str, seq: u64, marked: bool) {
        if self.visits.set(&self.visit_env(), thread_id, seq, marked) {
            self.emit(ClientEvent::ShellChanged);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_visit_reads_up_to_its_seq_and_a_mark_stays_until_the_next() {
        let d = tempfile::tempdir().unwrap();
        let dir = d.path().join("client").to_string_lossy().into_owned();
        let v = Visits::open(&dir);
        assert_eq!(v.of("e", "t", 0), (false, false), "no activity");
        assert_eq!(v.of("e", "t", 5), (true, false), "never visited");
        assert!(v.set("e", "t", 5, false));
        assert!(!v.set("e", "t", 5, false), "nothing new");
        assert_eq!(v.of("e", "t", 5), (false, false));
        assert_eq!(v.of("e", "t", 6), (true, false));
        assert_eq!(v.of("other", "t", 5), (true, false), "per environment");
        v.set("e", "t", 0, true);
        // Kept across a restart of the app.
        let v = Visits::open(&dir);
        assert_eq!(v.of("e", "t", 5), (true, true));
        v.forget("e");
        assert_eq!(Visits::open(&dir).of("e", "t", 5), (true, false));
    }

    #[test]
    fn a_damaged_file_starts_empty_and_the_oldest_visits_go() {
        let d = tempfile::tempdir().unwrap();
        std::fs::write(d.path().join(FILE_NAME), "{oops").unwrap();
        let mut v = Visits::open(&d.path().to_string_lossy());
        assert_eq!(v.of("e", "t", 1), (true, false));
        v.path = None;
        for n in 0..=MAX_THREADS {
            v.set("e", &format!("t{n}"), 1, false);
        }
        assert_eq!(v.of("e", "t0", 1), (true, false));
        assert_eq!(v.of("e", &format!("t{MAX_THREADS}"), 1), (false, false));
    }
}
