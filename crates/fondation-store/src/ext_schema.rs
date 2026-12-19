//! Schema versions of extension tables, beside the core's `PRAGMA user_version`.
//!
//! An extension owns its tables: it brings them to its own version with
//! [`FondationStore::migrate_ext`] and reads or writes them through
//! [`FondationStore::with_ext_writer`] / [`FondationStore::with_ext_reader`]. New tables are
//! named `ext_<id>_...`; the tables in [`LEGACY_EXT_TABLES`] keep their names so no data moves.
//!
//! Each step runs in one transaction with its version bump, like [`crate::migrations`]: a crash
//! between two steps leaves the extension at the last finished one.

use rusqlite::{Connection, OptionalExtension, Transaction, params};

use crate::{FondationStore, StoreError};

/// Tables created by core migration 1 before extensions owned them. They keep their names.
pub const LEGACY_EXT_TABLES: &[(&str, &[&str])] = &[
    (
        "bots",
        &[
            "bots",
            "bot_inbox",
            "bot_journal",
            "bot_chains",
            "bot_chain_entries",
        ],
    ),
    (
        "automations",
        &[
            "automations",
            "automation_runs",
            "automation_run_items",
            "automation_queue",
        ],
    ),
    ("usage", &["usage_ledger"]),
];

/// Core migration 3: the table that records each extension's schema version.
pub(crate) const SQL: &str =
    "CREATE TABLE IF NOT EXISTS ext_schema(ext_id TEXT PRIMARY KEY, version INTEGER NOT NULL);";

fn stored_version(conn: &Connection, ext_id: &str) -> Result<u32, StoreError> {
    Ok(conn
        .query_row(
            "SELECT version FROM ext_schema WHERE ext_id = ?1",
            params![ext_id],
            |r| r.get::<_, u32>(0),
        )
        .optional()?
        .unwrap_or(0))
}

impl FondationStore {
    /// Runs the steps of `ext_id` above its stored version, each with its version bump in one
    /// transaction. `steps` are `(version, sql)` in increasing order. Returns the version the
    /// extension is at. A stored version above the last step is refused
    /// ([`StoreError::NewerSchema`]): a newer build wrote those tables.
    pub fn migrate_ext(&self, ext_id: &str, steps: &[(u32, &str)]) -> Result<u32, StoreError> {
        let supported = steps.last().map(|s| s.0).unwrap_or(0);
        let mut conn = self.conn.lock();
        let found = stored_version(&conn, ext_id)?;
        if found > supported {
            return Err(StoreError::NewerSchema { found, supported });
        }
        let mut at = found;
        for (version, sql) in steps.iter().filter(|(v, _)| *v > found) {
            let tx = conn.transaction()?;
            tx.execute_batch(sql)?;
            tx.execute(
                "INSERT INTO ext_schema(ext_id, version) VALUES (?1, ?2)
                 ON CONFLICT(ext_id) DO UPDATE SET version = excluded.version",
                params![ext_id, version],
            )?;
            tx.commit()?;
            tracing::info!(
                ext_id,
                from_version = at,
                to_version = *version,
                "ext_schema_migrated"
            );
            at = *version;
        }
        Ok(at)
    }

    /// Runs `f` in one write transaction on the single writer, committed when `f` succeeds.
    pub fn with_ext_writer<R>(
        &self,
        _ext_id: &str,
        f: impl FnOnce(&Transaction) -> rusqlite::Result<R>,
    ) -> Result<R, StoreError> {
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;
        let out = f(&tx)?;
        tx.commit()?;
        Ok(out)
    }

    /// Runs `f` on a pooled read connection, inside a read transaction.
    pub fn with_ext_reader<R>(
        &self,
        _ext_id: &str,
        f: impl FnOnce(&Connection) -> rusqlite::Result<R>,
    ) -> Result<R, StoreError> {
        let conn = self.readers.get()?;
        Ok(f(&conn)?)
    }

    /// A setting the core owns (an extension's enabled flag...). Stored as `core:{key}` in
    /// `kv_settings`, out of reach of `/api/kv`, whose rows are `kv:{key}`.
    pub fn get_core_setting(&self, key: &str) -> Result<Option<serde_json::Value>, StoreError> {
        let conn = self.readers.get()?;
        let json: Option<String> = conn
            .query_row(
                "SELECT json FROM kv_settings WHERE key = ?1",
                params![format!("core:{key}")],
                |r| r.get(0),
            )
            .optional()?;
        Ok(json.map(|j| serde_json::from_str(&j)).transpose()?)
    }

    pub fn put_core_setting(
        &self,
        key: &str,
        value: &serde_json::Value,
        now_ms: i64,
    ) -> Result<(), StoreError> {
        self.conn.lock().execute(
            "INSERT INTO kv_settings(key, json, updated_at) VALUES(?1, ?2, ?3)
             ON CONFLICT(key) DO UPDATE SET json=excluded.json, updated_at=excluded.updated_at",
            params![format!("core:{key}"), serde_json::to_string(value)?, now_ms],
        )?;
        Ok(())
    }
}

#[cfg(test)]
#[path = "ext_schema_tests.rs"]
mod tests;
