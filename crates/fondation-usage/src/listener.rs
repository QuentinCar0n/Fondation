//! Keeps the usage ledger in step with committed events, after each commit.
//!
//! The core used to write the ledger inside its event transaction. The listener writes it
//! right after the commit instead, in its own transaction: a ledger failure never rolls back
//! an event. Its cursor (client kv `ext/usage/cursor`, row `kv:ext/usage/cursor`, the last event seq it applied) lets it catch
//! up after a restart; replays are harmless because every ledger write is keyed by `turn_id`
//! and finishes a row once.

use std::sync::Arc;

use fondation_protocol::{DomainEvent, TurnItemKind};
use fondation_store::{CommitListener, FondationStore, StoreError};
use rusqlite::params;

use crate::ledger::{self, EXT_ID};
use crate::scan::now_epoch_ms;

/// kv key of the last event seq the listener applied.
pub const CURSOR_KEY: &str = "ext/usage/cursor";
/// Events read per page while catching up.
const CATCH_UP_PAGE: usize = 500;

/// The usage ledger's [`CommitListener`].
pub struct UsageListener;

impl UsageListener {
    /// Brings the usage tables to this build's schema, catches up from the cursor and
    /// registers the listener on `store`. The one-time backfill is left to
    /// [`spawn_backfill`], off the boot path.
    pub fn install(store: &Arc<FondationStore>) -> Arc<UsageListener> {
        if let Err(e) = ledger::migrate(store) {
            tracing::error!(error = %e, "usage_tables_migrate_failed");
        }
        let l = Arc::new(UsageListener);
        if let Err(e) = l.catch_up(store) {
            tracing::warn!(error = %e, "usage_ledger_catch_up_failed");
        }
        store.add_commit_listener(l.clone());
        l
    }

    /// Applies the stored events after the cursor. A store without a cursor (first start of
    /// this build) starts at the newest event: the backfill covers the history before it.
    pub fn catch_up(&self, store: &FondationStore) -> Result<usize, StoreError> {
        let Some(mut cursor) = cursor(store)? else {
            let newest = store.events_after(0, usize::MAX)?.last().map_or(0, |e| e.0);
            store.put_kv(CURSOR_KEY, &serde_json::json!(newest), now_epoch_ms())?;
            return Ok(0);
        };
        let mut applied = 0;
        loop {
            let page = store.events_after(cursor, CATCH_UP_PAGE)?;
            let Some(last) = page.last().map(|e| e.0) else {
                break;
            };
            for (seq, at, ev) in &page {
                self.apply(store, *seq, ev, *at)?;
                applied += 1;
            }
            cursor = last;
        }
        Ok(applied)
    }

    /// Writes the ledger for one event and moves the cursor, in one transaction.
    fn apply(
        &self,
        store: &FondationStore,
        seq: u64,
        ev: &DomainEvent,
        now_ms: i64,
    ) -> Result<(), StoreError> {
        store.with_ext_writer(EXT_ID, |tx| {
            match ev {
                DomainEvent::ThreadUpserted(t) => {
                    ledger::on_thread_upserted(tx, t, now_ms).map_err(to_sqlite)?
                }
                DomainEvent::TurnItemUpserted(item) => {
                    if let TurnItemKind::Checkpoint { added, removed, .. } = &item.kind {
                        ledger::on_checkpoint(tx, item, *added, *removed).map_err(to_sqlite)?;
                    }
                }
                _ => {}
            }
            tx.execute(
                "INSERT INTO kv_settings(key, json, updated_at) VALUES(?1, ?2, ?3)
                 ON CONFLICT(key) DO UPDATE SET json = excluded.json, updated_at = excluded.updated_at
                 WHERE CAST(kv_settings.json AS INTEGER) < CAST(excluded.json AS INTEGER)",
                params![format!("kv:{CURSOR_KEY}"), seq.to_string(), now_ms],
            )?;
            Ok(())
        })
    }
}

fn to_sqlite(e: StoreError) -> rusqlite::Error {
    match e {
        StoreError::Sqlite(e) => e,
        other => rusqlite::Error::ToSqlConversionFailure(Box::new(other)),
    }
}

fn cursor(store: &FondationStore) -> Result<Option<u64>, StoreError> {
    Ok(store.get_kv(CURSOR_KEY)?.and_then(|v| v.as_u64()))
}

/// Whether the event changes the ledger.
fn touches_ledger(ev: &DomainEvent) -> bool {
    match ev {
        DomainEvent::ThreadUpserted(_) => true,
        DomainEvent::TurnItemUpserted(item) => {
            matches!(item.kind, TurnItemKind::Checkpoint { .. })
        }
        _ => false,
    }
}

impl CommitListener for UsageListener {
    fn after_commit(&self, store: &FondationStore, events: &[(u64, DomainEvent)], now_ms: i64) {
        for (seq, ev) in events.iter().filter(|(_, ev)| touches_ledger(ev)) {
            if let Err(e) = self.apply(store, *seq, ev, now_ms) {
                // Never fatal: the event is committed; the next catch-up retries it.
                tracing::warn!(error = %e, seq, "usage_ledger_write_failed");
            }
        }
    }
}

/// Fills the ledger from the turns stored before it existed, once, on its own thread so the
/// daemon start never waits for it.
pub fn spawn_backfill(store: Arc<FondationStore>) {
    let _ = std::thread::Builder::new()
        .name("fondation-usage-backfill".into())
        .spawn(
            move || match ledger::backfill_once(&store, now_epoch_ms()) {
                Ok(0) => {}
                Ok(rows) => tracing::info!(rows, "usage_ledger_backfilled"),
                Err(e) => tracing::warn!(error = %e, "usage_ledger_backfill_failed"),
            },
        );
}

/// Opens a store the way the daemon does: listener installed, backfill done (tests only).
#[cfg(test)]
pub(crate) fn open_for_test(dir: &std::path::Path) -> Arc<FondationStore> {
    let store = Arc::new(FondationStore::open(dir).unwrap());
    UsageListener::install(&store);
    ledger::backfill_once(&store, now_epoch_ms()).unwrap();
    store
}

#[cfg(test)]
#[path = "listener_tests.rs"]
mod tests;
