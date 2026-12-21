//! Numbered schema migrations, tracked in `PRAGMA user_version`.
//!
//! Each step runs in its own transaction with the `user_version` bump, so a crash between two
//! steps leaves the file at the last finished one and the next start resumes from there.
//!
//! Version 0 is any file written before this module: it may hold any past shape of the
//! schema. Migration 1 brings every such file to the schema of 2026-12-17 and is idempotent
//! (`CREATE ... IF NOT EXISTS`, columns added only when missing). New changes never edit
//! migration 1: they append migration 2, 3, ... to [`MIGRATIONS`].
//!
//! A file whose `user_version` is above [`SCHEMA_VERSION`] was written by a newer daemon.
//! [`apply`] refuses it before touching it, so an older binary never writes rows a newer
//! schema does not expect. `fondationd` then serves its "store unavailable" mode with the
//! error text.
//!
//! Before the first pending migration, [`backup::before_migration`] keeps a copy of the file at
//! its old schema (`backups/state-v{N}.sqlite`) for `fondationd update --rollback` (REL2).

use rusqlite::{Connection, Transaction};

pub mod backup;
mod legacy_v1;

use crate::{StoreError, thread_archive};

/// Connection settings, run on every open outside any transaction (`journal_mode` cannot
/// change inside one). Not part of the schema.
const PRAGMAS: &str = "
PRAGMA auto_vacuum = INCREMENTAL;
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;
PRAGMA busy_timeout = 5000;
";

type Step = fn(&Transaction<'_>) -> Result<(), StoreError>;

/// Ordered steps: entry `i` takes the file from version `i` to `i + 1`.
const MIGRATIONS: &[Step] = &[
    v1_baseline,
    v2_state_index,
    v3_ext_schema,
    v4_accounts,
    v5_subagent_cards,
];

/// Schema version this binary writes.
pub const SCHEMA_VERSION: u32 = MIGRATIONS.len() as u32;

/// Version 1: the schema as of 2026-12-17, including the columns that older files lack
/// (`events.item_id`, `proj_threads.archived_at`, `bot_inbox.relaunch_of`, `bot_inbox.origin`).
fn v1_baseline(tx: &Transaction<'_>) -> Result<(), StoreError> {
    tx.execute_batch(crate::SCHEMA_SQL)?;
    crate::migrate_events_item_id(tx)?;
    thread_archive::migrate(tx)?;
    legacy_v1::migrate_automations(tx)?;
    legacy_v1::migrate_usage_ledger(tx)?;
    legacy_v1::migrate_bots(tx)?;
    tx.execute_batch(legacy_v1::BOT_TEAM_SQL)?;
    Ok(())
}

/// Version 2: `proj_turn_items.state_kind` (the rows the state rebuild reads, C5) and
/// `thread_runs` (the runs each thread started, B7), both filled from the existing rows.
fn v2_state_index(tx: &Transaction<'_>) -> Result<(), StoreError> {
    crate::migrate_state_index(tx)
}

/// Version 3: `ext_schema`, the schema version of each extension's tables (`ext_schema.rs`).
fn v3_ext_schema(tx: &Transaction<'_>) -> Result<(), StoreError> {
    tx.execute_batch(crate::ext_schema::SQL)?;
    Ok(())
}

/// Version 4: `accounts`, the Claude and Codex accounts made in Fondation (`accounts.rs`).
fn v4_accounts(tx: &Transaction<'_>) -> Result<(), StoreError> {
    tx.execute_batch(crate::accounts::SQL)?;
    Ok(())
}

/// Version 5: sub-agent cards marked `state_kind = 'subagent'` (#12), so the state knows each
/// child's card in its parent and keeps it in step with the child.
fn v5_subagent_cards(tx: &Transaction<'_>) -> Result<(), StoreError> {
    crate::state_index::mark_subagent_cards(tx)
}

pub(crate) fn user_version(conn: &Connection) -> Result<u32, StoreError> {
    Ok(conn.query_row("PRAGMA user_version", [], |r| r.get::<_, u32>(0))?)
}

/// Applies the connection pragmas, then every migration above the file's version.
pub(crate) fn apply(conn: &mut Connection) -> Result<(), StoreError> {
    // Checked before the pragmas: `auto_vacuum` and WAL would already write to a file that
    // this binary must leave alone.
    let found = user_version(conn)?;
    if found > SCHEMA_VERSION {
        return Err(StoreError::NewerSchema {
            found,
            supported: SCHEMA_VERSION,
        });
    }
    conn.execute_batch(PRAGMAS)?;
    // REL2: a copy at the old schema first, so a rollback to the older binary can open it.
    if (found as usize) < MIGRATIONS.len() {
        backup::before_migration(conn, found)?;
    }
    for (from, step) in MIGRATIONS.iter().enumerate().skip(found as usize) {
        let to = from as u32 + 1;
        let tx = conn.transaction()?;
        step(&tx)?;
        // `PRAGMA` takes no bound parameter; `to` is a number this module computed.
        tx.execute_batch(&format!("PRAGMA user_version = {to};"))?;
        tx.commit()?;
        tracing::info!(
            from_version = from,
            to_version = to,
            "store_schema_migrated"
        );
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::FondationStore;

    fn tables(conn: &Connection) -> Vec<String> {
        let mut st = conn
            .prepare("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")
            .unwrap();
        st.query_map([], |r| r.get::<_, String>(0))
            .unwrap()
            .collect::<Result<_, _>>()
            .unwrap()
    }

    fn columns(conn: &Connection, table: &str) -> Vec<String> {
        let mut st = conn
            .prepare(&format!("SELECT name FROM pragma_table_info('{table}')"))
            .unwrap();
        st.query_map([], |r| r.get::<_, String>(0))
            .unwrap()
            .collect::<Result<_, _>>()
            .unwrap()
    }

    #[test]
    fn empty_file_reaches_current_version() {
        let dir = tempfile::tempdir().unwrap();
        drop(FondationStore::open(dir.path()).unwrap());
        let conn = Connection::open(dir.path().join("state.sqlite")).unwrap();
        assert_eq!(user_version(&conn).unwrap(), SCHEMA_VERSION);
        let t = tables(&conn);
        for name in [
            "events",
            "proj_threads",
            "usage_ledger",
            "bots",
            "automations",
            "bot_chains",
        ] {
            assert!(t.iter().any(|x| x == name), "missing table {name}");
        }
    }

    #[test]
    fn reopen_runs_no_step_and_keeps_version() {
        let dir = tempfile::tempdir().unwrap();
        drop(FondationStore::open(dir.path()).unwrap());
        drop(FondationStore::open(dir.path()).unwrap());
        let conn = Connection::open(dir.path().join("state.sqlite")).unwrap();
        assert_eq!(user_version(&conn).unwrap(), SCHEMA_VERSION);
    }

    /// A version-0 file in an older shape (no `item_id`, no `archived_at`, an old `bot_inbox`)
    /// with a row in it: migration 1 adds the columns and keeps the row.
    #[test]
    fn legacy_file_is_upgraded_in_place() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("state.sqlite");
        {
            let conn = Connection::open(&path).unwrap();
            conn.execute_batch(
                "CREATE TABLE events (seq INTEGER PRIMARY KEY AUTOINCREMENT, thread_id TEXT,
                     event_type TEXT NOT NULL, payload BLOB NOT NULL, created_at INTEGER NOT NULL);
                 INSERT INTO events (thread_id, event_type, payload, created_at)
                     VALUES ('t1', 'x', x'00', 1);
                 CREATE TABLE proj_threads (id TEXT PRIMARY KEY, project_id TEXT NOT NULL,
                     settled_at INTEGER, payload BLOB NOT NULL, updated_at INTEGER NOT NULL);
                 CREATE TABLE kv_settings (key TEXT PRIMARY KEY, json TEXT NOT NULL,
                     updated_at INTEGER NOT NULL);
                 CREATE TABLE bot_inbox (id TEXT PRIMARY KEY, bot_id TEXT NOT NULL,
                     source TEXT NOT NULL, source_ref TEXT, coalesce_key TEXT,
                     body TEXT NOT NULL, state TEXT NOT NULL, created_at INTEGER NOT NULL,
                     started_at INTEGER, finished_at INTEGER);",
            )
            .unwrap();
            assert_eq!(user_version(&conn).unwrap(), 0);
        }
        drop(FondationStore::open(dir.path()).unwrap());
        let conn = Connection::open(&path).unwrap();
        assert_eq!(user_version(&conn).unwrap(), SCHEMA_VERSION);
        assert!(columns(&conn, "events").contains(&"item_id".to_string()));
        assert!(columns(&conn, "proj_threads").contains(&"archived_at".to_string()));
        let inbox = columns(&conn, "bot_inbox");
        assert!(inbox.contains(&"relaunch_of".to_string()));
        assert!(inbox.contains(&"origin".to_string()));
        let n: i64 = conn
            .query_row("SELECT COUNT(*) FROM events", [], |r| r.get(0))
            .unwrap();
        assert_eq!(n, 1);
    }

    #[test]
    fn newer_file_is_refused_and_left_untouched() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("state.sqlite");
        let newer = SCHEMA_VERSION + 1;
        {
            let conn = Connection::open(&path).unwrap();
            conn.execute_batch(&format!(
                "CREATE TABLE future (x INTEGER); PRAGMA user_version = {newer};"
            ))
            .unwrap();
        }
        let err = FondationStore::open(dir.path()).err().expect("must refuse");
        assert!(
            matches!(err, StoreError::NewerSchema { found, supported }
                if found == newer && supported == SCHEMA_VERSION),
            "{err}"
        );
        assert!(err.to_string().contains("newer"), "{err}");
        let conn = Connection::open(&path).unwrap();
        assert_eq!(tables(&conn), ["future"]);
        assert_eq!(user_version(&conn).unwrap(), newer);
    }
}
