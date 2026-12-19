use super::*;
use crate::migrations::SCHEMA_VERSION;

const STEPS: &[(u32, &str)] = &[
    (1, "CREATE TABLE ext_demo_items(id TEXT PRIMARY KEY);"),
    (
        2,
        "INSERT INTO ext_demo_items(id) VALUES ('seeded');
         ALTER TABLE ext_demo_items ADD COLUMN note TEXT;",
    ),
];

#[test]
fn migrate_ext_runs_steps_once_and_records_version() {
    let dir = tempfile::tempdir().unwrap();
    let store = FondationStore::open(dir.path()).unwrap();
    assert_eq!(store.migrate_ext("demo", STEPS).unwrap(), 2);
    // A second run finds version 2 and runs nothing: the seed row is not inserted twice.
    assert_eq!(store.migrate_ext("demo", STEPS).unwrap(), 2);
    let n: i64 = store
        .with_ext_reader("demo", |c| {
            c.query_row("SELECT COUNT(*) FROM ext_demo_items", [], |r| r.get(0))
        })
        .unwrap();
    assert_eq!(n, 1);
    store
        .with_ext_writer("demo", |tx| {
            tx.execute("INSERT INTO ext_demo_items(id, note) VALUES ('b', 'x')", [])
        })
        .unwrap();
    let n: i64 = store
        .with_ext_reader("demo", |c| {
            c.query_row("SELECT COUNT(*) FROM ext_demo_items", [], |r| r.get(0))
        })
        .unwrap();
    assert_eq!(n, 2);
}

#[test]
fn migrate_ext_refuses_newer_version() {
    let dir = tempfile::tempdir().unwrap();
    let store = FondationStore::open(dir.path()).unwrap();
    store
        .with_ext_writer("demo", |tx| {
            tx.execute(
                "INSERT INTO ext_schema(ext_id, version) VALUES ('demo', 3)",
                [],
            )
        })
        .unwrap();
    let err = store.migrate_ext("demo", STEPS).unwrap_err();
    assert!(
        matches!(
            err,
            StoreError::NewerSchema {
                found: 3,
                supported: 2
            }
        ),
        "{err}"
    );
}

#[test]
fn ext_schema_migration_is_idempotent() {
    let dir = tempfile::tempdir().unwrap();
    drop(FondationStore::open(dir.path()).unwrap());
    let store = FondationStore::open(dir.path()).unwrap();
    store.migrate_ext("demo", STEPS).unwrap();
    drop(store);
    drop(FondationStore::open(dir.path()).unwrap());
    let conn = Connection::open(dir.path().join("state.sqlite")).unwrap();
    let v: u32 = conn
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .unwrap();
    assert_eq!(v, SCHEMA_VERSION);
    assert_eq!(stored_version(&conn, "demo").unwrap(), 2);
}

#[test]
fn core_settings_are_apart_from_client_kv() {
    let dir = tempfile::tempdir().unwrap();
    let store = FondationStore::open(dir.path()).unwrap();
    let key = "ext/dev.fondation.echo/enabled";
    store.put_kv(key, &serde_json::json!(true), 1).unwrap();
    assert_eq!(store.get_core_setting(key).unwrap(), None);
    store
        .put_core_setting(key, &serde_json::json!(false), 2)
        .unwrap();
    assert_eq!(
        store.get_core_setting(key).unwrap(),
        Some(serde_json::json!(false))
    );
    assert_eq!(store.get_kv(key).unwrap(), Some(serde_json::json!(true)));
}
