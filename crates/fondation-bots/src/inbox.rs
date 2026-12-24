//! Persistent bot inbox: ordering, coalescing, duplicates, recovery after restart.

use crate::BotTables;
use crate::error::{BotsError, BotsResult};
use crate::store::{BotStore, from_snake, to_snake};
use rusqlite::{OptionalExtension, Row, Transaction, params};
use serde::{Deserialize, Serialize};

/// Heads the body of an entry re-queued after a daemon restart. Text for the model only: the
/// relaunch itself is marked by [`InboxEntry::relaunch_of`].
pub const RESTART_NOTE: &str = "Turn interrupted by a daemon restart. Resume from the journal.";
/// Relaunches one request gets across daemon restarts. An entry interrupted by a restart while
/// it already was the last allowed relaunch is marked `failed` instead of queued again.
pub const MAX_RELAUNCHES: usize = 2;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum InboxSource {
    App,
    Schedule,
    Bot,
    Imessage,
    Telegram,
    /// A proactive check (SPEC 13.2).
    Heartbeat,
    /// A morning or evening briefing (SPEC 13.3); `source_ref` is the slot.
    Briefing,
}

/// Where an entry was triggered from. A turn on a `Webhook` entry runs its computer tools in
/// Supervised mode at most (`policy::effective_mode`): text from an outside HTTP request never
/// gets more than carded actions.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum InboxOrigin {
    /// Typed in the app, a timed run, "Run now", another bot.
    #[default]
    Local,
    /// A webhook delivery (`/api/hooks/{token}`), or a pending entry one merged into.
    Webhook,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum InboxState {
    Pending,
    Running,
    Done,
    Failed,
    Interrupted,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InboxEntry {
    pub id: String,
    pub bot_id: String,
    pub source: InboxSource,
    pub source_ref: Option<String>,
    pub coalesce_key: Option<String>,
    pub body: String,
    pub state: InboxState,
    pub created_at: i64,
    pub started_at: Option<i64>,
    pub finished_at: Option<i64>,
    /// Set on an entry re-queued by [`BotStore::recover_after_restart`]: the id of the
    /// entry the restart interrupted.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub relaunch_of: Option<String>,
    #[serde(default)]
    pub origin: InboxOrigin,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NewInboxEntry {
    pub bot_id: String,
    pub source: InboxSource,
    pub source_ref: Option<String>,
    pub coalesce_key: Option<String>,
    pub body: String,
    pub origin: InboxOrigin,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PushOutcome {
    Created(InboxEntry),
    Coalesced(InboxEntry),
    Duplicate(InboxEntry),
}

impl PushOutcome {
    pub fn entry(&self) -> &InboxEntry {
        match self {
            Self::Created(e) | Self::Coalesced(e) | Self::Duplicate(e) => e,
        }
    }
}

const COLS: &str = "id, bot_id, source, source_ref, coalesce_key, body, state, created_at, \
    started_at, finished_at, relaunch_of, origin";

/// Raw row, converted outside the SQLite closure so enum errors stay typed.
struct Raw {
    id: String,
    bot_id: String,
    source: String,
    source_ref: Option<String>,
    coalesce_key: Option<String>,
    body: String,
    state: String,
    created_at: i64,
    started_at: Option<i64>,
    finished_at: Option<i64>,
    relaunch_of: Option<String>,
    origin: String,
}

impl Raw {
    fn read(r: &Row<'_>) -> rusqlite::Result<Self> {
        Ok(Self {
            id: r.get(0)?,
            bot_id: r.get(1)?,
            source: r.get(2)?,
            source_ref: r.get(3)?,
            coalesce_key: r.get(4)?,
            body: r.get(5)?,
            state: r.get(6)?,
            created_at: r.get(7)?,
            started_at: r.get(8)?,
            finished_at: r.get(9)?,
            relaunch_of: r.get(10)?,
            origin: r.get(11)?,
        })
    }

    fn into_entry(self) -> BotsResult<InboxEntry> {
        let origin = origin_of(&self.id, &self.origin);
        Ok(InboxEntry {
            id: self.id,
            bot_id: self.bot_id,
            source: from_snake(&self.source)?,
            source_ref: self.source_ref,
            coalesce_key: self.coalesce_key,
            body: self.body,
            state: from_snake(&self.state)?,
            created_at: self.created_at,
            started_at: self.started_at,
            finished_at: self.finished_at,
            relaunch_of: self.relaunch_of,
            origin,
        })
    }
}

/// Origin column value; one this version does not know fails closed as `Webhook`.
fn origin_of(id: &str, raw: &str) -> InboxOrigin {
    from_snake(raw).unwrap_or_else(|_| {
        tracing::warn!(inbox_id = %id, "bot_inbox_origin_unknown");
        InboxOrigin::Webhook
    })
}

fn select_one(tx: &Transaction<'_>, id: &str) -> rusqlite::Result<Option<Raw>> {
    tx.query_row(
        &format!("SELECT {COLS} FROM bot_inbox WHERE id = ?1"),
        params![id],
        Raw::read,
    )
    .optional()
}

fn must_select(tx: &Transaction<'_>, id: &str) -> rusqlite::Result<Raw> {
    select_one(tx, id)?.ok_or(rusqlite::Error::QueryReturnedNoRows)
}

fn new_id() -> String {
    format!("inb_{}", uuid::Uuid::now_v7().simple())
}

enum Pushed {
    Created(Raw),
    Coalesced(Raw),
    Duplicate(Raw),
}

impl BotStore {
    /// Writes the entry to SQLite (committed) before returning.
    /// A webhook entry merged into a pending one makes it a webhook entry: the strictest
    /// origin wins.
    pub fn push_inbox(&self, new: NewInboxEntry, now: i64) -> BotsResult<PushOutcome> {
        let source = to_snake(&new.source)?;
        let origin = to_snake(&new.origin)?;
        let pushed = self.fondation().with_bot_tables(|tx| {
            if new.source == InboxSource::App
                && let Some(r) = &new.source_ref
            {
                let dup = tx
                    .query_row(
                        &format!(
                            "SELECT {COLS} FROM bot_inbox WHERE bot_id = ?1 AND source = 'app' \
                             AND source_ref = ?2 ORDER BY created_at ASC, id ASC LIMIT 1"
                        ),
                        params![new.bot_id, r],
                        Raw::read,
                    )
                    .optional()?;
                if let Some(d) = dup {
                    return Ok(Pushed::Duplicate(d));
                }
            }
            if let Some(k) = new.coalesce_key.as_deref().filter(|k| !k.is_empty()) {
                let id: Option<String> = tx
                    .query_row(
                        "SELECT id FROM bot_inbox WHERE bot_id = ?1 AND state = 'pending' \
                         AND coalesce_key = ?2 ORDER BY created_at ASC, id ASC LIMIT 1",
                        params![new.bot_id, k],
                        |r| r.get(0),
                    )
                    .optional()?;
                if let Some(id) = id {
                    tx.execute(
                        "UPDATE bot_inbox SET body = ?2, \
                         origin = CASE WHEN ?3 = 'webhook' THEN 'webhook' ELSE origin END \
                         WHERE id = ?1",
                        params![id, new.body, origin],
                    )?;
                    return Ok(Pushed::Coalesced(must_select(tx, &id)?));
                }
            }
            let id = new_id();
            tx.execute(
                &format!(
                    "INSERT INTO bot_inbox({COLS}) \
                     VALUES(?1,?2,?3,?4,?5,?6,'pending',?7,NULL,NULL,NULL,?8)"
                ),
                params![
                    id,
                    new.bot_id,
                    source,
                    new.source_ref,
                    new.coalesce_key,
                    new.body,
                    now,
                    origin
                ],
            )?;
            Ok(Pushed::Created(must_select(tx, &id)?))
        })?;
        let (out, kind) = match pushed {
            Pushed::Created(r) => (PushOutcome::Created(r.into_entry()?), "created"),
            Pushed::Coalesced(r) => (PushOutcome::Coalesced(r.into_entry()?), "coalesced"),
            Pushed::Duplicate(r) => (PushOutcome::Duplicate(r.into_entry()?), "duplicate"),
        };
        tracing::debug!(bot_id = %out.entry().bot_id, outcome = kind, "bot_inbox_pushed");
        Ok(out)
    }

    /// A `bot` entry (P4 `bot_send`) and its chain link written in one transaction: the
    /// recipient never sees the entry without its link, and a failed link write leaves no
    /// entry.
    pub fn push_bot_entry(
        &self,
        new: NewInboxEntry,
        chain_id: &str,
        hop: u32,
        now: i64,
    ) -> BotsResult<InboxEntry> {
        if new.source != InboxSource::Bot {
            return Err(BotsError::Invalid(
                "push_bot_entry: source must be bot".into(),
            ));
        }
        let origin = to_snake(&new.origin)?;
        let raw = self.fondation().with_bot_tables(|tx| {
            let id = new_id();
            tx.execute(
                &format!(
                    "INSERT INTO bot_inbox({COLS}) \
                     VALUES(?1,?2,'bot',?3,NULL,?4,'pending',?5,NULL,NULL,NULL,?6)"
                ),
                params![id, new.bot_id, new.source_ref, new.body, now, origin],
            )?;
            tx.execute(
                "INSERT INTO bot_chain_entries(inbox_id, chain_id, hop) VALUES(?1, ?2, ?3)",
                params![id, chain_id, hop],
            )?;
            must_select(tx, &id)
        })?;
        let entry = raw.into_entry()?;
        tracing::debug!(bot_id = %entry.bot_id, outcome = "created", "bot_inbox_pushed");
        Ok(entry)
    }

    pub fn pending(&self, bot_id: &str) -> BotsResult<Vec<InboxEntry>> {
        let rows = self.fondation().with_bot_tables(|tx| {
            let mut st = tx.prepare(&format!(
                "SELECT {COLS} FROM bot_inbox WHERE bot_id = ?1 AND state = 'pending' \
                 ORDER BY created_at ASC, id ASC"
            ))?;
            st.query_map(params![bot_id], Raw::read)?
                .collect::<Result<Vec<_>, _>>()
        })?;
        rows.into_iter().map(Raw::into_entry).collect()
    }

    /// Removes app message `source_ref` while it waits. `false`: taken meanwhile, or unknown.
    pub fn remove_waiting(&self, bot_id: &str, source_ref: &str) -> BotsResult<bool> {
        Ok(self.fondation().with_bot_tables(|tx| {
            tx.execute(
                "DELETE FROM bot_inbox WHERE bot_id = ?1 AND source = 'app' \
                 AND source_ref = ?2 AND state = 'pending'",
                params![bot_id, source_ref],
            )
        })? > 0)
    }

    /// Changes the text of app message `source_ref` while it waits.
    pub fn edit_waiting(&self, bot_id: &str, source_ref: &str, body: &str) -> BotsResult<bool> {
        Ok(self.fondation().with_bot_tables(|tx| {
            tx.execute(
                "UPDATE bot_inbox SET body = ?3 WHERE bot_id = ?1 AND source = 'app' \
                 AND source_ref = ?2 AND state = 'pending'",
                params![bot_id, source_ref, body],
            )
        })? > 0)
    }

    pub fn next_pending(&self, bot_id: &str) -> BotsResult<Option<InboxEntry>> {
        Ok(self.pending(bot_id)?.into_iter().next())
    }

    pub fn get_inbox(&self, id: &str) -> BotsResult<Option<InboxEntry>> {
        let row = self.fondation().with_bot_tables(|tx| select_one(tx, id))?;
        row.map(Raw::into_entry).transpose()
    }

    /// `pending` to `running`. `Invalid` when the entry is in any other state. Returns the entry
    /// read in the same transaction, so a run merged into it after `next_pending` is not lost.
    pub fn mark_running(&self, id: &str, now: i64) -> BotsResult<InboxEntry> {
        let (n, row) = self.fondation().with_bot_tables(|tx| {
            let n = tx.execute(
                "UPDATE bot_inbox SET state = 'running', started_at = ?2 \
                 WHERE id = ?1 AND state = 'pending'",
                params![id, now],
            )?;
            Ok((n, select_one(tx, id)?))
        })?;
        match (n, row) {
            (_, None) => Err(BotsError::NotFound(id.to_string())),
            (0, Some(_)) => Err(BotsError::Invalid(format!("inbox entry not pending: {id}"))),
            (_, Some(r)) => r.into_entry(),
        }
    }

    /// Moves a `pending` or `running` entry to `state`. A final state (`done`, `failed`,
    /// `interrupted`) is never overwritten: the call is then a no-op.
    pub fn finish_inbox(&self, id: &str, state: InboxState, now: i64) -> BotsResult<()> {
        let s = to_snake(&state)?;
        let (n, current) = self.fondation().with_bot_tables(|tx| {
            let n = tx.execute(
                "UPDATE bot_inbox SET state = ?2, finished_at = ?3 \
                 WHERE id = ?1 AND state IN ('pending', 'running')",
                params![id, s, now],
            )?;
            Ok((n, select_one(tx, id)?.map(|r| r.state)))
        })?;
        let Some(current) = current else {
            return Err(BotsError::NotFound(id.to_string()));
        };
        if n == 0 {
            tracing::debug!(
                inbox_id = %id,
                current_state = %current,
                requested_state = %s,
                "bot_inbox_finish_skipped"
            );
        }
        Ok(())
    }

    /// Marks the bot's `running` entries `interrupted` and returns them as updated.
    pub fn interrupt_running(&self, bot_id: &str, now: i64) -> BotsResult<Vec<InboxEntry>> {
        let rows = self
            .fondation()
            .with_bot_tables(|tx| interrupt(tx, Some(bot_id), now))?;
        rows.into_iter().map(Raw::into_entry).collect()
    }

    /// Puts back to `pending` an entry taken (`running`) whose turn never reached its engine:
    /// a global stop or a removal came between the take and the turn start. A stop may already
    /// have marked it `interrupted`; that state is undone too, as nothing of it ran. Any other
    /// state is left alone.
    pub fn requeue_unstarted(&self, id: &str) -> BotsResult<()> {
        let n = self.fondation().with_bot_tables(|tx| {
            tx.execute(
                "UPDATE bot_inbox SET state = 'pending', started_at = NULL, finished_at = NULL \
                 WHERE id = ?1 AND state IN ('running', 'interrupted')",
                params![id],
            )
        })?;
        if n == 0 {
            tracing::debug!(inbox_id = %id, "bot_inbox_requeue_skipped");
        }
        Ok(())
    }

    /// Marks the bot's `pending` entries `failed`; returns how many changed.
    pub fn fail_pending(&self, bot_id: &str, now: i64) -> BotsResult<usize> {
        Ok(self.fondation().with_bot_tables(|tx| {
            tx.execute(
                "UPDATE bot_inbox SET state = 'failed', finished_at = ?2 \
                 WHERE bot_id = ?1 AND state = 'pending'",
                params![bot_id, now],
            )
        })?)
    }

    /// Marks each listed entry `failed` while it is still `pending` (never taken): an entry the
    /// supervisor took meanwhile is left alone. Returns how many changed.
    pub fn fail_pending_entries(&self, ids: &[String], now: i64) -> BotsResult<usize> {
        Ok(self.fondation().with_bot_tables(|tx| {
            let mut changed = 0;
            for id in ids {
                changed += tx.execute(
                    "UPDATE bot_inbox SET state = 'failed', finished_at = ?2 \
                     WHERE id = ?1 AND state = 'pending'",
                    params![id, now],
                )?;
            }
            Ok(changed)
        })?)
    }

    /// Interrupts every `running` entry (all bots) and re-queues each as a new `pending`
    /// entry carrying the restart note (once, however many restarts), with the original
    /// `created_at` and origin. An entry that already is the [`MAX_RELAUNCHES`]th relaunch is
    /// marked `failed` instead. Atomic. Returns the new pending entries.
    pub fn recover_after_restart(&self, now: i64) -> BotsResult<Vec<InboxEntry>> {
        let rows = self.fondation().with_bot_tables(|tx| {
            let interrupted = interrupt(tx, None, now)?;
            let mut out = Vec::with_capacity(interrupted.len());
            for old in interrupted {
                if relaunch_depth(tx, &old)? >= MAX_RELAUNCHES {
                    tx.execute(
                        "UPDATE bot_inbox SET state = 'failed' WHERE id = ?1",
                        params![old.id],
                    )?;
                    tracing::warn!(
                        inbox_id = %old.id,
                        bot_id = %old.bot_id,
                        "bot_inbox_relaunch_limit"
                    );
                    continue;
                }
                let id = new_id();
                let body = if old.body.starts_with(RESTART_NOTE) {
                    old.body.clone()
                } else {
                    format!("{RESTART_NOTE}\n\n{}", old.body)
                };
                tx.execute(
                    &format!(
                        "INSERT INTO bot_inbox({COLS}) \
                         VALUES(?1,?2,?3,?4,NULL,?5,'pending',?6,NULL,NULL,?7,?8)"
                    ),
                    params![
                        id,
                        old.bot_id,
                        old.source,
                        old.source_ref,
                        body,
                        old.created_at,
                        old.id,
                        old.origin
                    ],
                )?;
                out.push(must_select(tx, &id)?);
            }
            Ok(out)
        })?;
        if !rows.is_empty() {
            tracing::info!(count = rows.len(), "bot_inbox_recovered");
        }
        rows.into_iter().map(Raw::into_entry).collect()
    }
}

/// How many restart relaunches lead to `entry`: 0 for an original entry, 1 for its first
/// relaunch, and so on (stops counting past [`MAX_RELAUNCHES`]).
fn relaunch_depth(tx: &Transaction<'_>, entry: &Raw) -> rusqlite::Result<usize> {
    let mut depth = 0;
    let mut parent = entry.relaunch_of.clone();
    while let Some(id) = parent {
        depth += 1;
        if depth >= MAX_RELAUNCHES {
            break;
        }
        parent = tx
            .query_row(
                "SELECT relaunch_of FROM bot_inbox WHERE id = ?1",
                params![id],
                |r| r.get::<_, Option<String>>(0),
            )
            .optional()?
            .flatten();
    }
    Ok(depth)
}

fn interrupt(tx: &Transaction<'_>, bot_id: Option<&str>, now: i64) -> rusqlite::Result<Vec<Raw>> {
    let mut st = tx.prepare(&format!(
        "SELECT {COLS} FROM bot_inbox WHERE state = 'running' AND (?1 IS NULL OR bot_id = ?1) \
         ORDER BY created_at ASC, id ASC"
    ))?;
    let rows: Vec<Raw> = st
        .query_map(params![bot_id], Raw::read)?
        .collect::<Result<_, _>>()?;
    drop(st);
    let mut out = Vec::with_capacity(rows.len());
    for mut r in rows {
        tx.execute(
            "UPDATE bot_inbox SET state = 'interrupted', finished_at = ?2 WHERE id = ?1",
            params![r.id, now],
        )?;
        r.state = "interrupted".into();
        r.finished_at = Some(now);
        out.push(r);
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_store::FondationStore;
    use std::sync::Arc;

    fn store() -> (tempfile::TempDir, BotStore) {
        let dir = tempfile::tempdir().unwrap();
        let s = Arc::new(FondationStore::open(dir.path()).unwrap());
        (dir, BotStore::new(s))
    }

    fn new(key: Option<&str>, body: &str) -> NewInboxEntry {
        NewInboxEntry {
            bot_id: "bot_a".into(),
            source: InboxSource::Schedule,
            source_ref: None,
            coalesce_key: key.map(Into::into),
            body: body.into(),
            origin: InboxOrigin::Local,
        }
    }

    fn hook(s: &BotStore, key: &str, body: &str, t: i64) -> PushOutcome {
        s.push_inbox(
            NewInboxEntry {
                origin: InboxOrigin::Webhook,
                ..new(Some(key), body)
            },
            t,
        )
        .unwrap()
    }

    fn push(s: &BotStore, key: &str, body: &str, t: i64) -> PushOutcome {
        s.push_inbox(new(Some(key), body), t).unwrap()
    }

    fn app(s: &BotStore, run: &str, body: &str) -> PushOutcome {
        s.push_inbox(
            NewInboxEntry {
                source: InboxSource::App,
                source_ref: Some(run.into()),
                ..new(None, body)
            },
            5,
        )
        .unwrap()
    }

    #[test]
    fn pending_entries_come_out_oldest_first() {
        let (_d, s) = store();
        let a = s.push_inbox(new(None, "a"), 1).unwrap().entry().clone();
        let b = s.push_inbox(new(None, "b"), 2).unwrap().entry().clone();
        assert_eq!(s.next_pending("bot_a").unwrap().unwrap().id, a.id);
        s.mark_running(&a.id, 3).unwrap();
        s.finish_inbox(&a.id, InboxState::Done, 4).unwrap();
        assert_eq!(s.next_pending("bot_a").unwrap().unwrap().id, b.id);
        let done = s.get_inbox(&a.id).unwrap().unwrap();
        assert_eq!(done.state, InboxState::Done);
        assert_eq!((done.started_at, done.finished_at), (Some(3), Some(4)));
    }

    #[test]
    fn same_coalesce_key_merges_pending_entry() {
        let (_d, s) = store();
        push(&s, "k", "v1", 1);
        let o = push(&s, "k", "v2", 2);
        assert!(matches!(o, PushOutcome::Coalesced(_)));
        let p = s.pending("bot_a").unwrap();
        assert_eq!(p.len(), 1);
        assert_eq!(p[0].body, "v2");
        assert_eq!(p[0].created_at, 1);
    }

    #[test]
    fn webhook_marker_is_stored_on_push() {
        let (_d, s) = store();
        let timed = push(&s, "timed", "v", 1).entry().clone();
        let hooked = hook(&s, "hooked", "w", 2).entry().clone();
        assert_eq!(timed.origin, InboxOrigin::Local);
        assert_eq!(hooked.origin, InboxOrigin::Webhook);
        assert_eq!(
            s.get_inbox(&hooked.id).unwrap().unwrap().origin,
            InboxOrigin::Webhook
        );
        assert_eq!(
            s.get_inbox(&timed.id).unwrap().unwrap().origin,
            InboxOrigin::Local
        );
    }

    #[test]
    fn webhook_merged_into_timed_entry_makes_it_webhook() {
        let (_d, s) = store();
        let timed = push(&s, "k", "v1", 1).entry().clone();
        let merged = hook(&s, "k", "v2", 2);
        assert!(matches!(merged, PushOutcome::Coalesced(ref e) if e.id == timed.id));
        assert_eq!(merged.entry().origin, InboxOrigin::Webhook);
        // A later timed run merged into it never lowers the marker.
        let again = push(&s, "k", "v3", 3);
        assert!(matches!(again, PushOutcome::Coalesced(_)));
        assert_eq!(again.entry().origin, InboxOrigin::Webhook);
        assert_eq!(again.entry().body, "v3");
        let taken = s.mark_running(&timed.id, 4).unwrap();
        assert_eq!(taken.origin, InboxOrigin::Webhook);
    }

    #[test]
    fn restart_keeps_the_webhook_marker() {
        let (_d, s) = store();
        let a = hook(&s, "k", "a", 1).entry().clone();
        s.mark_running(&a.id, 2).unwrap();
        let fresh = s.recover_after_restart(3).unwrap();
        assert_eq!(fresh[0].origin, InboxOrigin::Webhook);
    }

    /// A value this version does not know (written by a newer one) fails closed as `webhook`
    /// instead of making the whole inbox unreadable.
    #[test]
    fn unknown_origin_reads_as_webhook() {
        let (_d, s) = store();
        let e = push(&s, "k", "v", 1).entry().clone();
        s.fondation()
            .with_bot_tables(|tx| {
                tx.execute(
                    "UPDATE bot_inbox SET origin = 'telepathy' WHERE id = ?1",
                    params![e.id],
                )
            })
            .unwrap();
        assert_eq!(s.pending("bot_a").unwrap()[0].origin, InboxOrigin::Webhook);
    }

    #[test]
    fn empty_coalesce_key_never_merges() {
        let (_d, s) = store();
        push(&s, "", "v1", 1);
        assert!(matches!(push(&s, "", "v2", 2), PushOutcome::Created(_)));
        assert_eq!(s.pending("bot_a").unwrap().len(), 2);
    }

    #[test]
    fn coalesce_ignores_running_entries() {
        let (_d, s) = store();
        let first = push(&s, "k", "v1", 1);
        s.mark_running(&first.entry().id, 2).unwrap();
        let o = push(&s, "k", "v2", 3);
        assert!(matches!(o, PushOutcome::Created(_)));
        assert_ne!(o.entry().id, first.entry().id);
    }

    #[test]
    fn app_retry_with_same_run_id_is_duplicate() {
        let (_d, s) = store();
        let e = app(&s, "run_1", "hi");
        let again = app(&s, "run_1", "hi");
        assert!(matches!(again, PushOutcome::Duplicate(ref d) if d.id == e.entry().id));
        assert_eq!(s.pending("bot_a").unwrap().len(), 1);
        s.mark_running(&e.entry().id, 6).unwrap();
        s.finish_inbox(&e.entry().id, InboxState::Done, 7).unwrap();
        assert!(matches!(app(&s, "run_1", "hi"), PushOutcome::Duplicate(_)));
    }

    #[test]
    fn restart_requeues_running_entries_with_note() {
        let (_d, s) = store();
        let a = s.push_inbox(new(None, "a"), 1).unwrap().entry().clone();
        let b = s.push_inbox(new(None, "b"), 2).unwrap().entry().clone();
        s.mark_running(&a.id, 3).unwrap();
        let fresh = s.recover_after_restart(10).unwrap();
        assert_eq!(fresh.len(), 1);
        assert_eq!(
            s.get_inbox(&a.id).unwrap().unwrap().state,
            InboxState::Interrupted
        );
        let next = s.next_pending("bot_a").unwrap().unwrap();
        assert!(next.body.starts_with(RESTART_NOTE));
        assert!(next.body.ends_with(&a.body));
        assert_eq!(next.relaunch_of.as_deref(), Some(a.id.as_str()));
        assert_eq!(fresh[0].relaunch_of.as_deref(), Some(a.id.as_str()));
        assert_eq!(s.get_inbox(&a.id).unwrap().unwrap().relaunch_of, None);
        assert_eq!(s.get_inbox(&b.id).unwrap().unwrap().relaunch_of, None);
        assert_eq!(next.created_at, 1);
        assert_ne!(next.id, a.id);
        s.mark_running(&next.id, 11).unwrap();
        s.finish_inbox(&next.id, InboxState::Done, 12).unwrap();
        assert_eq!(s.next_pending("bot_a").unwrap().unwrap().id, b.id);
    }

    /// A request survives two restarts, not three: the third interruption marks it failed. The
    /// restart note is never stacked.
    #[test]
    fn restart_relaunches_an_entry_at_most_twice() {
        let (_d, s) = store();
        let a = s.push_inbox(new(None, "a"), 1).unwrap().entry().clone();
        let mut current = a.id.clone();
        for round in 1..=MAX_RELAUNCHES {
            s.mark_running(&current, 2).unwrap();
            let fresh = s.recover_after_restart(3).unwrap();
            assert_eq!(fresh.len(), 1, "round {round}");
            assert_eq!(fresh[0].relaunch_of.as_deref(), Some(current.as_str()));
            assert_eq!(fresh[0].body, format!("{RESTART_NOTE}\n\na"));
            current = fresh[0].id.clone();
        }
        s.mark_running(&current, 4).unwrap();
        assert!(s.recover_after_restart(5).unwrap().is_empty());
        assert_eq!(
            s.get_inbox(&current).unwrap().unwrap().state,
            InboxState::Failed
        );
        assert!(s.pending("bot_a").unwrap().is_empty());
    }

    /// A taken entry whose turn never started goes back to `pending`, even after a stop marked
    /// it `interrupted`; a finished one stays as it is.
    #[test]
    fn unstarted_entry_goes_back_to_pending() {
        let (_d, s) = store();
        let a = s.push_inbox(new(None, "a"), 1).unwrap().entry().clone();
        s.mark_running(&a.id, 2).unwrap();
        s.requeue_unstarted(&a.id).unwrap();
        let e = s.get_inbox(&a.id).unwrap().unwrap();
        assert_eq!(e.state, InboxState::Pending);
        assert_eq!((e.started_at, e.finished_at), (None, None));
        s.mark_running(&a.id, 3).unwrap();
        s.interrupt_running("bot_a", 4).unwrap();
        s.requeue_unstarted(&a.id).unwrap();
        assert_eq!(s.next_pending("bot_a").unwrap().unwrap().id, a.id);
        s.mark_running(&a.id, 5).unwrap();
        s.finish_inbox(&a.id, InboxState::Done, 6).unwrap();
        s.requeue_unstarted(&a.id).unwrap();
        assert_eq!(s.get_inbox(&a.id).unwrap().unwrap().state, InboxState::Done);
    }

    #[test]
    fn fail_pending_entries_leaves_taken_entries_alone() {
        let (_d, s) = store();
        let a = s.push_inbox(new(None, "a"), 1).unwrap().entry().clone();
        let b = s.push_inbox(new(None, "b"), 2).unwrap().entry().clone();
        let c = s.push_inbox(new(None, "c"), 3).unwrap().entry().clone();
        s.mark_running(&a.id, 4).unwrap();
        let ids = vec![a.id.clone(), b.id.clone()];
        assert_eq!(s.fail_pending_entries(&ids, 5).unwrap(), 1);
        let state = |id: &str| s.get_inbox(id).unwrap().unwrap().state;
        assert_eq!(state(&a.id), InboxState::Running);
        assert_eq!(state(&b.id), InboxState::Failed);
        assert_eq!(state(&c.id), InboxState::Pending);
    }

    #[test]
    fn interrupt_and_fail_are_scoped_to_the_bot() {
        let (_d, s) = store();
        let a = s.push_inbox(new(None, "a"), 1).unwrap().entry().clone();
        let other = s
            .push_inbox(
                NewInboxEntry {
                    bot_id: "bot_b".into(),
                    ..new(None, "x")
                },
                1,
            )
            .unwrap()
            .entry()
            .clone();
        s.mark_running(&a.id, 2).unwrap();
        s.mark_running(&other.id, 2).unwrap();
        let hit = s.interrupt_running("bot_a", 3).unwrap();
        assert_eq!(hit.len(), 1);
        assert_eq!(hit[0].state, InboxState::Interrupted);
        assert_eq!(
            s.get_inbox(&other.id).unwrap().unwrap().state,
            InboxState::Running
        );
        s.push_inbox(new(None, "p"), 4).unwrap();
        assert_eq!(s.fail_pending("bot_a", 5).unwrap(), 1);
        assert!(s.pending("bot_a").unwrap().is_empty());
    }

    #[test]
    fn transitions_only_move_forward() {
        let (_d, s) = store();
        let a = s.push_inbox(new(None, "a"), 1).unwrap().entry().clone();
        s.mark_running(&a.id, 2).unwrap();
        assert!(matches!(
            s.mark_running(&a.id, 3),
            Err(BotsError::Invalid(_))
        ));
        s.finish_inbox(&a.id, InboxState::Interrupted, 4).unwrap();
        s.finish_inbox(&a.id, InboxState::Done, 5).unwrap();
        let e = s.get_inbox(&a.id).unwrap().unwrap();
        assert_eq!(e.state, InboxState::Interrupted);
        assert_eq!((e.started_at, e.finished_at), (Some(2), Some(4)));
        assert!(matches!(
            s.mark_running(&a.id, 6),
            Err(BotsError::Invalid(_))
        ));
        assert!(matches!(
            s.finish_inbox("inb_missing", InboxState::Done, 7),
            Err(BotsError::NotFound(_))
        ));
        assert!(matches!(
            s.mark_running("inb_missing", 7),
            Err(BotsError::NotFound(_))
        ));
    }

    #[derive(Clone, Default)]
    struct LogBuf(Arc<parking_lot::Mutex<Vec<u8>>>);

    impl std::io::Write for LogBuf {
        fn write(&mut self, b: &[u8]) -> std::io::Result<usize> {
            self.0.lock().extend_from_slice(b);
            Ok(b.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    #[test]
    fn skipped_finish_logs_entry_and_states() {
        let (_d, s) = store();
        let a = s.push_inbox(new(None, "a"), 1).unwrap().entry().clone();
        s.mark_running(&a.id, 2).unwrap();
        s.finish_inbox(&a.id, InboxState::Interrupted, 3).unwrap();
        let buf = LogBuf::default();
        let w = buf.clone();
        let sub = tracing_subscriber::fmt()
            .with_max_level(tracing::Level::DEBUG)
            .with_ansi(false)
            .with_writer(move || w.clone())
            .finish();
        tracing::subscriber::with_default(sub, || {
            s.finish_inbox(&a.id, InboxState::Done, 4).unwrap();
        });
        let out = String::from_utf8(buf.0.lock().clone()).unwrap();
        assert!(out.contains("bot_inbox_finish_skipped"), "{out}");
        assert!(out.contains(&format!("inbox_id={}", a.id)), "{out}");
        assert!(out.contains("current_state=interrupted"), "{out}");
        assert!(out.contains("requested_state=done"), "{out}");
    }

    #[test]
    fn entry_is_written_before_processing() {
        let (d, s) = store();
        let e = s.push_inbox(new(None, "a"), 1).unwrap().entry().clone();
        drop(s);
        let second = BotStore::new(Arc::new(FondationStore::open(d.path()).unwrap()));
        assert_eq!(second.next_pending("bot_a").unwrap().unwrap().id, e.id);
    }

    #[test]
    fn mark_running_returns_body_merged_after_read() {
        let (_d, s) = store();
        push(&s, "k", "v1", 1);
        let peeked = s.next_pending("bot_a").unwrap().unwrap();
        assert!(matches!(push(&s, "k", "v2", 2), PushOutcome::Coalesced(_)));
        let taken = s.mark_running(&peeked.id, 3).unwrap();
        assert_eq!(taken.id, peeked.id);
        assert_eq!(taken.body, "v2");
        assert_eq!(taken.state, InboxState::Running);
        assert_eq!(taken.started_at, Some(3));
    }
}
