//! Extension tables that core migration 1 creates (history: migration 1 never changes).
//!
//! Since phase 1 of the extension system, bots own these tables (`fondation-bots`,
//! `store_tables.rs` and `store_team.rs`) through the extension schema API. Migration 1 keeps
//! this frozen copy so a version-0 file still reaches version 1 with the same shape.

use rusqlite::Connection;

use crate::StoreError;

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

pub(crate) const BOT_TEAM_SQL: &str = r#"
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

/// Creates the bot tables and indexes (idempotent). Adds `bot_inbox.relaunch_of` and
/// `bot_inbox.origin` to a table created before they existed.
pub(crate) fn migrate_bots(conn: &Connection) -> Result<(), StoreError> {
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
