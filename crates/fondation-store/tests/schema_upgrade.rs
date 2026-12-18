//! Upgrade path of `state.sqlite`: a database at every past schema version is migrated to the
//! current one, and what it held reads the same afterwards.
//!
//! `tests/fixtures/schema/v{N}.sql` is a database at schema `N` (`PRAGMA user_version`), schema and
//! rows, as a daemon of that release leaves it. They are frozen: a migration must accept the
//! files exactly as older releases wrote them.
//!
//! When a migration is added (`SCHEMA_VERSION` goes up), `every_schema_version_has_a_fixture`
//! fails until the fixture of the new version exists: run
//! `FONDATION_SCHEMA_FIXTURE=1 cargo test -p fondation-store --test schema_upgrade write_fixture`
//! once, which writes the missing files from the seed below, then commit them.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use fondation_orchestrator::{Decision, decide};
use fondation_protocol::{
    DomainEvent, EnvironmentDescriptor, InteractionMode, OrchestrationCommand, RuntimeMode,
    ServerSettings, TurnItem, TurnItemKind,
};
use fondation_store::FondationStore;
use fondation_store::migrations::{SCHEMA_VERSION, backup};
use rusqlite::Connection;
use rusqlite::types::ValueRef;

fn fixtures_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/schema")
}

fn fixture(version: u32) -> PathBuf {
    fixtures_dir().join(format!("v{version}.sql"))
}

fn env() -> EnvironmentDescriptor {
    serde_json::from_value(serde_json::json!({
        "environment_id": "env", "name": "Mac", "hostname": "Mac", "os": "macos",
        "arch": "aarch64", "always_on": false, "protocol_version": 2, "daemon_version": "0",
        "idle_rss_kb": 0, "routes": []
    }))
    .unwrap()
}

// ── Seed: what a user has after a few days ──

fn item(thread: &str, ordinal: u64, run: &str, kind: TurnItemKind) -> TurnItem {
    TurnItem {
        id: format!("itm_{thread}_{ordinal}"),
        thread_id: thread.into(),
        run_id: run.into(),
        ordinal,
        created_at_ms: 1_000 + ordinal as i64,
        updated_at_ms: 1_000 + ordinal as i64,
        kind,
    }
}

fn command(store: &FondationStore, key: &str, cmd: OrchestrationCommand, now: i64) {
    let st = store.load_orchestrator_state().unwrap();
    let d = decide(&st, cmd, now).unwrap();
    store.commit_decision(key, &d, now).unwrap();
}

fn create_thread(thread: &str, title: &str) -> OrchestrationCommand {
    OrchestrationCommand::CreateThread {
        thread_id: thread.into(),
        project_id: "prj_1".into(),
        title: title.into(),
        provider_instance_id: "replay".into(),
        model_id: Some("model-a".into()),
        runtime_mode: RuntimeMode::AutoAcceptEdits,
        interaction_mode: InteractionMode::Default,
        use_worktree: false,
        base_branch: None,
        parent_thread_id: None,
        link_origin: None,
        is_side_chat: false,
    }
}

fn seed(dir: &Path) {
    let store = FondationStore::open(dir).unwrap();
    command(
        &store,
        "k_project",
        OrchestrationCommand::CreateProject {
            project_id: "prj_1".into(),
            name: "Fondation".into(),
            root_path: "/tmp/fondation".into(),
        },
        100,
    );
    command(&store, "k_t1", create_thread("thr_1", "Fix the login"), 110);
    command(&store, "k_t2", create_thread("thr_2", "Release notes"), 120);
    let user = |t: &str| TurnItemKind::UserMessage {
        text: t.into(),
        attachments: vec![],
        is_steer: false,
        sender: None,
    };
    let reply = |t: &str| TurnItemKind::AssistantMessage {
        text: t.into(),
        streaming: false,
    };
    let items = vec![
        item("thr_1", 2, "run_1", user("the login page loops on pelican")),
        item("thr_1", 3, "run_1", reply("Fixed the redirect.")),
        item(
            "thr_1",
            4,
            "run_1",
            TurnItemKind::Checkpoint {
                checkpoint_id: "cp_1".into(),
                git_ref: "refs/fondation/cp_1".into(),
                added: 4,
                removed: 1,
            },
        ),
        item(
            "thr_1",
            5,
            "run_1",
            TurnItemKind::ProposedPlan {
                title: "Next".into(),
                markdown: "1. Add a test".into(),
                approved: None,
            },
        ),
        item("thr_2", 2, "run_2", user("draft the walrus notes")),
        item("thr_2", 3, "run_2", reply("Here they are.")),
    ];
    store
        .commit_decision(
            "k_items",
            &Decision {
                events: items
                    .into_iter()
                    .map(DomainEvent::TurnItemUpserted)
                    .collect(),
                effects: vec![],
                affected_thread_id: Some("thr_1".into()),
            },
            130,
        )
        .unwrap();
    command(
        &store,
        "k_settle",
        OrchestrationCommand::SettleThread {
            thread_id: "thr_2".into(),
            settled: true,
        },
        140,
    );
    let settings = ServerSettings {
        theme: "dark".into(),
        worktree_cleanup_after_days: 3,
        ..ServerSettings::default()
    };
    store.save_settings(&settings, 150).unwrap();
    store
        .put_kv("upgrade_probe", &serde_json::json!({ "kept": true }), 160)
        .unwrap();
}

// ── Dump and load of a database as SQL text ──

fn literal(v: ValueRef<'_>) -> String {
    match v {
        ValueRef::Null => "NULL".into(),
        ValueRef::Integer(i) => i.to_string(),
        ValueRef::Real(f) => format!("{f:?}"),
        ValueRef::Text(t) => format!("'{}'", String::from_utf8_lossy(t).replace('\'', "''")),
        ValueRef::Blob(b) => {
            let hex: String = b.iter().map(|x| format!("{x:02x}")).collect();
            format!("X'{hex}'")
        }
    }
}

/// Schema then rows, table by table in rowid order, then the version.
fn dump(conn: &Connection) -> String {
    let mut out = String::from(
        "-- Generated by crates/fondation-store/tests/schema_upgrade.rs. Frozen: never edit.\n",
    );
    let objects: Vec<(String, String, String)> = {
        let mut st = conn
            .prepare(
                "SELECT type, name, sql FROM sqlite_master WHERE sql IS NOT NULL
                 AND name NOT LIKE 'sqlite_%'
                 ORDER BY CASE type WHEN 'table' THEN 0 WHEN 'index' THEN 1 ELSE 2 END, name",
            )
            .unwrap();
        st.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
            .unwrap()
            .collect::<Result<_, _>>()
            .unwrap()
    };
    for (_, _, sql) in &objects {
        out.push_str(sql);
        out.push_str(";\n");
    }
    for (kind, name, _) in &objects {
        if kind != "table" {
            continue;
        }
        let cols = columns(conn, name);
        let list = cols.join(", ");
        let mut st = conn
            .prepare(&format!("SELECT {list} FROM \"{name}\" ORDER BY rowid"))
            .unwrap();
        let mut rows = st.query([]).unwrap();
        while let Some(row) = rows.next().unwrap() {
            let values: Vec<String> = (0..cols.len())
                .map(|i| literal(row.get_ref(i).unwrap()))
                .collect();
            out.push_str(&format!(
                "INSERT INTO \"{name}\" ({list}) VALUES ({});\n",
                values.join(", ")
            ));
        }
    }
    let version: u32 = conn
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .unwrap();
    out.push_str(&format!("PRAGMA user_version = {version};\n"));
    out
}

fn columns(conn: &Connection, table: &str) -> Vec<String> {
    let mut st = conn
        .prepare(&format!(
            "SELECT name FROM pragma_table_info('{table}') ORDER BY cid"
        ))
        .unwrap();
    st.query_map([], |r| r.get::<_, String>(0))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap()
}

/// A data directory holding the database of fixture `version`.
fn data_dir_from_fixture(version: u32) -> tempfile::TempDir {
    let sql = std::fs::read_to_string(fixture(version)).unwrap();
    let dir = tempfile::tempdir().unwrap();
    let conn = Connection::open(dir.path().join("state.sqlite")).unwrap();
    conn.execute_batch(&sql).unwrap();
    dir
}

/// Tables, their columns and the index names: what a migration must give an older file.
fn shape(conn: &Connection) -> BTreeMap<String, Vec<String>> {
    let mut st = conn
        .prepare(
            "SELECT type, name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY name",
        )
        .unwrap();
    let objects: Vec<(String, String)> = st
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    let mut out = BTreeMap::new();
    for (kind, name) in objects {
        let mut cols = if kind == "table" {
            columns(conn, &name)
        } else {
            vec![]
        };
        cols.sort();
        out.insert(format!("{kind} {name}"), cols);
    }
    out
}

/// Everything a user sees from the database, through the store's own reads.
#[derive(Debug, PartialEq)]
struct Seen {
    shell: String,
    settled: String,
    pages: Vec<String>,
    projects: String,
    settings: String,
    probe: Option<serde_json::Value>,
    search: Vec<String>,
}

fn seen(store: &FondationStore) -> Seen {
    let shell = store.get_shell_snapshot(env()).unwrap();
    let mut thread_ids: Vec<String> = shell.active_threads.iter().map(|t| t.id.clone()).collect();
    let settled = store.get_settled_threads(50).unwrap();
    thread_ids.extend(settled.iter().map(|t| t.id.clone()));
    thread_ids.sort();
    let pages = thread_ids
        .iter()
        .map(|id| json(&store.get_thread_page(id, None, 200).unwrap()))
        .collect();
    let mut search: Vec<String> = ["pelican", "walrus"]
        .iter()
        .flat_map(|q| store.search(q, 10).unwrap())
        .map(|h| serde_json::to_string(&h).unwrap())
        .collect();
    search.sort();
    Seen {
        shell: json(&shell),
        settled: json(&settled),
        pages,
        projects: json(&store.list_projects().unwrap()),
        settings: json(&store.get_settings().unwrap()),
        probe: store.get_kv("upgrade_probe").unwrap(),
        search,
    }
}

fn json<T: serde::Serialize>(v: &T) -> String {
    serde_json::to_string(v).unwrap()
}

// ── Tests ──

/// Writes the fixture of the current schema when it is missing (see the file header).
#[test]
fn write_fixture() {
    if std::env::var_os("FONDATION_SCHEMA_FIXTURE").is_none() {
        return;
    }
    let path = fixture(SCHEMA_VERSION);
    if path.exists() {
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    seed(dir.path());
    let conn = Connection::open(dir.path().join("state.sqlite")).unwrap();
    std::fs::create_dir_all(fixtures_dir()).unwrap();
    std::fs::write(&path, dump(&conn)).unwrap();
}

#[test]
fn every_schema_version_has_a_fixture() {
    for v in 0..=SCHEMA_VERSION {
        assert!(
            fixture(v).exists(),
            "no fixture for schema {v}: see the header of tests/schema_upgrade.rs"
        );
    }
    assert!(
        !fixture(SCHEMA_VERSION + 1).exists(),
        "a fixture newer than this build's schema"
    );
}

#[test]
fn a_database_at_every_past_schema_reaches_the_current_one_with_its_data() {
    // Reference: the newest fixture, opened as is (no migration runs).
    let reference_dir = data_dir_from_fixture(SCHEMA_VERSION);
    let reference = seen(&FondationStore::open(reference_dir.path()).unwrap());
    assert!(
        reference.shell.contains("Fix the login"),
        "{}",
        reference.shell
    );
    assert!(reference.settled.contains("Release notes"));
    assert_eq!(reference.search.len(), 2, "{:?}", reference.search);

    let fresh = tempfile::tempdir().unwrap();
    drop(FondationStore::open(fresh.path()).unwrap());
    let fresh_shape = shape(&Connection::open(fresh.path().join("state.sqlite")).unwrap());

    for v in 0..=SCHEMA_VERSION {
        let dir = data_dir_from_fixture(v);
        let store = FondationStore::open(dir.path())
            .unwrap_or_else(|e| panic!("schema {v} does not open: {e}"));
        assert_eq!(
            seen(&store),
            reference,
            "data read differently after migrating from schema {v}"
        );
        drop(store);
        let conn = Connection::open(dir.path().join("state.sqlite")).unwrap();
        let version: u32 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .unwrap();
        assert_eq!(version, SCHEMA_VERSION, "from schema {v}");
        assert_eq!(
            shape(&conn),
            fresh_shape,
            "a file migrated from schema {v} has another shape than a new one: a change to SCHEMA_SQL needs its own migration"
        );
        // REL2: the copy at the old schema, with the same rows, for a rollback.
        let copy = backup::backup_path(dir.path(), v);
        if v < SCHEMA_VERSION {
            let copy = Connection::open(&copy).unwrap();
            let at: u32 = copy
                .query_row("PRAGMA user_version", [], |r| r.get(0))
                .unwrap();
            assert_eq!(at, v);
            let original = data_dir_from_fixture(v);
            let original = Connection::open(original.path().join("state.sqlite")).unwrap();
            assert_eq!(dump(&copy), dump(&original), "backup of schema {v}");
        } else {
            assert!(!copy.exists(), "no backup when nothing migrates");
        }
    }
}

/// A file from a newer release (rolled back without its copy) is refused untouched, the rows
/// of the fixture still in it.
#[test]
fn a_newer_schema_is_refused_and_kept() {
    let dir = data_dir_from_fixture(SCHEMA_VERSION);
    let path = dir.path().join("state.sqlite");
    let before = {
        let conn = Connection::open(&path).unwrap();
        conn.execute_batch(&format!("PRAGMA user_version = {};", SCHEMA_VERSION + 1))
            .unwrap();
        dump(&conn)
    };
    assert!(FondationStore::open(dir.path()).is_err());
    assert_eq!(dump(&Connection::open(&path).unwrap()), before);
}

/// Migrate, write at the new schema, then roll the database back: the copy of the old schema
/// returns with its rows, the migrated file is kept aside, and opening it again migrates anew.
#[test]
fn rollback_restores_the_previous_schema_and_a_new_update_migrates_again() {
    if SCHEMA_VERSION == 0 {
        return;
    }
    let previous = SCHEMA_VERSION - 1;
    let dir = data_dir_from_fixture(previous);
    let original = dump(&Connection::open(dir.path().join("state.sqlite")).unwrap());
    {
        let store = FondationStore::open(dir.path()).unwrap();
        store
            .put_kv("written_after_update", &serde_json::json!(1), 999)
            .unwrap();
    }
    assert_eq!(
        backup::current_version(dir.path()).unwrap(),
        Some(SCHEMA_VERSION)
    );
    let copy = backup::rollback_plan(dir.path(), previous)
        .unwrap()
        .expect("a copy to restore");
    let aside = backup::restore(dir.path(), &copy).unwrap();
    assert_eq!(backup::current_version(dir.path()).unwrap(), Some(previous));
    let restored = dump(&Connection::open(dir.path().join("state.sqlite")).unwrap());
    assert_eq!(
        restored, original,
        "the restored file is the one before the update"
    );
    // The migrated file, with what was written after the update, is kept aside.
    let kept = Connection::open(&aside).unwrap();
    let n: i64 = kept
        .query_row(
            "SELECT COUNT(*) FROM kv_settings WHERE key = 'kv:written_after_update'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(n, 1);
    // Updating again migrates the restored file, and the data reads as before.
    let store = FondationStore::open(dir.path()).unwrap();
    assert_eq!(
        store.get_kv("upgrade_probe").unwrap(),
        Some(serde_json::json!({ "kept": true }))
    );
    assert_eq!(store.get_kv("written_after_update").unwrap(), None);
}
