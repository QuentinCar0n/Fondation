//! Extension tables that core migration 1 creates (history: migration 1 never changes).
//!
//! Since phase 1 of the extension system, bots (`fondation-bots`, `store_tables.rs` and
//! `store_team.rs`), automations (`fondation-automations`, `store_tables.rs`) and usage
//! (`fondation-usage`, `ledger.rs`) own these tables through the extension schema API. Migration 1 keeps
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

pub(crate) fn migrate_automations(conn: &Connection) -> Result<(), StoreError> {
    conn.execute_batch(AUTOMATIONS_SQL)?;
    Ok(())
}

const USAGE_LEDGER_SQL: &str = r#"
CREATE TABLE IF NOT EXISTS usage_ledger (
    turn_id TEXT PRIMARY KEY,
    thread_id TEXT NOT NULL,
    project_id TEXT,
    provider_instance_id TEXT NOT NULL DEFAULT '',
    provider_kind TEXT NOT NULL DEFAULT '',
    model TEXT,
    account_label TEXT,
    session_id TEXT,
    input_tokens INTEGER NOT NULL DEFAULT 0,
    output_tokens INTEGER NOT NULL DEFAULT 0,
    cache_read_tokens INTEGER NOT NULL DEFAULT 0,
    cache_write_tokens INTEGER NOT NULL DEFAULT 0,
    reasoning_tokens INTEGER NOT NULL DEFAULT 0,
    cost_usd REAL NOT NULL DEFAULT 0,
    user_messages INTEGER NOT NULL DEFAULT 1,
    lines_added INTEGER NOT NULL DEFAULT 0,
    lines_removed INTEGER NOT NULL DEFAULT 0,
    duration_ms INTEGER,
    started_at INTEGER NOT NULL,
    finished_at INTEGER,
    status TEXT NOT NULL,
    origin TEXT NOT NULL DEFAULT 'live',
    updated_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_usage_ledger_started ON usage_ledger(started_at);
"#;

pub(crate) fn migrate_usage_ledger(conn: &Connection) -> Result<(), StoreError> {
    conn.execute_batch(USAGE_LEDGER_SQL)?;
    Ok(())
}
