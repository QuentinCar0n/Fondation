//! Automation tables (`automations`, `automation_queue`, `automation_runs`,
//! `automation_run_items`), see docs/automations/SPEC.md section 3.1.

use super::*;

pub(crate) const AUTOMATIONS_SQL: &str = r#"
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

pub(crate) fn migrate(conn: &Connection) -> Result<(), StoreError> {
    conn.execute_batch(AUTOMATIONS_SQL)?;
    Ok(())
}

impl FondationStore {
    /// Runs `f` in one transaction on the store connection; commits when `f` returns `Ok`.
    pub fn with_automation_tables<T>(
        &self,
        f: impl FnOnce(&rusqlite::Transaction<'_>) -> rusqlite::Result<T>,
    ) -> Result<T, StoreError> {
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;
        let out = f(&tx)?;
        tx.commit()?;
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn automation_tables_exist_after_open_twice() {
        let dir = tempfile::tempdir().unwrap();
        drop(FondationStore::open(dir.path()).unwrap());
        let s = FondationStore::open(dir.path()).unwrap();
        let n: i64 = s
            .with_automation_tables(|tx| {
                tx.query_row(
                    "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name LIKE 'automation%'",
                    [],
                    |r| r.get(0),
                )
            })
            .unwrap();
        assert_eq!(n, 4);
    }
}
