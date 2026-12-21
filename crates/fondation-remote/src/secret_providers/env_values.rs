//! Values of the provider variables, kept out of `kv_settings` (audit SEC2).
//!
//! A row of `provider-env.<instance>` (`[{id, name, value, secret?, plain?}]`) used to hold its
//! value in clear in SQLite, and `GET /api/kv/{key}` returned it to any admitted client. Now:
//!
//! - a value is written to a [`ValueStore`] (the login Keychain on macOS) and the row keeps only
//!   a reference, `"valueRef": "pe_<id>"`, with an empty `value`;
//! - a row the user marked as plain text (`"plain": true`: a path, a base URL) keeps its value
//!   in the row, as before;
//! - every read through the KV routes masks the stored values: [`MASK`] and `"stored": true`,
//!   never the value nor its reference ([`masked`]);
//! - a write that sends [`MASK`] back keeps the stored value of that row (same `id`, else same
//!   name); a new value replaces it; a removed row or a value cleared deletes it ([`prepare`]);
//! - the provider launch reads the real value from the store ([`super::provider_env`]);
//! - values written in clear by an older daemon move to the store once, at startup
//!   ([`migrate_clear_values`]).
//!
//! The store is the Keychain on macOS (service [`KEYCHAIN_SERVICE`], account = the reference).
//! Elsewhere, in tests, or with `FONDATION_PROVIDER_ENV_STORE=file`, it is the file
//! [`FILE_NAME`] in the data directory, mode 0600: Linux has no login Keychain, and tests must
//! never write to the user's.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde_json::{Map, Value};

/// What a read returns in place of a stored value.
pub const MASK: &str = "••••••••";
/// Prefix of the KV rows holding provider variables.
pub const KV_PREFIX: &str = "provider-env.";
/// Keychain service of the values (macOS).
pub const KEYCHAIN_SERVICE: &str = "com.ultra.fondation.provider-env";
/// Fallback store in the data directory (mode 0600).
pub const FILE_NAME: &str = "provider-env-values.json";
/// Row field holding the reference of a stored value.
const REF: &str = "valueRef";

pub trait ValueStore: Send + Sync {
    fn get(&self, reference: &str) -> Result<Option<String>, String>;
    fn set(&self, reference: &str, value: &str) -> Result<(), String>;
    fn delete(&self, reference: &str) -> Result<(), String>;
}

/// The store of the daemon whose data directory is `data_dir`.
pub fn store_for(data_dir: &Path) -> Box<dyn ValueStore> {
    #[cfg(all(target_os = "macos", not(test)))]
    {
        if std::env::var("FONDATION_PROVIDER_ENV_STORE").as_deref() != Ok("file") {
            return Box::new(Keychain);
        }
    }
    Box::new(FileStore::new(data_dir.join(FILE_NAME)))
}

/// Generic passwords of the login Keychain.
#[cfg(target_os = "macos")]
pub struct Keychain;

#[cfg(target_os = "macos")]
impl ValueStore for Keychain {
    fn get(&self, reference: &str) -> Result<Option<String>, String> {
        match security_framework::passwords::get_generic_password(KEYCHAIN_SERVICE, reference) {
            Ok(bytes) => Ok(Some(String::from_utf8_lossy(&bytes).into_owned())),
            // errSecItemNotFound
            Err(e) if e.code() == -25300 => Ok(None),
            Err(e) => Err(format!("keychain: {}", e.code())),
        }
    }
    fn set(&self, reference: &str, value: &str) -> Result<(), String> {
        security_framework::passwords::set_generic_password(
            KEYCHAIN_SERVICE,
            reference,
            value.as_bytes(),
        )
        .map_err(|e| format!("keychain: {}", e.code()))
    }
    fn delete(&self, reference: &str) -> Result<(), String> {
        match security_framework::passwords::delete_generic_password(KEYCHAIN_SERVICE, reference) {
            Ok(()) => Ok(()),
            Err(e) if e.code() == -25300 => Ok(()),
            Err(e) => Err(format!("keychain: {}", e.code())),
        }
    }
}

/// `{ "<reference>": "<value>" }` in one JSON file, mode 0600, replaced atomically.
pub struct FileStore {
    path: PathBuf,
}

/// One writer at a time in this process (read, change, replace).
static FILE_LOCK: parking_lot::Mutex<()> = parking_lot::Mutex::new(());

impl FileStore {
    pub fn new(path: PathBuf) -> Self {
        Self { path }
    }

    fn load(&self) -> Result<BTreeMap<String, String>, String> {
        match std::fs::read(&self.path) {
            Ok(bytes) => serde_json::from_slice(&bytes).map_err(|e| e.to_string()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(BTreeMap::new()),
            Err(e) => Err(e.to_string()),
        }
    }

    fn save(&self, all: &BTreeMap<String, String>) -> Result<(), String> {
        use std::io::Write;
        #[cfg(unix)]
        use std::os::unix::fs::OpenOptionsExt;
        let tmp = self
            .path
            .with_extension(format!("{}.tmp", std::process::id()));
        let body = serde_json::to_vec(all).map_err(|e| e.to_string())?;
        if cfg!(windows) {
            return fondation_platform::secret_file::write_private(&self.path, &body)
                .map_err(|e| e.to_string());
        }
        let written = (|| -> std::io::Result<()> {
            let mut opts = std::fs::OpenOptions::new();
            opts.write(true).create(true).truncate(true);
            #[cfg(unix)]
            opts.mode(0o600);
            let mut f = opts.open(&tmp)?;
            f.write_all(&body)?;
            f.sync_all()?;
            std::fs::rename(&tmp, &self.path)
        })();
        if written.is_err() {
            let _ = std::fs::remove_file(&tmp);
        }
        written.map_err(|e| e.to_string())
    }
}

impl ValueStore for FileStore {
    fn get(&self, reference: &str) -> Result<Option<String>, String> {
        let _g = FILE_LOCK.lock();
        Ok(self.load()?.remove(reference))
    }
    fn set(&self, reference: &str, value: &str) -> Result<(), String> {
        let _g = FILE_LOCK.lock();
        let mut all = self.load()?;
        all.insert(reference.to_string(), value.to_string());
        self.save(&all)
    }
    fn delete(&self, reference: &str) -> Result<(), String> {
        let _g = FILE_LOCK.lock();
        let mut all = self.load()?;
        if all.remove(reference).is_some() {
            self.save(&all)?;
        }
        Ok(())
    }
}

fn new_reference() -> String {
    format!("pe_{}", uuid::Uuid::now_v7().simple())
}

fn is_secret_ref(row: &Value) -> bool {
    row.get("secret").is_some_and(|s| s.is_object())
}

fn is_plain(row: &Value) -> bool {
    row.get("plain").and_then(Value::as_bool) == Some(true)
}

fn reference(row: &Value) -> Option<&str> {
    row.get(REF)
        .and_then(Value::as_str)
        .filter(|r| !r.is_empty())
}

fn clear_value(row: &Value) -> Option<&str> {
    row.get("value")
        .and_then(Value::as_str)
        .filter(|v| !v.is_empty())
}

/// What `GET /api/kv/{key}` returns: for a `provider-env.*` row, each stored value (and any
/// value still in clear that is not plain text) replaced by [`MASK`] with `"stored": true`.
/// Other keys are returned unchanged.
pub fn masked(key: &str, value: Value) -> Value {
    if !key.starts_with(KV_PREFIX) {
        return value;
    }
    let Value::Array(rows) = value else {
        return value;
    };
    Value::Array(
        rows.into_iter()
            .map(|mut row| {
                let hidden = reference(&row).is_some()
                    || (!is_plain(&row) && !is_secret_ref(&row) && clear_value(&row).is_some());
                if let Some(obj) = row.as_object_mut() {
                    obj.remove(REF);
                    obj.remove("stored");
                    if hidden {
                        obj.insert("value".into(), Value::String(MASK.into()));
                        obj.insert("stored".into(), Value::Bool(true));
                    }
                }
                row
            })
            .collect(),
    )
}

/// The previous row a sent row continues: same `id`, else same name.
fn previous<'a>(old: &'a [Value], row: &Value) -> Option<&'a Value> {
    let id = row
        .get("id")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty());
    if let Some(id) = id
        && let Some(found) = old
            .iter()
            .find(|o| o.get("id").and_then(Value::as_str) == Some(id))
    {
        return Some(found);
    }
    let name = row.get("name").and_then(Value::as_str)?;
    old.iter()
        .find(|o| o.get("name").and_then(Value::as_str) == Some(name))
}

/// Rows to store for a write of `provider-env.*`, and the references no longer used (to delete
/// once the rows are saved). Values go to `store`; the rows keep references only. An error
/// leaves the store as it was for the rows not yet handled and nothing is saved.
pub fn prepare(
    store: &dyn ValueStore,
    old: Option<&Value>,
    sent: Value,
) -> Result<(Value, Vec<String>), String> {
    let Value::Array(rows) = sent else {
        return Err("Provider variables must be a list.".into());
    };
    let old: Vec<Value> = old.and_then(Value::as_array).cloned().unwrap_or_default();
    let mut kept: Vec<String> = vec![];
    let mut out = Vec::with_capacity(rows.len());
    for row in rows {
        let Value::Object(mut obj) = row else {
            continue;
        };
        // Never trust a reference or a flag sent by a client.
        obj.remove(REF);
        obj.remove("stored");
        let row = Value::Object(obj.clone());
        let prev = previous(&old, &row);
        if is_secret_ref(&row) {
            obj.insert("value".into(), Value::String(String::new()));
            out.push(Value::Object(obj));
            continue;
        }
        let sent_value = row
            .get("value")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        let prev_ref = prev.and_then(reference).map(str::to_string);
        // MASK = "unchanged": the stored value stays (a clear one of an older daemon moves).
        let value = if sent_value == MASK {
            match (&prev_ref, prev.and_then(clear_value)) {
                (Some(r), _) => {
                    kept.push(r.clone());
                    set_ref(&mut obj, r);
                    out.push(Value::Object(obj));
                    continue;
                }
                (None, Some(clear)) => clear.to_string(),
                (None, None) => String::new(),
            }
        } else {
            sent_value
        };
        if value.is_empty() || is_plain(&row) {
            obj.insert("value".into(), Value::String(value));
            out.push(Value::Object(obj));
            continue;
        }
        let r = prev_ref.unwrap_or_else(new_reference);
        store.set(&r, &value)?;
        kept.push(r.clone());
        set_ref(&mut obj, &r);
        out.push(Value::Object(obj));
    }
    let dropped = old
        .iter()
        .filter_map(reference)
        .filter(|r| !kept.iter().any(|k| k == r))
        .map(str::to_string)
        .collect();
    Ok((Value::Array(out), dropped))
}

fn set_ref(obj: &mut Map<String, Value>, r: &str) {
    obj.insert("value".into(), Value::String(String::new()));
    obj.insert(REF.into(), Value::String(r.to_string()));
}

/// References held by a stored `provider-env.*` row (to delete with the row).
pub fn references(value: &Value) -> Vec<String> {
    value
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(reference)
        .map(str::to_string)
        .collect()
}

/// The value of a row for the agent's environment: the stored one, else the row's own.
pub fn resolve(store: &dyn ValueStore, row: &Value) -> Result<Option<String>, String> {
    match reference(row) {
        Some(r) => store.get(r)?.map(Some).ok_or_else(|| {
            "the stored value is missing (enter it again in Settings > Providers)".to_string()
        }),
        None => Ok(row.get("value").and_then(Value::as_str).map(str::to_string)),
    }
}

/// Moves values an older daemon wrote in clear (rows neither plain text nor secret references)
/// to `store`, row by row. Returns the rows to save, or `None` when nothing was in clear.
pub fn migrate_row(store: &dyn ValueStore, row: &Value) -> Result<Option<Value>, String> {
    let Some(rows) = row.as_array() else {
        return Ok(None);
    };
    let mut changed = false;
    let mut out = Vec::with_capacity(rows.len());
    for r in rows {
        let mut r = r.clone();
        if reference(&r).is_none()
            && !is_plain(&r)
            && !is_secret_ref(&r)
            && let Some(clear) = clear_value(&r).map(str::to_string)
            && let Some(obj) = r.as_object_mut()
        {
            let reference = new_reference();
            store.set(&reference, &clear)?;
            set_ref(obj, &reference);
            changed = true;
        }
        out.push(r);
    }
    Ok(changed.then_some(Value::Array(out)))
}

/// Startup pass of [`migrate_row`] over every `provider-env.*` row of the store.
pub fn migrate_clear_values(store: &fondation_store::FondationStore) {
    let values = store_for(store.data_dir());
    let rows = store.list_kv_prefix(KV_PREFIX).unwrap_or_default();
    for (key, row) in rows {
        match migrate_row(values.as_ref(), &row) {
            Ok(Some(next)) => match store.put_kv(&key, &next, crate::now_ms()) {
                Ok(()) => tracing::info!(key = %key, "provider_env_values_moved"),
                Err(e) => tracing::warn!(key = %key, error = %e, "provider_env_values_not_saved"),
            },
            Ok(None) => {}
            Err(e) => tracing::warn!(key = %key, error = %e, "provider_env_values_not_moved"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn file_store() -> (tempfile::TempDir, FileStore) {
        let dir = tempfile::tempdir().unwrap();
        let store = FileStore::new(dir.path().join(FILE_NAME));
        (dir, store)
    }

    #[test]
    fn a_new_value_is_stored_out_of_the_row_and_masked_on_read() {
        let (dir, store) = file_store();
        let (rows, dropped) = prepare(
            &store,
            None,
            json!([
                {"id": "a", "name": "API_KEY", "value": "sk-live-1"},
                {"id": "b", "name": "BASE_URL", "value": "https://x", "plain": true},
                {"id": "c", "name": "OP", "value": "", "secret": {"provider": "w", "reference": "op://x"}},
                {"id": "d", "name": "EMPTY", "value": ""}
            ]),
        )
        .unwrap();
        assert!(dropped.is_empty());
        let text = rows.to_string();
        assert!(!text.contains("sk-live-1"), "{text}");
        let r = rows[0][REF].as_str().unwrap().to_string();
        assert_eq!(store.get(&r).unwrap().as_deref(), Some("sk-live-1"));
        assert_eq!(rows[1]["value"], "https://x");
        assert!(rows[2].get(REF).is_none());

        let read = masked("provider-env.codex", rows.clone());
        assert_eq!(read[0]["value"], MASK);
        assert_eq!(read[0]["stored"], true);
        assert!(read[0].get(REF).is_none(), "the reference is not served");
        assert_eq!(read[1]["value"], "https://x");
        assert!(read[3].get("stored").is_none());
        assert!(!read.to_string().contains("sk-live-1"));

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(dir.path().join(FILE_NAME))
                .unwrap()
                .permissions()
                .mode();
            assert_eq!(mode & 0o777, 0o600);
        }
        #[cfg(windows)]
        assert!(fondation_platform::secret_file::is_private(&dir.path().join(FILE_NAME)).unwrap());
    }

    #[test]
    fn the_mask_keeps_a_value_a_new_one_replaces_it_and_removal_deletes_it() {
        let (_dir, store) = file_store();
        let (rows, _) = prepare(
            &store,
            None,
            json!([{"id": "a", "name": "API_KEY", "value": "v1"}, {"id": "b", "name": "OTHER", "value": "o1"}]),
        )
        .unwrap();
        let r = rows[0][REF].as_str().unwrap().to_string();
        let other = rows[1][REF].as_str().unwrap().to_string();

        // The app sends back what it read (masked), with a rename: the value follows the id.
        let sent = json!([{"id": "a", "name": "API_TOKEN", "value": MASK}, {"id": "b", "name": "OTHER", "value": MASK}]);
        let (rows, dropped) = prepare(&store, Some(&rows), sent).unwrap();
        assert!(dropped.is_empty());
        assert_eq!(rows[0][REF], r.as_str());
        assert_eq!(store.get(&r).unwrap().as_deref(), Some("v1"));

        // A new value replaces the stored one under the same reference.
        let sent = json!([{"id": "a", "name": "API_TOKEN", "value": "v2"}, {"id": "b", "name": "OTHER", "value": MASK}]);
        let (rows, _) = prepare(&store, Some(&rows), sent).unwrap();
        assert_eq!(rows[0][REF], r.as_str());
        assert_eq!(store.get(&r).unwrap().as_deref(), Some("v2"));

        // A removed row and a cleared value give their references back for deletion.
        let sent = json!([{"id": "a", "name": "API_TOKEN", "value": ""}]);
        let (rows, mut dropped) = prepare(&store, Some(&rows), sent).unwrap();
        dropped.sort();
        let mut expected = vec![r.clone(), other.clone()];
        expected.sort();
        assert_eq!(dropped, expected);
        assert!(rows[0].get(REF).is_none());
        assert_eq!(references(&rows), Vec::<String>::new());
    }

    #[test]
    fn a_client_cannot_point_a_row_at_another_reference() {
        let (_dir, store) = file_store();
        store.set("pe_other", "secret-of-another-row").unwrap();
        let (rows, _) = prepare(
            &store,
            None,
            json!([{"id": "x", "name": "STEAL", "value": MASK, "valueRef": "pe_other"}]),
        )
        .unwrap();
        assert!(rows[0].get(REF).is_none());
        assert_eq!(rows[0]["value"], "");
    }

    #[test]
    fn clear_values_of_an_older_daemon_move_once_and_resolve() {
        let (_dir, store) = file_store();
        let legacy = json!([
            {"name": "API_KEY", "value": "sk-old"},
            {"name": "CODEX_HOME", "value": "~/.codex", "plain": true},
            {"name": "OP", "value": "", "secret": {"provider": "w", "reference": "op://x"}}
        ]);
        // Before the move, a read already hides the clear value.
        assert_eq!(masked("provider-env.c", legacy.clone())[0]["value"], MASK);
        let moved = migrate_row(&store, &legacy).unwrap().unwrap();
        assert!(!moved.to_string().contains("sk-old"));
        assert_eq!(moved[1]["value"], "~/.codex");
        assert_eq!(
            resolve(&store, &moved[0]).unwrap().as_deref(),
            Some("sk-old")
        );
        assert!(migrate_row(&store, &moved).unwrap().is_none(), "once");
        // A MASK sent for a row still in clear moves its value too.
        let (rows, _) = prepare(
            &store,
            Some(&legacy),
            json!([{"name": "API_KEY", "value": MASK}]),
        )
        .unwrap();
        assert_eq!(
            resolve(&store, &rows[0]).unwrap().as_deref(),
            Some("sk-old")
        );
    }

    #[test]
    fn other_keys_are_not_masked() {
        let v = json!([{"name": "X", "value": "1"}]);
        assert_eq!(masked("provider-models.codex", v.clone()), v);
    }
}
