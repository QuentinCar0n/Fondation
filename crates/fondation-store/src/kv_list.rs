//! A list kept under one KV key that never loses what this version cannot read.
//!
//! Reading such a list with a default on failure is a trap: the list looks empty, and the next
//! save writes the short list over the full one. Here an entry that cannot be read is put back
//! by every save, and a list that cannot be read at all is not written over.

use std::sync::Arc;

use parking_lot::Mutex;
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::Value;

use crate::{FondationStore, StoreError};

enum Unread {
    /// Stored entries that did not decode, as they are.
    Entries(Vec<Value>),
    /// The list itself: the read failed, or the value is no list.
    Whole,
}

/// See the module text. The caller keeps the entries it can read.
pub struct KvList {
    store: Option<Arc<FondationStore>>,
    key: &'static str,
    unread: Mutex<Unread>,
}

impl KvList {
    /// The list of `key` and the entries that can be read. The rest is logged once, by count.
    pub fn open<T: DeserializeOwned>(
        store: Option<Arc<FondationStore>>,
        key: &'static str,
    ) -> (Self, Vec<T>) {
        let mut entries = Vec::new();
        let mut kept = Vec::new();
        let stored = store.as_ref().map_or(Ok(None), |s| s.get_kv(key));
        let unread = match stored {
            Ok(None) => Unread::Entries(kept),
            Ok(Some(Value::Array(list))) => {
                for v in list {
                    match T::deserialize(&v) {
                        Ok(entry) => entries.push(entry),
                        Err(_) => kept.push(v),
                    }
                }
                if !kept.is_empty() {
                    tracing::warn!(key, count = kept.len(), "stored_entries_unreadable");
                }
                Unread::Entries(kept)
            }
            // Never the decode error: it can quote the stored text.
            Ok(Some(_)) | Err(_) => {
                tracing::error!(key, "stored_list_unreadable");
                Unread::Whole
            }
        };
        let list = Self {
            store,
            key,
            unread: Mutex::new(unread),
        };
        (list, entries)
    }

    /// Whether [`KvList::save`] writes: false when the stored list could not be read.
    pub fn writable(&self) -> bool {
        !matches!(*self.unread.lock(), Unread::Whole)
    }

    /// Saves `entries` and puts back the ones that could not be read. A list that could not be
    /// read stays as it is: `Ok(false)`.
    pub fn save<T: Serialize>(&self, entries: &[T], now_ms: i64) -> Result<bool, StoreError> {
        let unread = self.unread.lock();
        let Unread::Entries(kept) = &*unread else {
            return Ok(false);
        };
        let mut list = entries
            .iter()
            .map(serde_json::to_value)
            .collect::<Result<Vec<_>, _>>()?;
        list.extend(kept.iter().cloned());
        self.put(list, now_ms)?;
        Ok(true)
    }

    /// Saves `entries` alone: the user asked to forget, and nobody can tell what the entries
    /// that could not be read say.
    pub fn replace<T: Serialize>(&self, entries: &[T], now_ms: i64) -> Result<(), StoreError> {
        let mut unread = self.unread.lock();
        let list = entries
            .iter()
            .map(serde_json::to_value)
            .collect::<Result<Vec<_>, _>>()?;
        self.put(list, now_ms)?;
        *unread = Unread::Entries(Vec::new());
        Ok(())
    }

    /// Lets go of the unread entries whose `field` is `value`: saved again, or deleted by name.
    /// Returns whether there was one.
    pub fn forget_unread(&self, field: &str, value: &str) -> bool {
        match &mut *self.unread.lock() {
            Unread::Entries(kept) => {
                let before = kept.len();
                kept.retain(|e| e.get(field).and_then(Value::as_str) != Some(value));
                kept.len() < before
            }
            Unread::Whole => false,
        }
    }

    fn put(&self, list: Vec<Value>, now_ms: i64) -> Result<(), StoreError> {
        match &self.store {
            Some(s) => s.put_kv(self.key, &Value::Array(list), now_ms),
            None => Ok(()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const KEY: &str = "test.list";

    fn open(stored: Option<Value>) -> (Arc<FondationStore>, KvList, Vec<u32>, tempfile::TempDir) {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(FondationStore::open(dir.path()).unwrap());
        if let Some(v) = stored {
            store.put_kv(KEY, &v, 1).unwrap();
        }
        let (list, entries) = KvList::open(Some(Arc::clone(&store)), KEY);
        (store, list, entries, dir)
    }

    #[test]
    fn unread_entries_come_back_with_every_save() {
        let (store, list, entries, _dir) = open(Some(json!([1, { "id": "a" }, 2, { "id": "b" }])));
        assert_eq!(entries, [1, 2]);
        assert!(list.save(&[3], 2).unwrap());
        let now = || store.get_kv(KEY).unwrap().unwrap();
        assert_eq!(now(), json!([3, { "id": "a" }, { "id": "b" }]));
        assert!(list.forget_unread("id", "a") && !list.forget_unread("id", "a"));
        list.save(&[3], 3).unwrap();
        assert_eq!(now(), json!([3, { "id": "b" }]));
        list.replace(&[4], 4).unwrap();
        list.save(&[4], 5).unwrap();
        assert_eq!(now(), json!([4]));
    }

    #[test]
    fn a_list_that_cannot_be_read_is_not_written_over() {
        let (store, list, entries, _dir) = open(Some(json!({ "v": 2 })));
        assert!(entries.is_empty() && !list.writable());
        assert!(!list.save(&[1], 2).unwrap());
        assert_eq!(store.get_kv(KEY).unwrap(), Some(json!({ "v": 2 })));
        list.replace(&[1], 3).unwrap();
        assert!(list.writable());
        assert_eq!(store.get_kv(KEY).unwrap(), Some(json!([1])));
    }

    #[test]
    fn a_new_list_and_no_store_are_plain() {
        let (store, list, entries, _dir) = open(None);
        assert!(entries.is_empty() && list.writable());
        list.save(&[1], 1).unwrap();
        assert_eq!(store.get_kv(KEY).unwrap(), Some(json!([1])));
        let (list, entries) = KvList::open::<u32>(None, KEY);
        assert!(entries.is_empty() && list.save(&[1], 1).unwrap());
    }
}
