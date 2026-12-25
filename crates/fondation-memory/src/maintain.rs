//! Upkeep of the store, once a night: duplicates merged, unused episodic memories hidden.
//! Nothing is deleted: a merged memory is closed like a superseded one, a hidden one stays
//! valid in the history and comes back when it is edited, pinned, approved or said again.

use std::collections::HashMap;

use rusqlite::params;
use serde::Serialize;

use crate::embed::cosine;
use crate::store::{embedding_in, in_scope, supersede};
use crate::text::subject_key;
use crate::{Memory, MemoryStore, Result, Status};

/// Same scope and subject, cosine above this: one fact written twice.
pub const DUPLICATE_SIMILARITY: f32 = 0.92;
/// An episodic memory unused for this long is hidden.
pub const DECAY_MS: i64 = 90 * 24 * 60 * 60 * 1000;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
pub struct Upkeep {
    pub merged: usize,
    pub hidden: usize,
}

impl MemoryStore {
    /// The nightly pass.
    ///
    /// - **Merge**: among live memories of one scope, subject and status, those closer than
    ///   [`DUPLICATE_SIMILARITY`] to the one kept are closed. The user's memory is kept first,
    ///   then the newest; a memory the user wrote is never closed. Different subjects never
    ///   merge, however close the texts.
    /// - **Decay**: active episodic memories not written, edited nor used for [`DECAY_MS`] are
    ///   hidden, except pinned ones and those the user wrote.
    pub fn maintain(&self, now: i64) -> Result<Upkeep> {
        let scopes = self.scopes()?;
        let mut c = self.conn.lock();
        let tx = c.transaction()?;
        let mut out = Upkeep::default();
        for scope in scopes {
            let live = in_scope(&tx, &scope, "valid_to IS NULL AND subject != ''")?;
            let mut groups: HashMap<(Status, String), Vec<Memory>> = HashMap::new();
            for m in live {
                if m.status != Status::Rejected {
                    groups
                        .entry((m.status, subject_key(&m.subject)))
                        .or_default()
                        .push(m);
                }
            }
            for mut group in groups.into_values().filter(|g| g.len() > 1) {
                // Newest first already; the sort is stable.
                group.sort_by_key(|m| !m.written_by_user());
                let keep = &group[0];
                let Some(kept) = embedding_in(&tx, &keep.id)? else {
                    continue;
                };
                for old in group[1..].iter().filter(|m| !m.written_by_user()) {
                    let Some(v) = embedding_in(&tx, &old.id)? else {
                        continue;
                    };
                    if cosine(&kept, &v) <= DUPLICATE_SIMILARITY {
                        continue;
                    }
                    supersede(&tx, &old.id, &keep.id, now)?;
                    tx.execute(
                        "UPDATE memories SET pinned = MAX(pinned, ?2) WHERE id = ?1",
                        params![keep.id, old.pinned as i64],
                    )?;
                    out.merged += 1;
                }
            }
        }
        out.hidden = tx.execute(
            "UPDATE memories SET hidden_at = ?1 WHERE kind = 'episodic' AND status = 'active' \
             AND valid_to IS NULL AND hidden_at IS NULL AND pinned = 0 AND source != 'user' \
             AND MAX(COALESCE(last_used_at, 0), updated_at, valid_from) < ?2",
            params![now, now - DECAY_MS],
        )?;
        tx.commit()?;
        if out != Upkeep::default() {
            self.changed();
        }
        Ok(out)
    }
}
