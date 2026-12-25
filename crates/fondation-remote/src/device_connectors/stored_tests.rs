//! What the hub keeps in the store survives an entry, or a whole list, it cannot read.

use super::vault_backend::VAULT_MEMORY_ENV;
use super::*;

const LATER: &str = "from a later version";

fn store() -> (Arc<FondationStore>, tempfile::TempDir) {
    let dir = tempfile::tempdir().unwrap();
    (Arc::new(FondationStore::open(dir.path()).unwrap()), dir)
}

fn hub_on(store: &Arc<FondationStore>) -> Hub {
    Hub::new(
        Some(Arc::clone(store)),
        Box::new(MemoryVault::default()),
        Timeouts::default(),
    )
}

fn stored(store: &FondationStore, key: &str) -> Value {
    store.get_kv(key).unwrap().unwrap()
}

fn thread(id: &str) -> ThreadCtx {
    ThreadCtx {
        id: Some(id.into()),
        title: None,
    }
}

fn mac(id: &str) -> DeviceRecord {
    DeviceRecord {
        device_id: id.into(),
        name: "Mac".into(),
        platform: "macos".into(),
        connectors: vec![],
        last_seen_ms: 0,
    }
}

fn names(v: &Value) -> Vec<&str> {
    v.as_array()
        .unwrap()
        .iter()
        .filter_map(|e| e["name"].as_str())
        .collect()
}

/// The names of the saved secrets are kept nowhere else: the Keychain does not list them.
#[test]
fn a_vault_entry_this_version_cannot_read_is_never_erased() {
    let (s, _dir) = store();
    let unread = json!({ "name": "LATER_KEY", "created_ms": LATER, "updated_ms": 1 });
    let list = json!([
        { "name": "GITHUB_TOKEN", "created_ms": 1, "updated_ms": 1 },
        unread,
    ]);
    s.put_kv(KV_VAULT, &list, 1).unwrap();
    let h = hub_on(&s);
    assert_eq!(h.vault_list().len(), 1, "the entry it can read is there");

    assert!(!h.vault_delete("NO_SUCH_KEY").unwrap());
    assert_eq!(stored(&s, KV_VAULT), list, "nothing to delete: no write");

    h.vault_put("NEW_KEY", "fake", "").unwrap();
    assert!(h.vault_delete("GITHUB_TOKEN").unwrap());
    let after = stored(&s, KV_VAULT);
    assert_eq!(names(&after), ["NEW_KEY", "LATER_KEY"]);
    assert_eq!(after[1], unread, "kept as it was");

    // Saving that name again, or deleting it, is about that entry.
    h.vault_put("LATER_KEY", "fake", "").unwrap();
    assert_eq!(names(&stored(&s, KV_VAULT)), ["LATER_KEY", "NEW_KEY"]);
}

#[test]
fn a_vault_list_that_cannot_be_read_is_left_alone() {
    let (s, _dir) = store();
    let damaged = json!({ "entries": LATER });
    s.put_kv(KV_VAULT, &damaged, 1).unwrap();
    let h = hub_on(&s);
    let error = h.vault_put("NEW_KEY", "fake", "").unwrap_err();
    assert!(error.contains("can't be read"), "{error}");
    assert!(h.vault_delete("GITHUB_TOKEN").is_err());
    assert_eq!(stored(&s, KV_VAULT), damaged);
    assert_eq!(h.vault_list().len(), 0);
}

/// A grant nobody can read allows nothing, and taking access back takes that one back too.
#[test]
fn a_grant_that_cannot_be_read_is_no_grant() {
    let (s, _dir) = store();
    let unread = json!({ "thread": "thr_2", "kind": LATER });
    let list = json!([["thr_1", KIND_CONTACTS], unread]);
    s.put_kv(KV_GRANTS, &list, 1).unwrap();
    let h = hub_on(&s);
    assert!(h.granted(&thread("thr_1"), KIND_CONTACTS));
    assert!(!h.granted(&thread("thr_2"), KIND_CONTACTS));
    h.grant(&thread("thr_3"), KIND_CONTACTS);
    let after = stored(&s, KV_GRANTS);
    assert_eq!(after.as_array().unwrap().len(), 3);
    assert_eq!(after[2], unread);
    h.revoke_grants(Some(KIND_CONTACTS));
    assert_eq!(stored(&s, KV_GRANTS), json!([]));

    let damaged = json!("all");
    s.put_kv(KV_GRANTS, &damaged, 1).unwrap();
    let h = hub_on(&s);
    assert!(!h.granted(&thread("thr_1"), KIND_CONTACTS));
    h.grant(&thread("thr_1"), KIND_CONTACTS);
    assert_eq!(stored(&s, KV_GRANTS), damaged);
    h.revoke_grants(None);
    assert_eq!(stored(&s, KV_GRANTS), json!([]));
}

#[test]
fn devices_and_the_log_keep_what_they_cannot_read() {
    let (s, _dir) = store();
    let unread = json!({ "device_id": "ph1", "name": 7 });
    s.put_kv(KV_DEVICES, &json!([unread]), 1).unwrap();
    let line = json!({ "id": "log_1", "at_ms": LATER });
    s.put_kv(KV_LOG, &json!([line]), 1).unwrap();
    let h = hub_on(&s);
    h.register(mac("mac1"));
    assert_eq!(stored(&s, KV_DEVICES)[1], unread);
    h.unregister("ph1");
    assert_eq!(names(&stored(&s, KV_DEVICES)), ["Mac"]);
    h.clear_log(Some(KIND_CONTACTS));
    assert_eq!(stored(&s, KV_LOG), json!([line]));
    h.clear_log(None);
    assert_eq!(stored(&s, KV_LOG), json!([]));
}

/// Off is a choice: a setting that cannot be read does not turn the vault on.
#[test]
fn a_vault_switch_that_cannot_be_read_is_off() {
    let (s, _dir) = store();
    assert!(hub_on(&s).vault_enabled(), "on when it was never set");
    s.put_kv(KV_VAULT_ENABLED, &json!(LATER), 1).unwrap();
    assert!(!hub_on(&s).vault_enabled());
}

/// The login Keychain belongs to the user. A unit test cannot reach it (`default_vault`); the
/// other tests, and the daemons they start, get this variable from `.cargo/config.toml`.
#[test]
fn every_test_run_keeps_its_secrets_in_memory() {
    for name in [VAULT_MEMORY_ENV, "FONDATION_GITHUB_APP_MEMORY"] {
        assert!(
            std::env::var_os(name).is_some_and(|v| !v.is_empty()),
            "{name}"
        );
    }
}
