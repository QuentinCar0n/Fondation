//! REL2 end to end, with the real binary: an update migrates the database of the previous
//! release, then `fondationd update --rollback` puts back both the previous binary and the copy of
//! the database at its schema. The database of the previous release is the frozen fixture of
//! `crates/fondation-store/tests/fixtures/schema`.

use std::path::{Path, PathBuf};
use std::process::Command;

use fondation_store::FondationStore;
use fondation_store::migrations::{SCHEMA_VERSION, backup};

fn fixture(version: u32) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../fondation-store/tests/fixtures/schema")
        .join(format!("v{version}.sql"))
}

fn kv(conn: &rusqlite::Connection, key: &str) -> Option<String> {
    conn.query_row(
        "SELECT json FROM kv_settings WHERE key = ?1",
        [format!("kv:{key}")],
        |r| r.get(0),
    )
    .ok()
}

#[test]
fn rollback_with_the_real_binary_restores_binary_and_database() {
    if SCHEMA_VERSION == 0 {
        return;
    }
    let previous = SCHEMA_VERSION - 1;
    let data = tempfile::tempdir().unwrap();
    let bin = tempfile::tempdir().unwrap();

    // The previous release's database.
    let sql = std::fs::read_to_string(fixture(previous)).unwrap();
    rusqlite::Connection::open(data.path().join("state.sqlite"))
        .unwrap()
        .execute_batch(&sql)
        .unwrap();

    // The update: this binary installed, the previous one kept as `<exe>.previous` with the
    // schema it writes, then the new daemon opens (and migrates) the database and writes to it.
    // Windows: `fondationd.exe`, which renames itself away while it runs the rollback.
    let exe = bin
        .path()
        .join(format!("fondationd{}", std::env::consts::EXE_SUFFIX));
    std::fs::copy(env!("CARGO_BIN_EXE_fondationd"), &exe).unwrap();
    std::fs::copy(&exe, fondation_update::backup_path(&exe)).unwrap();
    fondation_update::record_previous_schema(&exe, previous).unwrap();
    {
        let store = FondationStore::open(data.path()).unwrap();
        store
            .put_kv("after_update", &serde_json::json!(true), 1)
            .unwrap();
    }
    assert_eq!(
        backup::current_version(data.path()).unwrap(),
        Some(SCHEMA_VERSION)
    );
    assert!(backup::backup_path(data.path(), previous).exists());

    let out = Command::new(&exe)
        .arg("--data-dir")
        .arg(data.path())
        .args(["update", "--rollback"])
        .env("FONDATION_DIRECT_DISABLED", "1")
        .output()
        .expect("run fondationd update --rollback");
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert!(
        out.status.success(),
        "rollback failed: {stdout}\n{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(stdout.contains("Restored the database"), "{stdout}");

    // The binary went back, the database is at the previous schema with its data, and what was
    // written after the update waits in the file moved aside.
    assert!(!fondation_update::backup_path(&exe).exists());
    // Windows: the binary that ran the rollback moved itself aside.
    #[cfg(windows)]
    assert!(bin.path().join("fondationd.old.exe").is_file());
    assert_eq!(fondation_update::previous_schema(&exe), None);
    assert_eq!(
        backup::current_version(data.path()).unwrap(),
        Some(previous)
    );
    let conn = rusqlite::Connection::open(data.path().join("state.sqlite")).unwrap();
    assert_eq!(
        kv(&conn, "upgrade_probe").as_deref(),
        Some(r#"{"kept":true}"#)
    );
    assert_eq!(kv(&conn, "after_update"), None);
    drop(conn);
    let aside: Vec<PathBuf> = std::fs::read_dir(data.path().join("backups"))
        .unwrap()
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with("state-rolled-back-") && n.ends_with(".sqlite"))
        })
        .collect();
    assert_eq!(aside.len(), 1, "{aside:?}");
    let kept = rusqlite::Connection::open(&aside[0]).unwrap();
    assert_eq!(kv(&kept, "after_update").as_deref(), Some("true"));
    // The search index of the migrated file went with it; the next open rebuilds it.
    assert!(!data.path().join("search_index").exists());

    // Updating again migrates the restored database, its threads searchable again.
    let store = FondationStore::open(data.path()).unwrap();
    assert_eq!(
        store.get_kv("upgrade_probe").unwrap(),
        Some(serde_json::json!({ "kept": true }))
    );
    assert_eq!(store.search("pelican", 5).unwrap().len(), 1);
}
