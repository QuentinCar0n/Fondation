//! Automation tables (`automations`, `automation_queue`, `automation_runs`,
//! `automation_run_items`), see docs/automations/SPEC.md section 3.1.
//!
//! Automations own these tables through the store's extension schema API
//! (`FondationStore::migrate_ext`). Core migration 1 created them before (history); step 1
//! here is `CREATE TABLE IF NOT EXISTS`, so an existing file keeps its rows.

use fondation_store::{FondationStore, StoreError};

/// Extension id of the automations tables in `ext_schema`.
pub const EXT_ID: &str = "automations";

const AUTOMATIONS_SQL: &str = r#"
CREATE TABLE IF NOT EXISTS automations (
  id TEXT PRIMARY KEY,
  template TEXT NOT NULL,
  name TEXT NOT NULL,
  enabled INTEGER NOT NULL,
  scope_json TEXT NOT NULL,
  trigger_json TEXT NOT NULL,
  settings_json TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS automation_queue (
  automation_id TEXT NOT NULL,
  project_id TEXT NOT NULL,
  project_name TEXT NOT NULL,
  number INTEGER NOT NULL,
  title TEXT NOT NULL,
  url TEXT NOT NULL,
  position INTEGER NOT NULL,
  state TEXT NOT NULL,
  attempts INTEGER NOT NULL DEFAULT 0,
  added_at INTEGER NOT NULL,
  PRIMARY KEY (automation_id, project_id, number)
);

CREATE TABLE IF NOT EXISTS automation_runs (
  id TEXT PRIMARY KEY,
  automation_id TEXT NOT NULL,
  started_at INTEGER NOT NULL,
  ended_at INTEGER,
  status TEXT NOT NULL,
  stop_reason TEXT,
  manual INTEGER NOT NULL DEFAULT 0,
  spent_usd REAL NOT NULL DEFAULT 0,
  digest_seen INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS automation_runs_by_automation
  ON automation_runs(automation_id, started_at);

CREATE TABLE IF NOT EXISTS automation_run_items (
  id TEXT PRIMARY KEY,
  run_id TEXT NOT NULL,
  automation_id TEXT NOT NULL,
  project_id TEXT NOT NULL,
  project_name TEXT NOT NULL,
  number INTEGER NOT NULL,
  title TEXT NOT NULL,
  url TEXT NOT NULL,
  status TEXT NOT NULL,
  tries INTEGER NOT NULL DEFAULT 0,
  started_at INTEGER,
  ended_at INTEGER,
  duration_ms INTEGER,
  cost_usd REAL NOT NULL DEFAULT 0,
  cost_source TEXT NOT NULL DEFAULT 'estimate',
  branch TEXT,
  pr_url TEXT,
  report_path TEXT,
  thread_id TEXT,
  summary_json TEXT,
  log TEXT NOT NULL DEFAULT '',
  reviewed INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS automation_run_items_by_run
  ON automation_run_items(run_id);
CREATE INDEX IF NOT EXISTS automation_run_items_by_automation
  ON automation_run_items(automation_id, started_at);
"#;

/// Schema steps of the automations tables (`FondationStore::migrate_ext`).
pub const MIGRATIONS: &[(u32, &str)] = &[(1, AUTOMATIONS_SQL)];

/// Brings the automations tables to this build's version.
pub fn migrate(store: &FondationStore) -> Result<u32, StoreError> {
    store.migrate_ext(EXT_ID, MIGRATIONS)
}

/// Transactions on the automations tables.
pub trait AutomationTables {
    /// Runs `f` in one write transaction; commits when `f` returns `Ok`.
    fn with_automation_tables<T>(
        &self,
        f: impl FnOnce(&rusqlite::Transaction<'_>) -> rusqlite::Result<T>,
    ) -> Result<T, StoreError>;
}

impl AutomationTables for FondationStore {
    fn with_automation_tables<T>(
        &self,
        f: impl FnOnce(&rusqlite::Transaction<'_>) -> rusqlite::Result<T>,
    ) -> Result<T, StoreError> {
        self.with_ext_writer(EXT_ID, f)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::params;

    fn count_tables(s: &FondationStore) -> i64 {
        s.with_automation_tables(|tx| {
            tx.query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name LIKE 'automation%'",
                [],
                |r| r.get(0),
            )
        })
        .unwrap()
    }

    #[test]
    fn automation_tables_exist_after_open_twice() {
        let dir = tempfile::tempdir().unwrap();
        drop(FondationStore::open(dir.path()).unwrap());
        let s = FondationStore::open(dir.path()).unwrap();
        assert_eq!(count_tables(&s), 4);
    }

    /// A file at core schema 1 with one automation and one run: the automations step finds
    /// the tables, keeps the rows, and records version 1.
    #[test]
    fn automations_tables_survive_move() {
        let dir = tempfile::tempdir().unwrap();
        let s = FondationStore::open(dir.path()).unwrap();
        s.with_automation_tables(|tx| {
            tx.execute(
                "INSERT INTO automations(id, template, name, enabled, scope_json, trigger_json, \
                 settings_json, created_at, updated_at) \
                 VALUES('aut_a', 't', 'Nightly', 1, '{}', '{}', '{}', 1, 2)",
                [],
            )?;
            tx.execute(
                "INSERT INTO automation_runs(id, automation_id, started_at, status, manual, \
                 spent_usd) VALUES('run_a', 'aut_a', 3, 'done', 0, 0)",
                [],
            )
        })
        .unwrap();
        assert_eq!(migrate(&s).unwrap(), 1);
        assert_eq!(migrate(&s).unwrap(), 1);
        drop(s);
        let s = FondationStore::open(dir.path()).unwrap();
        let (name, runs): (String, i64) = s
            .with_automation_tables(|tx| {
                let name = tx.query_row(
                    "SELECT name FROM automations WHERE id = ?1",
                    params!["aut_a"],
                    |r| r.get(0),
                )?;
                let runs = tx.query_row(
                    "SELECT COUNT(*) FROM automation_runs WHERE automation_id = 'aut_a'",
                    [],
                    |r| r.get(0),
                )?;
                Ok((name, runs))
            })
            .unwrap();
        assert_eq!((name.as_str(), runs), ("Nightly", 1));
        assert_eq!(count_tables(&s), 4);
    }
}
