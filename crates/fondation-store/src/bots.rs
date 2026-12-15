//! Bot tables (`bots`, `bot_inbox`, `bot_journal`), see docs/bots/SPEC.md section 5.

use super::*;

pub(crate) const BOTS_SQL: &str = r#"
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
  finished_at INTEGER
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

/// Creates the bot tables and indexes (idempotent).
pub fn migrate(conn: &Connection) -> Result<(), StoreError> {
    conn.execute_batch(BOTS_SQL)?;
    Ok(())
}

impl FondationStore {
    /// Runs `f` in one transaction on the store connection; commits when `f` returns `Ok`.
    pub fn with_bot_tables<T>(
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
