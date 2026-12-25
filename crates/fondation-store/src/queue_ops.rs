//! Queued follow-up messages of a thread: list, remove, edit, reorder,
//! and take one out to send it now. The queue itself is filled by `DomainEvent::TurnQueued` and drained
//! by `pop_queued_turn`; these helpers keep `ThreadSummary.queued_turns` in step with the table.

use super::*;

impl FondationStore {
    /// Messages of `thread_id` that wait outside this queue (the inbox of a bot): they count in
    /// `ThreadSummary.queued_turns` at its next commit. `true` when the number changed.
    pub fn set_waiting_elsewhere(&self, thread_id: &str, n: u32) -> bool {
        self.waiting_elsewhere
            .lock()
            .insert(thread_id.into(), n)
            .unwrap_or(0)
            != n
    }

    pub(crate) fn waiting_elsewhere(&self, thread_id: &str) -> i64 {
        let waiting = self.waiting_elsewhere.lock();
        waiting.get(thread_id).copied().unwrap_or(0).into()
    }

    /// Queued messages of a thread, oldest (next to send) first.
    pub fn list_queued_turns(&self, thread_id: &str) -> Result<Vec<QueuedTurn>, StoreError> {
        let conn = self.readers.get()?;
        let mut stmt =
            conn.prepare("SELECT payload FROM turn_queue WHERE thread_id = ?1 ORDER BY id ASC")?;
        let rows = stmt.query_map(params![thread_id], |r| r.get::<_, Vec<u8>>(0))?;
        let mut out = Vec::new();
        for row in rows {
            out.extend(decode_row::<QueuedTurn>("turn_queue", &row?));
        }
        Ok(out)
    }

    /// The next queued message of the thread, left in the queue. An unreadable head row is
    /// dropped (and logged) instead of blocking every later message.
    pub fn peek_queued_turn(&self, thread_id: &str) -> Result<Option<QueuedTurn>, StoreError> {
        let mut cache = self.state_cache.lock();
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;
        let mut dropped = false;
        let head = loop {
            let row: Option<(i64, Vec<u8>)> = tx
                .query_row(
                    "SELECT id, payload FROM turn_queue WHERE thread_id = ?1 ORDER BY id ASC LIMIT 1",
                    params![thread_id],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?;
            let Some((id, blob)) = row else { break None };
            match rmp_serde::from_slice::<QueuedTurn>(&blob) {
                Ok(q) => break Some(q),
                Err(e) => {
                    tracing::warn!(thread_id, row_id = id, error = %e, "queued_turn_undecodable_dropped");
                    tx.execute("DELETE FROM turn_queue WHERE id = ?1", params![id])?;
                    dropped = true;
                }
            }
        };
        if dropped {
            sync_queued_count(&tx, thread_id)?;
        }
        tx.commit()?;
        if dropped {
            refresh_queue_cache(&mut cache, &conn, thread_id);
        }
        Ok(head)
    }

    /// Removes one queued message and returns it (None when it is no longer queued). The row
    /// leaves in one transaction: of two concurrent takers (drain and "Send now"), one gets it.
    pub fn take_queued_turn(
        &self,
        thread_id: &str,
        run_id: &str,
    ) -> Result<Option<QueuedTurn>, StoreError> {
        let mut cache = self.state_cache.lock();
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;
        let row: Option<(i64, Vec<u8>)> = tx
            .query_row(
                "SELECT id, payload FROM turn_queue WHERE thread_id = ?1 AND run_id = ?2 ORDER BY id ASC LIMIT 1",
                params![thread_id, run_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let Some((id, blob)) = row else {
            return Ok(None);
        };
        tx.execute("DELETE FROM turn_queue WHERE id = ?1", params![id])?;
        let q = decode_row::<QueuedTurn>("turn_queue", &blob);
        sync_queued_count(&tx, thread_id)?;
        tx.commit()?;
        refresh_queue_cache(&mut cache, &conn, thread_id);
        Ok(q)
    }

    /// Replaces the text of a queued message.
    pub fn update_queued_turn_text(
        &self,
        thread_id: &str,
        run_id: &str,
        text: &str,
    ) -> Result<bool, StoreError> {
        self.update_queued_turn(thread_id, run_id, text, None)
    }

    /// Replaces the text and, when `keep_attachments` is given, keeps only those attachments (by blake3
    /// hash) `ComposerQueuedEdit` "Remove <name>" on the queued message's files.
    pub fn update_queued_turn(
        &self,
        thread_id: &str,
        run_id: &str,
        text: &str,
        keep_attachments: Option<&[String]>,
    ) -> Result<bool, StoreError> {
        let mut cache = self.state_cache.lock();
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;
        let row: Option<(i64, Vec<u8>)> = tx
            .query_row(
                "SELECT id, payload FROM turn_queue WHERE thread_id = ?1 AND run_id = ?2 LIMIT 1",
                params![thread_id, run_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let Some((id, blob)) = row else {
            return Ok(false);
        };
        let mut q: QueuedTurn = rmp_serde::from_slice(&blob)?;
        q.text = text.to_string();
        if let Some(keep) = keep_attachments {
            q.attachments
                .retain(|a| keep.iter().any(|h| h == &a.hash_blake3));
        }
        tx.execute(
            "UPDATE turn_queue SET payload = ?1 WHERE id = ?2",
            params![rmp_serde::to_vec_named(&q)?, id],
        )?;
        tx.commit()?;
        refresh_queue_cache(&mut cache, &conn, thread_id);
        Ok(true)
    }

    /// Moves a queued message before `before_run_id` (None = to the end) Move up / Move down.
    pub fn move_queued_turn(
        &self,
        thread_id: &str,
        run_id: &str,
        before_run_id: Option<&str>,
    ) -> Result<bool, StoreError> {
        let mut cache = self.state_cache.lock();
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;
        let mut rows: Vec<(String, Vec<u8>, i64)> = {
            let mut stmt =
                tx.prepare("SELECT run_id, payload, created_at FROM turn_queue WHERE thread_id = ?1 ORDER BY id ASC")?;
            let it = stmt.query_map(params![thread_id], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
            })?;
            it.collect::<Result<_, _>>()?
        };
        let Some(from) = rows.iter().position(|r| r.0 == run_id) else {
            return Ok(false);
        };
        if before_run_id == Some(run_id) {
            return Ok(false);
        }
        let moved = rows.remove(from);
        let to = match before_run_id {
            Some(b) => match rows.iter().position(|r| r.0 == b) {
                Some(i) => i,
                None => return Ok(false),
            },
            None => rows.len(),
        };
        rows.insert(to, moved);
        tx.execute(
            "DELETE FROM turn_queue WHERE thread_id = ?1",
            params![thread_id],
        )?;
        for (rid, payload, created) in rows {
            tx.execute(
                "INSERT INTO turn_queue(thread_id, run_id, payload, created_at) VALUES(?1, ?2, ?3, ?4)",
                params![thread_id, rid, payload, created],
            )?;
        }
        tx.commit()?;
        refresh_queue_cache(&mut cache, &conn, thread_id);
        Ok(true)
    }
}

/// Updates the cached orchestrator state for a queue change instead of dropping it: the next
/// dispatch no longer rebuilds every thread's history under the dispatch lock (B17). The
/// thread's queue and its `queued_turns` are read back from SQLite; on any read error the cache
/// is dropped and rebuilt on the next load.
pub(crate) fn refresh_queue_cache(
    cache: &mut Option<Arc<OrchestratorState>>,
    conn: &Connection,
    thread_id: &str,
) {
    let Some(st) = cache.as_mut() else { return };
    let read = || -> Result<(Vec<QueuedTurn>, Option<ThreadSummary>), StoreError> {
        let mut stmt =
            conn.prepare("SELECT payload FROM turn_queue WHERE thread_id = ?1 ORDER BY id ASC")?;
        let mut queued = Vec::new();
        for row in stmt.query_map(params![thread_id], |r| r.get::<_, Vec<u8>>(0))? {
            queued.extend(decode_row::<QueuedTurn>("turn_queue", &row?));
        }
        let thread = conn
            .query_row(
                "SELECT payload FROM proj_threads WHERE id = ?1",
                params![thread_id],
                |r| r.get::<_, Vec<u8>>(0),
            )
            .optional()?
            .and_then(|b| decode_row::<ThreadSummary>("proj_threads", &b));
        Ok((queued, thread))
    };
    match read() {
        Ok((queued, thread)) => {
            let st = Arc::make_mut(st);
            if queued.is_empty() {
                st.queued_turns.remove(thread_id);
            } else {
                st.queued_turns.insert(thread_id.to_string(), queued);
            }
            if let Some(t) = thread {
                st.threads.insert(t.id.clone(), t);
            }
        }
        Err(e) => {
            tracing::warn!(thread_id, error = %e, "queue_cache_refresh_failed");
            *cache = None;
        }
    }
}

/// Sets `queued_turns` of the thread summary to the number of rows left in the queue (B14: the
/// count is always recomputed from the table, never incremented, so it cannot drift).
pub(crate) fn sync_queued_count(
    tx: &rusqlite::Transaction<'_>,
    thread_id: &str,
) -> Result<(), StoreError> {
    let n: i64 = tx.query_row(
        "SELECT COUNT(*) FROM turn_queue WHERE thread_id = ?1",
        params![thread_id],
        |r| r.get(0),
    )?;
    if let Some(tblob) = tx
        .query_row(
            "SELECT payload FROM proj_threads WHERE id = ?1",
            params![thread_id],
            |r| r.get::<_, Vec<u8>>(0),
        )
        .optional()?
        && let Ok(mut t) = rmp_serde::from_slice::<ThreadSummary>(&tblob)
    {
        t.queued_turns = n as u32;
        tx.execute(
            "UPDATE proj_threads SET payload = ?1 WHERE id = ?2",
            params![rmp_serde::to_vec_named(&t)?, thread_id],
        )?;
    }
    Ok(())
}
