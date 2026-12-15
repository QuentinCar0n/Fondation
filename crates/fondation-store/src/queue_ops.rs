//! Queued follow-up messages of a thread (T3 mobile `ThreadQueueSheet`): list, remove, edit, reorder,
//! and take one out to send it now. The queue itself is filled by `DomainEvent::TurnQueued` and drained
//! by `pop_queued_turn`; these helpers keep `ThreadSummary.queued_turns` in step with the table.

use super::*;

impl FondationStore {
    /// Queued messages of a thread, oldest (next to send) first.
    pub fn list_queued_turns(&self, thread_id: &str) -> Result<Vec<QueuedTurn>, StoreError> {
        let conn = self.conn.lock();
        let mut stmt =
            conn.prepare("SELECT payload FROM turn_queue WHERE thread_id = ?1 ORDER BY id ASC")?;
        let rows = stmt.query_map(params![thread_id], |r| r.get::<_, Vec<u8>>(0))?;
        let mut out = Vec::new();
        for row in rows {
            out.push(rmp_serde::from_slice::<QueuedTurn>(&row?)?);
        }
        Ok(out)
    }

    /// Removes one queued message and returns it (None when it is no longer queued).
    pub fn take_queued_turn(
        &self,
        thread_id: &str,
        run_id: &str,
    ) -> Result<Option<QueuedTurn>, StoreError> {
        let mut cache = self.state_cache.lock();
        *cache = None;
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
        let q: QueuedTurn = rmp_serde::from_slice(&blob)?;
        sync_queued_count(&tx, thread_id)?;
        tx.commit()?;
        Ok(Some(q))
    }

    /// Replaces the text of a queued message (T3 "Editing queued message" saved from the composer).
    pub fn update_queued_turn_text(
        &self,
        thread_id: &str,
        run_id: &str,
        text: &str,
    ) -> Result<bool, StoreError> {
        self.update_queued_turn(thread_id, run_id, text, None)
    }

    /// Replaces the text and, when `keep_attachments` is given, keeps only those attachments (by blake3
    /// hash), like T3 `ComposerQueuedEdit` "Remove <name>" on the queued message's files.
    pub fn update_queued_turn(
        &self,
        thread_id: &str,
        run_id: &str,
        text: &str,
        keep_attachments: Option<&[String]>,
    ) -> Result<bool, StoreError> {
        let mut cache = self.state_cache.lock();
        *cache = None;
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
        Ok(true)
    }

    /// Moves a queued message before `before_run_id` (None = to the end), like T3 Move up / Move down.
    pub fn move_queued_turn(
        &self,
        thread_id: &str,
        run_id: &str,
        before_run_id: Option<&str>,
    ) -> Result<bool, StoreError> {
        let mut cache = self.state_cache.lock();
        *cache = None;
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
        Ok(true)
    }
}

/// Sets `queued_turns` of the thread summary to the number of rows left in the queue.
fn sync_queued_count(tx: &rusqlite::Transaction<'_>, thread_id: &str) -> Result<(), StoreError> {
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
