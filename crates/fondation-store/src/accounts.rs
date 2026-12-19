//! Accounts made in Fondation (several Claude and Codex accounts). Main accounts (the user's
//! own folders) and external instances are never stored: the daemon lists them from the
//! provider configs.

use fondation_protocol::SharedItem;
use rusqlite::{OptionalExtension, Row, params};

use crate::{FondationStore, StoreError};

/// Core migration 4.
pub(crate) const SQL: &str = "CREATE TABLE IF NOT EXISTS accounts(
    id TEXT PRIMARY KEY,
    provider TEXT NOT NULL,
    label TEXT NOT NULL,
    color TEXT,
    config_dir TEXT NOT NULL,
    shared_json TEXT NOT NULL,
    instance_id TEXT NOT NULL UNIQUE,
    created_at INTEGER NOT NULL,
    last_used_at INTEGER
);";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountRow {
    pub id: String,
    pub provider: String,
    pub label: String,
    pub color: Option<String>,
    pub config_dir: String,
    pub shared: Vec<SharedItem>,
    pub instance_id: String,
    pub created_at_ms: i64,
    pub last_used_at_ms: Option<i64>,
}

const COLUMNS: &str =
    "id, provider, label, color, config_dir, shared_json, instance_id, created_at, last_used_at";

fn row(r: &Row<'_>) -> rusqlite::Result<(AccountRow, String)> {
    Ok((
        AccountRow {
            id: r.get(0)?,
            provider: r.get(1)?,
            label: r.get(2)?,
            color: r.get(3)?,
            config_dir: r.get(4)?,
            shared: Vec::new(),
            instance_id: r.get(6)?,
            created_at_ms: r.get(7)?,
            last_used_at_ms: r.get(8)?,
        },
        r.get(5)?,
    ))
}

/// A stored list of items; an item a newer build wrote and this one does not know is dropped.
fn with_shared((mut a, json): (AccountRow, String)) -> AccountRow {
    a.shared = serde_json::from_str::<Vec<serde_json::Value>>(&json)
        .unwrap_or_default()
        .into_iter()
        .filter_map(|v| serde_json::from_value(v).ok())
        .collect();
    a
}

impl FondationStore {
    /// Every stored account, oldest first.
    pub fn list_accounts(&self) -> Result<Vec<AccountRow>, StoreError> {
        let conn = self.readers.get()?;
        let mut stmt = conn.prepare(&format!(
            "SELECT {COLUMNS} FROM accounts ORDER BY created_at ASC, id ASC"
        ))?;
        let rows = stmt.query_map([], row)?;
        let mut out = Vec::new();
        for r in rows {
            out.push(with_shared(r?));
        }
        Ok(out)
    }

    pub fn get_account(&self, id: &str) -> Result<Option<AccountRow>, StoreError> {
        let conn = self.readers.get()?;
        Ok(conn
            .query_row(
                &format!("SELECT {COLUMNS} FROM accounts WHERE id = ?1"),
                params![id],
                row,
            )
            .optional()?
            .map(with_shared))
    }

    pub fn upsert_account(&self, a: &AccountRow) -> Result<(), StoreError> {
        let shared = serde_json::to_string(&a.shared)?;
        self.conn.lock().execute(
            &format!(
                "INSERT INTO accounts({COLUMNS}) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                 ON CONFLICT(id) DO UPDATE SET provider = excluded.provider,
                   label = excluded.label, color = excluded.color,
                   config_dir = excluded.config_dir, shared_json = excluded.shared_json,
                   instance_id = excluded.instance_id, created_at = excluded.created_at,
                   last_used_at = excluded.last_used_at"
            ),
            params![
                a.id,
                a.provider,
                a.label,
                a.color,
                a.config_dir,
                shared,
                a.instance_id,
                a.created_at_ms,
                a.last_used_at_ms
            ],
        )?;
        Ok(())
    }

    /// True when a row was deleted.
    pub fn delete_account(&self, id: &str) -> Result<bool, StoreError> {
        let n = self
            .conn
            .lock()
            .execute("DELETE FROM accounts WHERE id = ?1", params![id])?;
        Ok(n > 0)
    }

    /// Notes that a turn started on the account of `instance_id` (no-op for other instances).
    pub fn touch_account_instance(&self, instance_id: &str, now_ms: i64) -> Result<(), StoreError> {
        self.conn.lock().execute(
            "UPDATE accounts SET last_used_at = ?2 WHERE instance_id = ?1",
            params![instance_id, now_ms],
        )?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(id: &str, shared: Vec<SharedItem>) -> AccountRow {
        AccountRow {
            id: id.into(),
            provider: "claude".into(),
            label: "Work".into(),
            color: Some("#3b82f6".into()),
            config_dir: format!("/d/accounts/{id}"),
            shared,
            instance_id: id.into(),
            created_at_ms: 5,
            last_used_at_ms: None,
        }
    }

    #[test]
    fn account_rows_round_trip_and_delete() {
        let dir = tempfile::tempdir().unwrap();
        let store = FondationStore::open(&dir.path().join("db")).unwrap();
        let row = sample("acc_1", vec![SharedItem::Memory, SharedItem::Mcp]);
        store.upsert_account(&row).unwrap();
        assert_eq!(store.get_account("acc_1").unwrap(), Some(row.clone()));
        let mut second = sample("acc_2", SharedItem::ALL.to_vec());
        second.created_at_ms = 9;
        store.upsert_account(&second).unwrap();
        assert_eq!(
            store
                .list_accounts()
                .unwrap()
                .iter()
                .map(|a| a.id.as_str())
                .collect::<Vec<_>>(),
            vec!["acc_1", "acc_2"]
        );
        store.touch_account_instance("acc_1", 99).unwrap();
        store.touch_account_instance("claude-default", 99).unwrap();
        assert_eq!(
            store.get_account("acc_1").unwrap().unwrap().last_used_at_ms,
            Some(99)
        );
        assert!(store.delete_account("acc_1").unwrap());
        assert!(!store.delete_account("acc_1").unwrap());
        assert_eq!(store.get_account("acc_1").unwrap(), None);
    }
}
