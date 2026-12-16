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

/// Creates the bot tables and indexes (idempotent). Adds `bot_inbox.relaunch_of` and
/// `bot_inbox.origin` to a table created before they existed.
pub fn migrate(conn: &Connection) -> Result<(), StoreError> {
    conn.execute_batch(BOTS_SQL)?;
    add_inbox_column(conn, "relaunch_of", "TEXT")?;
    // `local` (typed in the app, timed run, "Run now", another bot) or `webhook`.
    add_inbox_column(conn, "origin", "TEXT NOT NULL DEFAULT 'local'")?;
    Ok(())
}

fn add_inbox_column(conn: &Connection, name: &str, decl: &str) -> Result<(), StoreError> {
    let exists: bool = conn
        .prepare("SELECT 1 FROM pragma_table_info('bot_inbox') WHERE name = ?1")?
        .exists([name])?;
    if !exists {
        conn.execute_batch(&format!("ALTER TABLE bot_inbox ADD COLUMN {name} {decl};"))?;
    }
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
    fn inbox_gains_relaunch_of_once() {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(
            "CREATE TABLE bot_inbox (id TEXT PRIMARY KEY, bot_id TEXT NOT NULL, \
             source TEXT NOT NULL, source_ref TEXT, coalesce_key TEXT, body TEXT NOT NULL, \
             state TEXT NOT NULL, created_at INTEGER NOT NULL, started_at INTEGER, \
             finished_at INTEGER);
             INSERT INTO bot_inbox(id, bot_id, source, body, state, created_at) \
             VALUES('i1', 'bot_a', 'app', 'b', 'done', 1);",
        )
        .unwrap();
        migrate(&conn).unwrap();
        migrate(&conn).unwrap();
        let relaunch_of: Option<String> = conn
            .query_row(
                "SELECT relaunch_of FROM bot_inbox WHERE id = 'i1'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(relaunch_of, None);
    }

    #[test]
    fn inbox_gains_origin_once_and_old_rows_are_local() {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(
            "CREATE TABLE bot_inbox (id TEXT PRIMARY KEY, bot_id TEXT NOT NULL, \
             source TEXT NOT NULL, source_ref TEXT, coalesce_key TEXT, body TEXT NOT NULL, \
             state TEXT NOT NULL, created_at INTEGER NOT NULL, started_at INTEGER, \
             finished_at INTEGER, relaunch_of TEXT);
             INSERT INTO bot_inbox(id, bot_id, source, body, state, created_at) \
             VALUES('i1', 'bot_a', 'schedule', 'b', 'pending', 1);",
        )
        .unwrap();
        migrate(&conn).unwrap();
        migrate(&conn).unwrap();
        let origin: String = conn
            .query_row("SELECT origin FROM bot_inbox WHERE id = 'i1'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(origin, "local");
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
