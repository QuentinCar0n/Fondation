//! Search index rebuild off the boot path (plan task 1.9, audit C9).
//!
//! A missing or outdated `search_index` is refilled from SQLite. [`FondationStore::open`] does
//! it before returning; the daemon opens with [`FondationStore::open_deferring_search`], binds
//! its listener, then runs [`FondationStore::rebuild_search_if_pending`] on the blocking pool.
//! Until it ends, search answers from the part already indexed.

use std::path::Path;

use crate::{FondationStore, StoreError};

impl FondationStore {
    /// Opens the store without filling a missing or rebuilt search index.
    pub fn open_deferring_search(data_dir: &Path) -> Result<Self, StoreError> {
        Self::open_with(data_dir, false)
    }

    /// True while the search index still has to be (or is being) refilled from SQLite.
    pub fn search_rebuilding(&self) -> bool {
        self.search.lock().rebuilt
    }

    /// Refills the search index when the open left it pending. Returns whether it ran.
    pub fn rebuild_search_if_pending(&self) -> Result<bool, StoreError> {
        if !self.search_rebuilding() {
            return Ok(false);
        }
        self.reindex_all_search()?;
        Ok(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn store_with_history(dir: &Path) {
        // Thread `t1` holds a user message "alpha".
        drop(crate::tests::seeded_store(dir));
        fs::remove_dir_all(dir.join("search_index")).unwrap();
    }

    #[test]
    fn deferred_open_leaves_the_rebuild_pending() {
        let dir = tempfile::tempdir().unwrap();
        store_with_history(dir.path());
        let store = FondationStore::open_deferring_search(dir.path()).unwrap();
        assert!(store.search_rebuilding());
        assert!(store.search("alpha", 10).unwrap().is_empty());
        assert!(store.rebuild_search_if_pending().unwrap());
        assert!(!store.search_rebuilding());
        assert!(!store.search("alpha", 10).unwrap().is_empty());
        assert!(!store.rebuild_search_if_pending().unwrap());
    }

    #[test]
    fn plain_open_still_rebuilds_before_returning() {
        let dir = tempfile::tempdir().unwrap();
        store_with_history(dir.path());
        let store = FondationStore::open(dir.path()).unwrap();
        assert!(!store.search_rebuilding());
        assert!(!store.search("alpha", 10).unwrap().is_empty());
    }
}
