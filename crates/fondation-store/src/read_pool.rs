//! Read-only SQLite connections next to the single writer (PERF1). The database is in WAL
//! mode, so a reader sees the last committed transaction and never waits for the writer: a
//! long write (a big turn, a fork, `reclaim_space`) no longer holds every page, shell and list
//! read behind the writer's mutex.
//!
//! Each read runs in one read transaction, so all its statements see the same commit (the
//! shell's thread list and its `cursor_seq` stay in step). A read that must see rows of a write
//! still in progress stays on the writer connection, inside that write's transaction.

use std::ops::Deref;
use std::path::PathBuf;
use std::time::Duration;

use parking_lot::Mutex;
use rusqlite::{Connection, OpenFlags};

use crate::StoreError;

/// Idle read connections kept open. Readers past this many at once open their own connection,
/// closed when the read ends.
const IDLE_READERS: usize = 4;

/// A checkpoint that truncates the WAL can make a reader wait a moment; never fail a read on it.
const READER_BUSY_TIMEOUT: Duration = Duration::from_secs(5);

pub(crate) struct ReadPool {
    db_path: PathBuf,
    idle: Mutex<Vec<Connection>>,
}

impl ReadPool {
    pub(crate) fn new(db_path: PathBuf) -> Self {
        Self {
            db_path,
            idle: Mutex::new(Vec::new()),
        }
    }

    /// A read connection, inside a read transaction that ends when it is dropped.
    pub(crate) fn get(&self) -> Result<ReadConn<'_>, StoreError> {
        let idle = self.idle.lock().pop();
        let conn = match idle {
            Some(c) => c,
            None => self.open()?,
        };
        conn.execute_batch("BEGIN DEFERRED")?;
        Ok(ReadConn {
            pool: self,
            conn: Some(conn),
        })
    }

    fn open(&self) -> Result<Connection, StoreError> {
        // Opened read-write (WAL readers need the shared-memory index) but `query_only`: a
        // read method that tried to write would fail instead of writing outside the writer.
        let conn = Connection::open_with_flags(
            &self.db_path,
            OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?;
        conn.busy_timeout(READER_BUSY_TIMEOUT)?;
        conn.execute_batch("PRAGMA query_only = ON;")?;
        Ok(conn)
    }
}

/// One pooled read connection; derefs to [`Connection`].
pub(crate) struct ReadConn<'a> {
    pool: &'a ReadPool,
    conn: Option<Connection>,
}

impl Deref for ReadConn<'_> {
    type Target = Connection;

    fn deref(&self) -> &Connection {
        self.conn
            .as_ref()
            .expect("read connection taken only on drop")
    }
}

impl Drop for ReadConn<'_> {
    fn drop(&mut self) {
        let Some(conn) = self.conn.take() else { return };
        // Ends the read snapshot so the next read sees newer commits. A connection left in a
        // transaction (a failed rollback) is closed instead of going back to the pool.
        if conn.execute_batch("ROLLBACK").is_ok() && conn.is_autocommit() {
            let mut idle = self.pool.idle.lock();
            if idle.len() < IDLE_READERS {
                idle.push(conn);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use crate::tests::{item, seeded_store};
    use fondation_protocol::TurnItemKind;
    use rusqlite::params;
    use std::time::Instant;

    fn ordinals(store: &crate::FondationStore) -> Vec<u64> {
        let page = store.get_thread_page("t1", None, 200).unwrap();
        page.items.iter().map(|i| i.ordinal).collect()
    }

    /// PERF1: a read never waits for a long write on the writer connection; it sees the last
    /// commit, and the write once it commits.
    #[test]
    fn a_long_write_does_not_block_readers_and_commits_are_seen() {
        let dir = tempfile::tempdir().unwrap();
        let store = seeded_store(dir.path());
        let before = ordinals(&store);
        let (started_tx, started_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        let writer = &store;
        std::thread::scope(|s| {
            s.spawn(move || {
                let mut conn = writer.conn.lock();
                let tx = conn.transaction().unwrap();
                let it = item(
                    "t1",
                    90,
                    TurnItemKind::SystemNotice {
                        level: "info".into(),
                        message: "late".into(),
                    },
                );
                tx.execute(
                    "INSERT INTO proj_turn_items(id, thread_id, ordinal, payload, updated_at)
                     VALUES(?1, ?2, ?3, ?4, ?5)",
                    params![it.id, "t1", 90, rmp_serde::to_vec_named(&it).unwrap(), 1],
                )
                .unwrap();
                started_tx.send(()).unwrap();
                release_rx.recv().unwrap();
                tx.commit().unwrap();
            });
            started_rx.recv().unwrap();
            let t = Instant::now();
            assert_eq!(ordinals(&store), before, "the uncommitted row stays unseen");
            assert!(store.get_shell_snapshot(crate::tests::test_env()).is_ok());
            assert!(
                t.elapsed().as_secs() < 2,
                "reads ran while the writer was busy"
            );
            release_tx.send(()).unwrap();
        });
        let mut after = before.clone();
        after.push(90);
        assert_eq!(ordinals(&store), after, "the next read sees the commit");
    }

    /// Readers are query-only: a stray write on one fails instead of bypassing the writer.
    #[test]
    fn readers_refuse_writes() {
        let dir = tempfile::tempdir().unwrap();
        let store = seeded_store(dir.path());
        let conn = store.readers.get().unwrap();
        assert!(conn.execute("DELETE FROM proj_threads", []).is_err());
    }
}
