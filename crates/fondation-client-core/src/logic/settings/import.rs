//! Import of settings from another app (`SettingsImport.swift`): reading the plan of the daemon,
//! and the one-time apply of the client preferences it publishes, with undo.

use serde_json::{Map, Value};

use crate::logic::settings::registry::{self, SettingStorage};
use crate::logic::state::{DeviceState, StateError};
use crate::logic::swift;

/// `/api/kv` key written by the import only.
pub const CLIENT_PREFS_KEY: &str = "import.source.clientPrefs";
const APPLIED: &str = "fondation.settingsImport.appliedId";
const BACKUP: &str = "fondation.settingsImport.backup";
/// Mark of a key that did not exist before the import: an undo removes it.
const ABSENT: &str = "__fondation_absent__";

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ImportEntry {
    /// Row in the plan.
    pub id: u32,
    pub source: String,
    pub source_key: String,
    pub source_value: String,
    /// `kv`, `mac_pref`, `ios_pref`, `provider`, `project` or `none`.
    pub target: String,
    pub key: String,
    pub value: String,
    pub current: String,
    /// `apply`, `unchanged`, `client`, `delegated`, `skipped`, `ui_state` or `no_equivalent`.
    pub status: String,
    pub note: String,
    /// The JSON of `value`, for a client preference.
    pub raw_value_json: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ImportPlan {
    pub import_id: String,
    pub dry_run: bool,
    pub applied: i64,
    pub backup_file: Option<String>,
    pub source_dir: String,
    pub entries: Vec<ImportEntry>,
}

/// What a row shows for a JSON value.
fn display(v: Option<&Value>) -> String {
    match v {
        None | Some(Value::Null) => String::new(),
        Some(Value::String(s)) => s.clone(),
        // `serde_json` keeps object keys sorted (no `preserve_order`), as the Swift code asks.
        Some(v @ (Value::Object(_) | Value::Array(_))) => v.to_string().replace('/', "\\/"),
        Some(Value::Number(n)) => match n.as_f64() {
            // `NSNumber.stringValue`: 65.0 is "65".
            Some(f) if n.is_f64() && f.fract() == 0.0 && f.abs() < 1e15 => format!("{f:.0}"),
            _ => n.to_string(),
        },
        Some(v) => v.to_string(),
    }
}

/// The answer of `POST /api/import/settings`; reads the field names of older daemons too.
#[uniffi::export]
pub fn import_plan(body: String) -> Option<ImportPlan> {
    let o = swift::json_object(&body)?;
    let rows: Vec<&Map<String, Value>> = o
        .get("entries")?
        .as_array()?
        .iter()
        .map(Value::as_object)
        .collect::<Option<_>>()?;
    let text = |r: &Map<String, Value>, k: &str, d: &str| swift::str_of(r, k).unwrap_or(d).into();
    let entries = rows
        .into_iter()
        .enumerate()
        .map(|(i, r)| ImportEntry {
            id: i as u32,
            source: text(r, "source", ""),
            source_key: r
                .get("source_key")
                .or_else(|| r.get("t3_key"))
                .and_then(Value::as_str)
                .unwrap_or_default()
                .into(),
            source_value: display(r.get("source_value").or_else(|| r.get("t3_value"))),
            target: text(r, "target", "none"),
            key: text(r, "key", ""),
            value: display(r.get("value")),
            current: display(r.get("current")),
            status: text(r, "status", ""),
            note: text(r, "note", ""),
            raw_value_json: r.get("value").map(Value::to_string),
        })
        .collect();
    Some(ImportPlan {
        import_id: text(&o, "import_id", ""),
        dry_run: o.get("dry_run").and_then(swift::as_bool).unwrap_or(true),
        applied: o.get("applied").and_then(swift::as_int).unwrap_or(0),
        backup_file: swift::str_of(&o, "backup_file").map(Into::into),
        source_dir: o
            .get("source_dir")
            .or_else(|| o.get("t3_dir"))
            .and_then(Value::as_str)
            .unwrap_or_default()
            .into(),
        entries,
    })
}

#[uniffi::export]
pub fn import_plan_count(plan: &ImportPlan, status: String) -> u32 {
    plan.entries.iter().filter(|e| e.status == status).count() as u32
}

/// How many machine values `POST /api/import/settings/undo` restored; `None`: not readable.
#[uniffi::export]
pub fn import_undo_count(body: String) -> Option<u32> {
    let o = swift::json_object(&body)?;
    Some(
        o.get("restored")
            .and_then(Value::as_array)
            .map_or(0, Vec::len) as u32,
    )
}

/// Moves what older versions saved under other keys; a value under a current key wins.
fn migrate_legacy_keys(d: &DeviceState) -> Result<(), StateError> {
    for (old, new) in [
        ("fondation.t3import.appliedId", APPLIED),
        ("fondation.t3import.backup", BACKUP),
    ] {
        if let Some(v) = d.pref(old) {
            if d.pref(new).is_none() {
                d.set_pref(new, v)?;
            }
            d.remove_pref(old)?;
        }
    }
    Ok(())
}

/// Numbers compare by value: 65 and 65.0 are the same preference.
fn same(a: &Value, b: &Value) -> bool {
    a == b || matches!((a.as_f64(), b.as_f64()), (Some(x), Some(y)) if x == y)
}

/// Applies the machine's `import.source.clientPrefs` once per import, or undoes the last one.
/// `platform`: `mac` for the desktop apps, `ios` for the phones. Answers how many preferences
/// were written or restored.
#[uniffi::export]
pub fn apply_imported_prefs(
    state: &DeviceState,
    payload: String,
    platform: String,
) -> Result<u32, StateError> {
    migrate_legacy_keys(state)?;
    let Some(o) = swift::json_object(&payload) else {
        return Ok(0);
    };
    match swift::str_of(&o, "import_id").filter(|id| !id.is_empty()) {
        Some(id) if state.pref_str(APPLIED).as_deref() != Some(id) => {
            apply(state, &o, id, &platform)
        }
        _ => Ok(0),
    }
}

fn apply(
    d: &DeviceState,
    o: &Map<String, Value>,
    id: &str,
    platform: &str,
) -> Result<u32, StateError> {
    let mut backup = match d.pref(BACKUP) {
        Some(Value::Object(b)) => b,
        _ => Map::new(),
    };
    let mut n = 0;
    if o.get("undo").and_then(swift::as_bool) == Some(true) {
        for (k, v) in backup {
            if v.as_str() == Some(ABSENT) {
                d.remove_pref(&k)?;
            } else {
                d.set_pref(&k, v)?;
            }
            n += 1;
        }
        d.remove_pref(BACKUP)?;
    } else {
        for (k, v) in o
            .get(platform)
            .and_then(Value::as_object)
            .into_iter()
            .flatten()
        {
            if !may_import(k) {
                continue;
            }
            let cur = d.pref(k);
            if v.is_null() || cur.as_ref().is_some_and(|c| same(c, v)) {
                continue;
            }
            if !backup.contains_key(k) {
                backup.insert(k.clone(), cur.unwrap_or_else(|| ABSENT.into()));
                // The backup first: a write cut in the middle can still be undone.
                d.set_pref(BACKUP, Value::Object(backup.clone()))?;
            }
            d.set_pref(k, v.clone())?;
            n += 1;
        }
        d.set_pref(BACKUP, Value::Object(backup))?;
    }
    d.set_pref(APPLIED, id.into())?;
    Ok(n)
}

/// The machine chooses the keys: only the settings a user sees are taken, never what the core or
/// the apps keep for themselves (a sign-in under way, the machine in use, a backup).
fn may_import(key: &str) -> bool {
    const MOBILE: [&str; 2] = [
        "fondation.mobile.boringSidebar",
        "fondation.mobile.favoriteModels",
    ];
    let known = registry::find(key);
    known.is_some_and(|e| e.storage() == SettingStorage::Preferences)
        && (key.starts_with("pref.") || MOBILE.contains(&key))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// The machine names the keys: what the core keeps for itself is out of its reach.
    #[test]
    fn only_settings_of_the_apps_are_imported() {
        let d = DeviceState::in_memory();
        let payload = json!({"import_id": "i", "mac": {
            "pref.labs.boringSidebar": true, "fondation.account.pendingSignIn": "other",
            "fondation.settingsImport.backup": {}, "nobody.knows": 1}});
        assert_eq!(
            apply_imported_prefs(&d, payload.to_string(), "mac".into()).unwrap(),
            1
        );
        assert_eq!(d.pref("fondation.account.pendingSignIn"), None);
        assert_eq!(d.pref("nobody.knows"), None);
    }

    #[test]
    fn applies_once_with_backup_and_undo_restores() {
        let d = DeviceState::in_memory();
        d.set_pref("pref.labs.boringSidebar", false.into()).unwrap();
        let payload = |id: &str| {
            json!({"import_id": id, "undo": false, "ios": {"x": 1},
                "mac": {"pref.labs.boringSidebar": true, "pref.appearance.glassOpacity": 65, "n": null}})
            .to_string()
        };
        let run = |p: String| apply_imported_prefs(&d, p, "mac".into()).unwrap();
        assert_eq!(run(payload("import-1")), 2);
        assert_eq!(d.pref_bool("pref.labs.boringSidebar"), Some(true));
        assert_eq!(d.pref_int("pref.appearance.glassOpacity"), Some(65));
        assert_eq!((d.pref("x"), d.pref("n")), (None, None));
        // The same import again is skipped; another one with the same values writes nothing.
        d.set_pref("pref.appearance.glassOpacity", 70.into())
            .unwrap();
        assert_eq!(run(payload("import-1")), 0);
        d.set_pref("pref.appearance.glassOpacity", 65.into())
            .unwrap();
        assert_eq!(run(payload("import-2")), 0);
        assert_eq!(
            run(json!({"import_id": "undo-3", "undo": true}).to_string()),
            2
        );
        assert_eq!(d.pref_bool("pref.labs.boringSidebar"), Some(false));
        assert_eq!(d.pref("pref.appearance.glassOpacity"), None);
        assert_eq!(d.pref_str(APPLIED).as_deref(), Some("undo-3"));
        assert_eq!(run("{}".into()), 0);
    }

    const ROW: &str = r#""target":"kv","key":"settings.autoPullDefault","value":true,"current":null,"status":"apply","note":"""#;

    #[test]
    fn decodes_plan() {
        let p = import_plan(format!(
            r#"{{"source_dir":"/x","import_id":"import-9","dry_run":true,"applied":0,"entries":[{{"source":"settings.json","source_key":"defaultAutoPull","source_value":true,{ROW}}}]}}"#
        ))
        .unwrap();
        assert_eq!(p.source_dir, "/x");
        assert_eq!(p.entries[0].source_key, "defaultAutoPull");
        assert_eq!(p.entries[0].source_value, "true");
        assert_eq!(import_plan_count(&p, "apply".into()), 1);
    }

    #[test]
    fn decodes_plan_from_an_older_daemon() {
        let p = import_plan(format!(
            r#"{{"t3_dir":"/x","import_id":"t3-9","dry_run":true,"applied":0,"entries":[{{"source":"settings.json","t3_key":"defaultAutoPull","t3_value":true,{ROW}}}]}}"#
        ))
        .unwrap();
        assert_eq!((p.entries.len(), p.source_dir.as_str()), (1, "/x"));
        assert_eq!(p.entries[0].source_key, "defaultAutoPull");
        assert_eq!(p.entries[0].value, "true");
        assert_eq!(p.entries[0].current, "");
        assert_eq!(p.entries[0].raw_value_json.as_deref(), Some("true"));
        assert_eq!(import_plan_count(&p, "apply".into()), 1);
    }

    #[test]
    fn values_display_as_text() {
        let show = |v: Value| display(Some(&v));
        assert_eq!(show(json!("a/b")), "a/b");
        assert_eq!(show(json!(65.0)), "65");
        assert_eq!(show(json!(1.5)), "1.5");
        assert_eq!(
            show(json!({"b": [1, "x"], "a": null})),
            r#"{"a":null,"b":[1,"x"]}"#
        );
        assert_eq!(import_undo_count(r#"{"restored":[1,2]}"#.into()), Some(2));
        assert_eq!(import_undo_count("{}".into()), Some(0));
        assert_eq!(import_undo_count("x".into()), None);
    }

    #[test]
    fn legacy_keys_move_once_and_current_keys_win() {
        let d = DeviceState::in_memory();
        d.set_pref("fondation.t3import.appliedId", "old-id".into())
            .unwrap();
        d.set_pref("fondation.t3import.backup", json!({"k": 1}))
            .unwrap();
        d.set_pref(BACKUP, json!({"k": 2})).unwrap();
        migrate_legacy_keys(&d).unwrap();
        assert_eq!(d.pref_str(APPLIED).as_deref(), Some("old-id"));
        assert_eq!(d.pref(BACKUP), Some(json!({"k": 2})));
        assert_eq!(d.pref("fondation.t3import.appliedId"), None);
        assert_eq!(d.pref("fondation.t3import.backup"), None);
    }
}
