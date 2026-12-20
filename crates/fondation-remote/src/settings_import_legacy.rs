//! Names earlier versions of the settings import used: the KV keys it wrote, and the source
//! app's `settings.json` read by the provider and usage pages.

use std::path::Path;

use fondation_store::FondationStore;
use serde_json::Value;

use crate::settings_import::{BACKUP_KEY, CLIENT_PREFS_KEY, LAST_KEY, LEGACY_USERDATA_DIR};

/// KV keys earlier versions wrote, with the key that replaces each.
const LEGACY_KEYS: [(&str, &str); 3] = [
    ("import.t3.backup", BACKUP_KEY),
    ("import.t3.last", LAST_KEY),
    ("import.t3.clientPrefs", CLIENT_PREFS_KEY),
];

/// Moves the KV keys of earlier versions to their current names, once: a current key already
/// set wins, and the legacy key is deleted either way. Returns how many keys were moved.
pub fn migrate_legacy_keys(store: &FondationStore, now_ms: i64) -> usize {
    let mut moved = 0;
    for (legacy, current) in LEGACY_KEYS {
        let Ok(Some(v)) = store.get_kv(legacy) else {
            continue;
        };
        if matches!(store.get_kv(current), Ok(None)) && store.put_kv(current, &v, now_ms).is_ok() {
            moved += 1;
        }
        if let Err(e) = store.delete_kv(legacy) {
            tracing::warn!(key = legacy, error = %e, "settings_import_legacy_key_delete_failed");
        }
    }
    moved
}

/// `settings.json` of the source app under `home`, when it exists and parses.
pub fn read_legacy_settings(home: &Path) -> Option<Value> {
    let text =
        std::fs::read_to_string(home.join(LEGACY_USERDATA_DIR).join("settings.json")).ok()?;
    serde_json::from_str(&text).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn legacy_keys_move_once_and_current_keys_win() {
        let dir = tempfile::tempdir().unwrap();
        let s = FondationStore::open(dir.path()).unwrap();
        s.put_kv("import.t3.backup", &json!({"kv": {"a": 1}}), 1)
            .unwrap();
        s.put_kv("import.t3.last", &json!({"id": "old"}), 1)
            .unwrap();
        s.put_kv(LAST_KEY, &json!({"id": "new"}), 1).unwrap();
        assert_eq!(migrate_legacy_keys(&s, 2), 1);
        assert_eq!(s.get_kv(BACKUP_KEY).unwrap(), Some(json!({"kv": {"a": 1}})));
        assert_eq!(s.get_kv(LAST_KEY).unwrap(), Some(json!({"id": "new"})));
        assert_eq!(s.get_kv("import.t3.backup").unwrap(), None);
        assert_eq!(s.get_kv("import.t3.last").unwrap(), None);
        assert_eq!(migrate_legacy_keys(&s, 3), 0);
    }
}
