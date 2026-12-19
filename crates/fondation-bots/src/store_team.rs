//! Bot-to-bot chains (`bot_chains`, `bot_chain_entries`), see docs/bots/SPEC.md sections 5 and 10.
//!
//! A chain starts at the first `bot_send` made during the turn of a non-bot entry (its root).
//! Every `bot_send` of the chain takes one exchange; the counter lives in SQLite so a daemon
//! restart in the middle of a chain does not reset the 10-exchange guard.

use fondation_store::{FondationStore, StoreError};
use rusqlite::{OptionalExtension, params};

use crate::store_tables::EXT_ID;

/// Links a `bot_inbox` entry written by `bot_send` to its chain.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BotChainLink {
    pub chain_id: String,
    /// The exchange number that wrote the entry (1 for the first `bot_send` of the chain).
    pub hop: u32,
}

/// Bot chain reads and writes on the store's bots tables.
pub trait BotTeamTables {
    /// Returns the chain rooted at `root_inbox_id`, creating it on first call.
    fn bot_chain_open(&self, root_inbox_id: &str, now_ms: i64) -> Result<String, StoreError>;
    /// Takes one exchange from the chain. Returns the new count, or `None` when the chain is
    /// unknown, halted, or already at `max`.
    fn bot_chain_take_exchange(
        &self,
        chain_id: &str,
        max: u32,
        now_ms: i64,
    ) -> Result<Option<u32>, StoreError>;
    /// Halts the chain with `reason`. Returns `true` only for the call that halted it.
    fn bot_chain_halt(&self, chain_id: &str, reason: &str, now_ms: i64)
    -> Result<bool, StoreError>;
    /// Records the chain of an inbox entry. An entry belongs to one chain: a second link for
    /// the same entry is an error.
    fn bot_chain_link(&self, inbox_id: &str, link: &BotChainLink) -> Result<(), StoreError>;
    /// The chain link of an inbox entry, if `bot_send` wrote it.
    fn bot_chain_link_of(&self, inbox_id: &str) -> Result<Option<BotChainLink>, StoreError>;
    /// The bot's running inbox entry as `(inbox_id, source)`.
    fn bot_running_entry(&self, bot_id: &str) -> Result<Option<(String, String)>, StoreError>;
    /// Global stop: fails every pending `bot` entry and halts every open chain with
    /// `stopped`, in one transaction. Returns the number of entries failed.
    fn bot_team_global_stop(&self, now_ms: i64) -> Result<usize, StoreError>;
}

impl BotTeamTables for FondationStore {
    fn bot_chain_open(&self, root_inbox_id: &str, now_ms: i64) -> Result<String, StoreError> {
        let candidate = format!("chn_{}", uuid::Uuid::now_v7().simple());
        self.with_ext_writer(EXT_ID, |tx| {
            tx.execute(
                "INSERT OR IGNORE INTO bot_chains(id, root_inbox_id, exchanges, halted_reason, \
                 created_at, updated_at) VALUES(?1, ?2, 0, NULL, ?3, ?3)",
                params![candidate, root_inbox_id, now_ms],
            )?;
            tx.query_row(
                "SELECT id FROM bot_chains WHERE root_inbox_id = ?1",
                params![root_inbox_id],
                |r| r.get::<_, String>(0),
            )
        })
    }

    fn bot_chain_take_exchange(
        &self,
        chain_id: &str,
        max: u32,
        now_ms: i64,
    ) -> Result<Option<u32>, StoreError> {
        self.with_ext_writer(EXT_ID, |tx| {
            tx.query_row(
                "UPDATE bot_chains SET exchanges = exchanges + 1, updated_at = ?3 \
                 WHERE id = ?1 AND exchanges < ?2 AND halted_reason IS NULL RETURNING exchanges",
                params![chain_id, max, now_ms],
                |r| r.get::<_, u32>(0),
            )
            .optional()
        })
    }

    fn bot_chain_halt(
        &self,
        chain_id: &str,
        reason: &str,
        now_ms: i64,
    ) -> Result<bool, StoreError> {
        self.with_ext_writer(EXT_ID, |tx| {
            let n = tx.execute(
                "UPDATE bot_chains SET halted_reason = ?2, updated_at = ?3 \
                 WHERE id = ?1 AND halted_reason IS NULL",
                params![chain_id, reason, now_ms],
            )?;
            Ok(n > 0)
        })
    }

    fn bot_chain_link(&self, inbox_id: &str, link: &BotChainLink) -> Result<(), StoreError> {
        self.with_ext_writer(EXT_ID, |tx| {
            tx.execute(
                "INSERT INTO bot_chain_entries(inbox_id, chain_id, hop) VALUES(?1, ?2, ?3)",
                params![inbox_id, link.chain_id, link.hop],
            )?;
            Ok(())
        })
    }

    fn bot_chain_link_of(&self, inbox_id: &str) -> Result<Option<BotChainLink>, StoreError> {
        self.with_ext_writer(EXT_ID, |tx| {
            tx.query_row(
                "SELECT chain_id, hop FROM bot_chain_entries WHERE inbox_id = ?1",
                params![inbox_id],
                |r| {
                    Ok(BotChainLink {
                        chain_id: r.get(0)?,
                        hop: r.get(1)?,
                    })
                },
            )
            .optional()
        })
    }

    fn bot_running_entry(&self, bot_id: &str) -> Result<Option<(String, String)>, StoreError> {
        self.with_ext_writer(EXT_ID, |tx| {
            tx.query_row(
                "SELECT id, source FROM bot_inbox WHERE bot_id = ?1 AND state = 'running' \
                 ORDER BY started_at DESC, id DESC LIMIT 1",
                params![bot_id],
                |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
            )
            .optional()
        })
    }

    fn bot_team_global_stop(&self, now_ms: i64) -> Result<usize, StoreError> {
        self.with_ext_writer(EXT_ID, |tx| {
            let failed = tx.execute(
                "UPDATE bot_inbox SET state = 'failed', finished_at = ?1 \
                 WHERE state = 'pending' AND source = 'bot'",
                params![now_ms],
            )?;
            tx.execute(
                "UPDATE bot_chains SET halted_reason = 'stopped', updated_at = ?1 \
                 WHERE halted_reason IS NULL",
                params![now_ms],
            )?;
            Ok(failed)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store_tables::BotTables;
    use rusqlite::params;

    fn store() -> (tempfile::TempDir, FondationStore) {
        let dir = tempfile::tempdir().unwrap();
        let s = FondationStore::open(dir.path()).unwrap();
        (dir, s)
    }

    fn insert_entry(s: &FondationStore, id: &str, bot_id: &str, state: &str, source: &str) {
        s.with_bot_tables(|tx| {
            tx.execute(
                "INSERT INTO bot_inbox(id, bot_id, source, body, state, created_at, started_at) \
                 VALUES(?1, ?2, ?3, 'b', ?4, 1, CASE WHEN ?4 = 'running' THEN 2 END)",
                params![id, bot_id, source, state],
            )
        })
        .unwrap();
    }

    fn entry_state(s: &FondationStore, id: &str) -> (String, Option<i64>) {
        s.with_bot_tables(|tx| {
            tx.query_row(
                "SELECT state, finished_at FROM bot_inbox WHERE id = ?1",
                params![id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
        })
        .unwrap()
    }

    fn halted_reason(s: &FondationStore, chain_id: &str) -> Option<String> {
        s.with_bot_tables(|tx| {
            tx.query_row(
                "SELECT halted_reason FROM bot_chains WHERE id = ?1",
                params![chain_id],
                |r| r.get(0),
            )
        })
        .unwrap()
    }

    #[test]
    fn chain_grants_ten_exchanges_then_refuses() {
        let (_d, s) = store();
        let c = s.bot_chain_open("inb_root", 1).unwrap();
        assert!(c.starts_with("chn_"));
        for i in 1..=10 {
            assert_eq!(s.bot_chain_take_exchange(&c, 10, 2).unwrap(), Some(i));
        }
        assert_eq!(s.bot_chain_take_exchange(&c, 10, 3).unwrap(), None);
        assert_eq!(
            s.bot_chain_take_exchange("chn_unknown", 10, 3).unwrap(),
            None
        );
    }

    #[test]
    fn open_is_idempotent_per_root() {
        let (_d, s) = store();
        let a = s.bot_chain_open("inb_root", 1).unwrap();
        let b = s.bot_chain_open("inb_root", 2).unwrap();
        assert_eq!(a, b);
        let other = s.bot_chain_open("inb_other", 3).unwrap();
        assert_ne!(a, other);
    }

    #[test]
    fn chain_counter_survives_reopen() {
        let dir = tempfile::tempdir().unwrap();
        let s = FondationStore::open(dir.path()).unwrap();
        let c = s.bot_chain_open("inb_root", 1).unwrap();
        for i in 1..=4 {
            assert_eq!(s.bot_chain_take_exchange(&c, 10, 2).unwrap(), Some(i));
        }
        drop(s);
        let s = FondationStore::open(dir.path()).unwrap();
        assert_eq!(s.bot_chain_open("inb_root", 3).unwrap(), c);
        assert_eq!(s.bot_chain_take_exchange(&c, 10, 4).unwrap(), Some(5));
    }

    #[test]
    fn halted_chain_grants_nothing() {
        let (_d, s) = store();
        let c = s.bot_chain_open("inb_root", 1).unwrap();
        assert!(s.bot_chain_halt(&c, "limit", 2).unwrap());
        assert!(!s.bot_chain_halt(&c, "stopped", 3).unwrap());
        assert_eq!(halted_reason(&s, &c).as_deref(), Some("limit"));
        assert_eq!(s.bot_chain_take_exchange(&c, 10, 4).unwrap(), None);
    }

    #[test]
    fn link_round_trips_and_is_unique_per_entry() {
        let (_d, s) = store();
        assert_eq!(s.bot_chain_link_of("inb_x").unwrap(), None);
        let link = BotChainLink {
            chain_id: "chn_a".into(),
            hop: 3,
        };
        s.bot_chain_link("inb_x", &link).unwrap();
        assert_eq!(s.bot_chain_link_of("inb_x").unwrap(), Some(link.clone()));
        assert!(s.bot_chain_link("inb_x", &link).is_err());
    }

    #[test]
    fn global_stop_fails_pending_bot_entries_only() {
        let (_d, s) = store();
        insert_entry(&s, "b1", "bot_a", "pending", "bot");
        insert_entry(&s, "b2", "bot_a", "pending", "app");
        insert_entry(&s, "b3", "bot_b", "running", "bot");
        let open = s.bot_chain_open("inb_r1", 1).unwrap();
        let halted = s.bot_chain_open("inb_r2", 1).unwrap();
        assert!(s.bot_chain_halt(&halted, "limit", 2).unwrap());

        assert_eq!(s.bot_team_global_stop(9).unwrap(), 1);
        assert_eq!(entry_state(&s, "b1"), ("failed".into(), Some(9)));
        assert_eq!(entry_state(&s, "b2"), ("pending".into(), None));
        assert_eq!(entry_state(&s, "b3"), ("running".into(), None));
        assert_eq!(halted_reason(&s, &open).as_deref(), Some("stopped"));
        assert_eq!(halted_reason(&s, &halted).as_deref(), Some("limit"));
        assert_eq!(s.bot_chain_take_exchange(&open, 10, 10).unwrap(), None);
    }

    #[test]
    fn running_entry_is_found() {
        let (_d, s) = store();
        insert_entry(&s, "b1", "bot_b", "pending", "app");
        insert_entry(&s, "b3", "bot_b", "running", "bot");
        assert_eq!(
            s.bot_running_entry("bot_b").unwrap(),
            Some(("b3".into(), "bot".into()))
        );
        assert_eq!(s.bot_running_entry("bot_a").unwrap(), None);
    }
}
