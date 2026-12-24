//! What the apps keep on the device: settings, the last known daemon settings, drafts and the
//! outboxes, in `<data_dir>/client-state.sqlite`.
//!
//! Unlike the offline cache, this file is the only copy of what it holds: a damaged file is set
//! aside under another name, never deleted. Everything is held in memory, so a read never waits
//! on the disk; a write goes to the disk before it returns.

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};

use rusqlite::{Connection, ErrorCode, params};
use serde_json::Value;

use super::settings::registry::{self, SettingStorage, SettingValue};

pub(crate) const FILE_NAME: &str = "client-state.sqlite";
/// Settings of this device.
pub(crate) const PREFS: &str = "prefs";

#[derive(Debug, thiserror::Error, PartialEq, uniffi::Error)]
pub enum StateError {
    /// The data folder cannot be used, or the disk refused a write. The value is not saved.
    #[error("cannot save on this device: {detail}")]
    Storage { detail: String },
    #[error("{key} is not a setting of the apps")]
    UnknownKey { key: String },
    /// The key lives on the machine or in the secure store: use their own calls.
    #[error("{key} is not kept in the device settings")]
    NotOnDevice { key: String },
    /// Another type than the registry's, or a value a closed choice does not list.
    #[error("{key} does not take this value")]
    InvalidValue { key: String },
}

impl From<rusqlite::Error> for StateError {
    fn from(e: rusqlite::Error) -> Self {
        // SQLite's text names tables and codes, never the values.
        StateError::Storage {
            detail: e.to_string(),
        }
    }
}

/// Told when a setting of this device changes, on the thread that changed it.
#[uniffi::export(with_foreign)]
pub trait SettingsListener: Send + Sync {
    fn on_setting_changed(&self, key: String);
}

type Buckets = HashMap<String, BTreeMap<String, Value>>;

struct Inner {
    conn: Connection,
    buckets: Buckets,
}

/// The device's own store. One per data folder.
#[derive(uniffi::Object)]
pub struct DeviceState {
    inner: Mutex<Inner>,
    listener: Mutex<Option<Arc<dyn SettingsListener>>>,
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|p| p.into_inner())
}

fn load(conn: &Connection) -> rusqlite::Result<Buckets> {
    conn.busy_timeout(std::time::Duration::from_secs(2))?;
    conn.pragma_update(None, "journal_mode", "WAL")?;
    // What is deleted leaves the file: messages, answers.
    conn.pragma_update(None, "secure_delete", "ON")?;
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS state (
            bucket TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL,
            PRIMARY KEY (bucket, key)) WITHOUT ROWID;",
    )?;
    let mut buckets = Buckets::new();
    let mut st = conn.prepare("SELECT bucket, key, value FROM state")?;
    let rows = st.query_map([], |r| {
        Ok((
            r.get::<_, String>(0)?,
            r.get::<_, String>(1)?,
            r.get::<_, String>(2)?,
        ))
    })?;
    for row in rows {
        let (bucket, key, raw) = row?;
        if let Ok(v) = serde_json::from_str(&raw) {
            buckets.entry(bucket).or_default().insert(key, v);
        }
    }
    Ok(buckets)
}

/// Moves a damaged database and its side files away; the user's drafts may still be read from it.
fn set_aside(path: &Path) {
    let stamp = crate::cache::now_ms();
    for suffix in ["", "-wal", "-shm"] {
        let from = PathBuf::from(format!("{}{suffix}", path.display()));
        let to = PathBuf::from(format!("{}.damaged-{stamp}{suffix}", path.display()));
        let _ = std::fs::rename(from, to);
    }
}

#[uniffi::export]
impl DeviceState {
    /// Opens the store of `data_dir` (the folder given to `FondationClient`). Does disk I/O.
    #[uniffi::constructor]
    pub fn open(data_dir: String) -> Result<Arc<Self>, StateError> {
        super::private_file::folder(Path::new(&data_dir)).map_err(|e| StateError::Storage {
            detail: e.kind().to_string(),
        })?;
        let path = Path::new(&data_dir).join(FILE_NAME);
        let open = || -> rusqlite::Result<Inner> {
            let conn = Connection::open(&path)?;
            let buckets = load(&conn)?;
            Ok(Inner { conn, buckets })
        };
        let inner = match open() {
            Err(e)
                if matches!(
                    e.sqlite_error_code(),
                    Some(ErrorCode::NotADatabase | ErrorCode::DatabaseCorrupt)
                ) =>
            {
                tracing::error!("device state is damaged: set aside, starting empty");
                set_aside(&path);
                open()?
            }
            other => other?,
        };
        Ok(Self::from_inner(inner))
    }

    /// The effective value of a device setting: what is stored, else the default of the
    /// registry. `None`: nothing stored and no default (the view keeps its own).
    pub fn setting(&self, key: String) -> Option<SettingValue> {
        self.stored(&key)
            .or_else(|| registry::find(&key)?.default_value())
    }

    /// Only what the user or the app saved: `None` when the key was never set, or holds a value
    /// this version does not know.
    pub fn stored_setting(&self, key: String) -> Option<SettingValue> {
        self.stored(&key)
    }

    /// Saves a device setting, checked against the registry.
    pub fn set_setting(&self, key: String, value: SettingValue) -> Result<(), StateError> {
        let entry =
            registry::find(&key).ok_or_else(|| StateError::UnknownKey { key: key.clone() })?;
        if !matches!(
            entry.storage(),
            SettingStorage::Preferences
                | SettingStorage::SharedWidgets
                | SettingStorage::Environment
        ) {
            return Err(StateError::NotOnDevice { key });
        }
        let json = value
            .to_json()
            .filter(|_| entry.accepts(&value))
            .ok_or_else(|| StateError::InvalidValue { key: key.clone() })?;
        self.set_pref(&key, json)
    }

    /// Back to the default.
    pub fn remove_setting(&self, key: String) -> Result<(), StateError> {
        self.remove_pref(&key)
    }

    /// Clears every `pref.` key: Settings > About > Reset on the desktop.
    pub fn reset_device_defaults(&self) -> Result<(), StateError> {
        for key in self.all(PREFS).into_keys() {
            if key.starts_with("pref.") {
                self.remove_pref(&key)?;
            }
        }
        Ok(())
    }

    /// One listener for the whole app; `None` removes it.
    pub fn set_settings_listener(&self, listener: Option<Arc<dyn SettingsListener>>) {
        *lock(&self.listener) = listener;
    }
}

impl DeviceState {
    fn from_inner(inner: Inner) -> Arc<Self> {
        Arc::new(DeviceState {
            inner: Mutex::new(inner),
            listener: Mutex::new(None),
        })
    }

    /// A store that ends with the process.
    pub fn in_memory() -> Arc<Self> {
        let conn = Connection::open_in_memory().expect("SQLite in memory");
        let buckets = load(&conn).expect("SQLite in memory");
        Self::from_inner(Inner { conn, buckets })
    }

    /// The disk takes `after` more writes to a bucket, then refuses them.
    #[cfg(test)]
    pub fn refuse_writes(&self, bucket: &str, after: u32) {
        let inner = lock(&self.inner);
        let mut sql = format!(
            "CREATE TEMP TABLE IF NOT EXISTS budget (bucket TEXT PRIMARY KEY, n INTEGER);
             INSERT OR REPLACE INTO budget VALUES ('{bucket}', {after});"
        );
        // A replaced row is an update: the insert that found it does not count.
        let new = "WHEN NOT EXISTS (SELECT 1 FROM main.state s
                     WHERE s.bucket = NEW.bucket AND s.key = NEW.key)";
        for (name, event, row, when) in [
            ("i", "INSERT", "NEW", new),
            ("u", "UPDATE", "NEW", ""),
            ("d", "DELETE", "OLD", ""),
        ] {
            sql += &format!(
                "CREATE TEMP TRIGGER IF NOT EXISTS refuse_{name} BEFORE {event} ON main.state {when} BEGIN
                   SELECT RAISE(ABORT, 'disk full') FROM budget
                     WHERE bucket = {row}.bucket AND n = 0;
                   UPDATE budget SET n = n - 1 WHERE bucket = {row}.bucket;
                 END;"
            );
        }
        inner.conn.execute_batch(&sql).unwrap();
    }

    fn stored(&self, key: &str) -> Option<SettingValue> {
        registry::find(key)?.read(&self.pref(key)?)
    }

    pub fn get(&self, bucket: &str, key: &str) -> Option<Value> {
        lock(&self.inner).buckets.get(bucket)?.get(key).cloned()
    }

    pub fn all(&self, bucket: &str) -> BTreeMap<String, Value> {
        lock(&self.inner)
            .buckets
            .get(bucket)
            .cloned()
            .unwrap_or_default()
    }

    /// Writes (`Some`) and deletes (`None`) together: all of them or none.
    pub fn write(
        &self,
        bucket: &str,
        changes: Vec<(String, Option<Value>)>,
    ) -> Result<(), StateError> {
        let mut inner = lock(&self.inner);
        let tx = inner.conn.transaction()?;
        for (key, value) in &changes {
            match value {
                Some(v) => tx.execute(
                    "INSERT INTO state (bucket, key, value) VALUES (?1, ?2, ?3)
                     ON CONFLICT (bucket, key) DO UPDATE SET value = excluded.value",
                    params![bucket, key, v.to_string()],
                )?,
                None => tx.execute(
                    "DELETE FROM state WHERE bucket = ?1 AND key = ?2",
                    params![bucket, key],
                )?,
            };
        }
        tx.commit()?;
        let map = inner.buckets.entry(bucket.to_string()).or_default();
        for (key, value) in changes {
            match value {
                Some(v) => map.insert(key, v),
                None => map.remove(&key),
            };
        }
        Ok(())
    }

    pub fn put(&self, bucket: &str, key: &str, value: Value) -> Result<(), StateError> {
        self.write(bucket, vec![(key.to_string(), Some(value))])
    }

    pub fn delete(&self, bucket: &str, key: &str) -> Result<(), StateError> {
        self.write(bucket, vec![(key.to_string(), None)])
    }

    /// `defaults.object(forKey:)`.
    pub fn pref(&self, key: &str) -> Option<Value> {
        self.get(PREFS, key)
    }

    /// `defaults.set(_:forKey:)`: tells the listener when the value changed.
    pub fn set_pref(&self, key: &str, value: Value) -> Result<(), StateError> {
        if self.pref(key).as_ref() == Some(&value) {
            return Ok(());
        }
        self.put(PREFS, key, value)?;
        self.changed(key);
        Ok(())
    }

    /// `defaults.removeObject(forKey:)`.
    pub fn remove_pref(&self, key: &str) -> Result<(), StateError> {
        if self.pref(key).is_none() {
            return Ok(());
        }
        self.delete(PREFS, key)?;
        self.changed(key);
        Ok(())
    }

    fn changed(&self, key: &str) {
        let listener = lock(&self.listener).clone();
        if let Some(l) = listener {
            l.on_setting_changed(key.to_string());
        }
    }

    /// `defaults.string(forKey:)`.
    pub fn pref_str(&self, key: &str) -> Option<String> {
        Some(self.pref(key)?.as_str()?.to_string())
    }

    /// `defaults.object(forKey:) as? Bool`.
    pub fn pref_bool(&self, key: &str) -> Option<bool> {
        super::swift::as_bool(&self.pref(key)?)
    }

    /// `(defaults.object(forKey:) as? NSNumber)?.doubleValue`.
    pub fn pref_f64(&self, key: &str) -> Option<f64> {
        match self.pref(key)? {
            Value::Bool(b) => Some(f64::from(u8::from(b))),
            v => v.as_f64(),
        }
    }

    /// `defaults.object(forKey:) as? Int`.
    pub fn pref_int(&self, key: &str) -> Option<i64> {
        super::swift::as_int(&self.pref(key)?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn settings_survive_a_restart_and_fall_back_to_the_registry() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().to_string_lossy().to_string();
        let key = "pref.diff.colors".to_string();
        {
            let s = DeviceState::open(path.clone()).unwrap();
            assert_eq!(
                s.setting(key.clone()),
                Some(SettingValue::text("red-green"))
            );
            assert_eq!(s.stored_setting(key.clone()), None);
            s.set_setting(key.clone(), SettingValue::text("blue-orange"))
                .unwrap();
        }
        let s = DeviceState::open(path).unwrap();
        assert_eq!(
            s.setting(key.clone()),
            Some(SettingValue::text("blue-orange"))
        );
        s.remove_setting(key.clone()).unwrap();
        assert_eq!(s.setting(key), Some(SettingValue::text("red-green")));
    }

    #[test]
    fn the_registry_guards_the_writes() {
        let s = DeviceState::in_memory();
        let set = |k: &str, v| s.set_setting(k.into(), v);
        assert!(matches!(
            set("nope", SettingValue::bool(true)),
            Err(StateError::UnknownKey { .. })
        ));
        assert!(matches!(
            set("provider-order", SettingValue::Json { value: "[]".into() }),
            Err(StateError::NotOnDevice { .. })
        ));
        assert!(matches!(
            set("readAloud.openai.apiKey", SettingValue::text("x")),
            Err(StateError::NotOnDevice { .. })
        ));
        assert!(matches!(
            set("pref.diff.colors", SettingValue::text("pink")),
            Err(StateError::InvalidValue { .. })
        ));
        assert!(matches!(
            set("pref.diff.hideWhitespace", SettingValue::text("yes")),
            Err(StateError::InvalidValue { .. })
        ));
        assert!(
            set(
                "fondation.unread",
                SettingValue::Json {
                    value: "[\"t1\"]".into()
                }
            )
            .is_ok()
        );
    }

    #[test]
    fn a_damaged_file_is_set_aside_not_deleted() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join(FILE_NAME), b"not a database, but my drafts").unwrap();
        let s = DeviceState::open(dir.path().to_string_lossy().to_string()).unwrap();
        s.put("x", "k", json!(1)).unwrap();
        let kept = std::fs::read_dir(dir.path())
            .unwrap()
            .flatten()
            .any(|f| f.file_name().to_string_lossy().contains(".damaged-"));
        assert!(kept);
    }

    #[test]
    fn the_listener_hears_changes_only() {
        struct L(Mutex<Vec<String>>);
        impl SettingsListener for L {
            fn on_setting_changed(&self, key: String) {
                lock(&self.0).push(key);
            }
        }
        let l = Arc::new(L(Mutex::new(vec![])));
        let s = DeviceState::in_memory();
        s.set_settings_listener(Some(l.clone()));
        let k = "pref.nav.prs".to_string();
        s.set_setting(k.clone(), SettingValue::bool(false)).unwrap();
        s.set_setting(k.clone(), SettingValue::bool(false)).unwrap();
        s.reset_device_defaults().unwrap();
        assert_eq!(*lock(&l.0), [k.clone(), k]);
    }
}
