//! Bot tables (`bots`, `bot_inbox`, `bot_journal`), see docs/bots/SPEC.md section 5.
//!
//! Bots own these tables through the store's extension schema API
//! (`FondationStore::migrate_ext`). Core migration 1 created them before (history); step 1
//! here is `CREATE TABLE IF NOT EXISTS`, so an existing file keeps its rows.

use fondation_store::{FondationStore, StoreError};

/// Extension id of the bots tables in `ext_schema`.
pub const EXT_ID: &str = "bots";

const BOTS_SQL: &str = r#"
CREATE TABLE IF NOT EXISTS bots (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  avatar TEXT NOT NULL,
  persona TEXT NOT NULL,
  engine_json TEXT NOT NULL,
  mode TEXT NOT NULL,
  workspace_json TEXT NOT NULL,
  policy_json TEXT NOT NULL,
  limits_json TEXT NOT NULL,
  home_thread_id TEXT NOT NULL,
  status TEXT NOT NULL,
  status_reason TEXT,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS bot_inbox (
  id TEXT PRIMARY KEY,
  bot_id TEXT NOT NULL,
  source TEXT NOT NULL,
  source_ref TEXT,
  coalesce_key TEXT,
  body TEXT NOT NULL,
  state TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  started_at INTEGER,
  finished_at INTEGER,
  relaunch_of TEXT,
  origin TEXT NOT NULL DEFAULT 'local'
);

CREATE TABLE IF NOT EXISTS bot_journal (
  id TEXT PRIMARY KEY,
  bot_id TEXT NOT NULL,
  inbox_id TEXT NOT NULL,
  tool TEXT NOT NULL,
  target_json TEXT NOT NULL,
  decision TEXT NOT NULL,
  outcome TEXT NOT NULL,
  duration_ms INTEGER NOT NULL,
  thumb_path TEXT,
  created_at INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_bots_home_thread ON bots(home_thread_id);
CREATE INDEX IF NOT EXISTS idx_bot_inbox_bot_state ON bot_inbox(bot_id, state, created_at);
CREATE INDEX IF NOT EXISTS idx_bot_journal_bot_time ON bot_journal(bot_id, created_at DESC);
"#;

const TEAM_SQL: &str = r#"
CREATE TABLE IF NOT EXISTS bot_chains (
  id TEXT PRIMARY KEY,
  root_inbox_id TEXT NOT NULL UNIQUE,
  exchanges INTEGER NOT NULL DEFAULT 0,
  halted_reason TEXT,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS bot_chain_entries (
  inbox_id TEXT PRIMARY KEY,
  chain_id TEXT NOT NULL,
  hop INTEGER NOT NULL
);
"#;

/// Schema steps of the bots tables (`FondationStore::migrate_ext`).
pub fn migrations() -> Vec<(u32, String)> {
    vec![(1, format!("{BOTS_SQL}\n{TEAM_SQL}"))]
}

/// Brings the bots tables to this build's version. The core already created them in
/// migration 1, so a failure here is logged and the tables stay usable.
pub fn migrate(store: &FondationStore) -> Result<u32, StoreError> {
    let steps = migrations();
    let steps: Vec<(u32, &str)> = steps.iter().map(|(v, s)| (*v, s.as_str())).collect();
    store.migrate_ext(EXT_ID, &steps)
}

/// Transactions on the bots tables.
pub trait BotTables {
    /// Runs `f` in one write transaction; commits when `f` returns `Ok`.
    fn with_bot_tables<T>(
        &self,
        f: impl FnOnce(&rusqlite::Transaction<'_>) -> rusqlite::Result<T>,
    ) -> Result<T, StoreError>;
}

impl BotTables for FondationStore {
    fn with_bot_tables<T>(
        &self,
        f: impl FnOnce(&rusqlite::Transaction<'_>) -> rusqlite::Result<T>,
    ) -> Result<T, StoreError> {
        self.with_ext_writer(EXT_ID, f)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::{Connection, params};

    /// A file at core schema 1 with one bot row: the bots step finds the tables, keeps the row,
    /// and records version 1.
    #[test]
    fn bots_tables_survive_move() {
        let dir = tempfile::tempdir().unwrap();
        let s = FondationStore::open(dir.path()).unwrap();
        s.with_bot_tables(|tx| {
            tx.execute(
                "INSERT INTO bots(id, name, avatar, persona, engine_json, mode, workspace_json, \
                 policy_json, limits_json, home_thread_id, status, created_at, updated_at) \
                 VALUES('bot_a', 'Ana', 'a', 'p', '{}', 'm', '{}', '{}', '{}', 'thr_b', 's', 1, 2)",
                [],
            )
        })
        .unwrap();
        assert_eq!(migrate(&s).unwrap(), 1);
        assert_eq!(migrate(&s).unwrap(), 1);
        drop(s);
        let s = FondationStore::open(dir.path()).unwrap();
        let name: String = s
            .with_bot_tables(|tx| {
                tx.query_row(
                    "SELECT name FROM bots WHERE id = ?1",
                    params!["bot_a"],
                    |r| r.get(0),
                )
            })
            .unwrap();
        assert_eq!(name, "Ana");
        let conn = Connection::open(dir.path().join("state.sqlite")).unwrap();
        let v: u32 = conn
            .query_row(
                "SELECT version FROM ext_schema WHERE ext_id = 'bots'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(v, 1);
    }

    #[test]
    fn bot_tables_exist_after_open() {
        let dir = tempfile::tempdir().unwrap();
        drop(FondationStore::open(dir.path()).unwrap());
        let s = FondationStore::open(dir.path()).unwrap();
        let cols = s
            .with_bot_tables(|tx| {
                let mut st = tx.prepare("SELECT name FROM pragma_table_info('bot_journal')")?;
                st.query_map([], |r| r.get::<_, String>(0))?
                    .collect::<Result<Vec<_>, _>>()
            })
            .unwrap();
        assert_eq!(
            cols,
            [
                "id",
                "bot_id",
                "inbox_id",
                "tool",
                "target_json",
                "decision",
                "outcome",
                "duration_ms",
                "thumb_path",
                "created_at"
            ]
        );
    }
}
