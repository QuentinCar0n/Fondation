//! Action journal: one row per tool call, paged newest first, summarised for turn
//! preparation and purged after the retention period.

use crate::BotTables;
use crate::error::BotsResult;
use crate::paths::{BotPaths, valid_bot_id};
use crate::store::{BotStore, from_snake, to_snake};
use rusqlite::{OptionalExtension, Row, params};
use serde::{Deserialize, Serialize};

const MS_PER_DAY: i64 = 86_400_000;
const MAX_PAGE: u32 = 200;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum JournalDecision {
    Auto,
    ApprovedOnce,
    ApprovedSession,
    Denied,
    Timeout,
    Blocked,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
/// Stored as `ok | error | screen_locked | user_took_control | stopped | screen_busy`.
pub enum JournalOutcome {
    Ok,
    Error,
    ScreenLocked,
    UserTookControl,
    Stopped,
    /// Another bot held the screen lease: the GUI call never ran.
    ScreenBusy,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct JournalEntry {
    pub id: String,
    pub bot_id: String,
    pub inbox_id: String,
    pub tool: String,
    pub target: serde_json::Value,
    pub decision: JournalDecision,
    pub outcome: JournalOutcome,
    pub duration_ms: u64,
    pub thumb_path: Option<String>,
    pub created_at: i64,
}

const COLS: &str = "id, bot_id, inbox_id, tool, target_json, decision, outcome, duration_ms, \
    thumb_path, created_at";

/// Raw row, converted outside the SQLite closure so enum and JSON errors stay typed.
struct Raw {
    id: String,
    bot_id: String,
    inbox_id: String,
    tool: String,
    target_json: String,
    decision: String,
    outcome: String,
    duration_ms: i64,
    thumb_path: Option<String>,
    created_at: i64,
}

impl Raw {
    fn read(r: &Row<'_>) -> rusqlite::Result<Self> {
        Ok(Self {
            id: r.get(0)?,
            bot_id: r.get(1)?,
            inbox_id: r.get(2)?,
            tool: r.get(3)?,
            target_json: r.get(4)?,
            decision: r.get(5)?,
            outcome: r.get(6)?,
            duration_ms: r.get(7)?,
            thumb_path: r.get(8)?,
            created_at: r.get(9)?,
        })
    }

    fn into_entry(self) -> BotsResult<JournalEntry> {
        Ok(JournalEntry {
            id: self.id,
            bot_id: self.bot_id,
            inbox_id: self.inbox_id,
            tool: self.tool,
            target: serde_json::from_str(&self.target_json)?,
            decision: from_snake(&self.decision)?,
            outcome: from_snake(&self.outcome)?,
            duration_ms: self.duration_ms.max(0) as u64,
            thumb_path: self.thumb_path,
            created_at: self.created_at,
        })
    }
}

fn new_id() -> String {
    format!("jrn_{}", uuid::Uuid::now_v7().simple())
}

fn convert(rows: Vec<Raw>) -> BotsResult<Vec<JournalEntry>> {
    rows.into_iter().map(Raw::into_entry).collect()
}

impl BotStore {
    pub fn append_journal(&self, e: &JournalEntry) -> BotsResult<()> {
        let target = serde_json::to_string(&e.target)?;
        let decision = to_snake(&e.decision)?;
        let outcome = to_snake(&e.outcome)?;
        let duration = i64::try_from(e.duration_ms).unwrap_or(i64::MAX);
        self.fondation().with_bot_tables(|tx| {
            tx.execute(
                &format!("INSERT INTO bot_journal({COLS}) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)"),
                params![
                    e.id,
                    e.bot_id,
                    e.inbox_id,
                    e.tool,
                    target,
                    decision,
                    outcome,
                    duration,
                    e.thumb_path,
                    e.created_at
                ],
            )
        })?;
        tracing::debug!(bot_id = %e.bot_id, tool = %e.tool, duration_ms = e.duration_ms, "bot_journal_appended");
        Ok(())
    }

    /// Newest first. `before` is an exclusive `created_at` cursor; `limit` is clamped to 1..=200.
    pub fn journal_page(
        &self,
        bot_id: &str,
        before: Option<i64>,
        limit: u32,
        inbox_id: Option<&str>,
    ) -> BotsResult<Vec<JournalEntry>> {
        let limit = limit.clamp(1, MAX_PAGE);
        let rows = self.fondation().with_bot_tables(|tx| {
            let mut st = tx.prepare(&format!(
                "SELECT {COLS} FROM bot_journal WHERE bot_id = ?1 \
                 AND (?2 IS NULL OR created_at < ?2) AND (?3 IS NULL OR inbox_id = ?3) \
                 ORDER BY created_at DESC, id DESC LIMIT ?4"
            ))?;
            st.query_map(params![bot_id, before, inbox_id, limit], Raw::read)?
                .collect::<Result<Vec<_>, _>>()
        })?;
        convert(rows)
    }

    /// The `n` latest entries, oldest first.
    pub fn journal_summary(&self, bot_id: &str, n: usize) -> BotsResult<Vec<JournalEntry>> {
        let n = i64::try_from(n).unwrap_or(i64::MAX);
        let rows = self.fondation().with_bot_tables(|tx| {
            let mut st = tx.prepare(&format!(
                "SELECT {COLS} FROM bot_journal WHERE bot_id = ?1 \
                 ORDER BY created_at DESC, id DESC LIMIT ?2"
            ))?;
            st.query_map(params![bot_id, n], Raw::read)?
                .collect::<Result<Vec<_>, _>>()
        })?;
        let mut out = convert(rows)?;
        out.reverse();
        Ok(out)
    }

    pub fn journal_entry(&self, id: &str) -> BotsResult<Option<JournalEntry>> {
        let row = self.fondation().with_bot_tables(|tx| {
            tx.query_row(
                &format!("SELECT {COLS} FROM bot_journal WHERE id = ?1"),
                params![id],
                Raw::read,
            )
            .optional()
        })?;
        row.map(Raw::into_entry).transpose()
    }
}

/// Deletes rows older than the retention and their thumbnail files (file errors ignored).
/// Returns the number of rows removed.
pub fn purge_journal(store: &BotStore, retention_days: u32, now_ms: i64) -> BotsResult<usize> {
    let cutoff = now_ms.saturating_sub(i64::from(retention_days).saturating_mul(MS_PER_DAY));
    let thumbs = store.fondation().with_bot_tables(|tx| {
        let mut st = tx.prepare(
            "SELECT thumb_path FROM bot_journal WHERE created_at < ?1 AND thumb_path IS NOT NULL",
        )?;
        let thumbs = st
            .query_map(params![cutoff], |r| r.get::<_, String>(0))?
            .collect::<Result<Vec<_>, _>>()?;
        drop(st);
        let n = tx.execute(
            "DELETE FROM bot_journal WHERE created_at < ?1",
            params![cutoff],
        )?;
        Ok((n, thumbs))
    })?;
    let (rows, paths) = thumbs;
    for p in paths {
        let _ = std::fs::remove_file(p);
    }
    if rows > 0 {
        tracing::info!(count = rows, retention_days, "bot_journal_purged");
    }
    Ok(rows)
}

/// Deletes every file of the bots' `journal/` folders last changed before the retention (I8):
/// a capture whose row is already gone, a card preview a crash left behind. Folders that are
/// not a bot's (`valid_bot_id`) are skipped; errors are ignored. Returns the files removed.
pub fn purge_journal_files(paths: &BotPaths, retention_days: u32, now_ms: i64) -> usize {
    let cutoff_ms = now_ms.saturating_sub(i64::from(retention_days).saturating_mul(MS_PER_DAY));
    let cutoff = std::time::UNIX_EPOCH
        + std::time::Duration::from_millis(u64::try_from(cutoff_ms).unwrap_or(0));
    let Ok(bots) = std::fs::read_dir(paths.root()) else {
        return 0;
    };
    let mut removed = 0;
    for bot in bots.flatten() {
        let name = bot.file_name();
        if !name.to_str().is_some_and(valid_bot_id) {
            continue;
        }
        let Ok(files) = std::fs::read_dir(bot.path().join("journal")) else {
            continue;
        };
        for f in files.flatten() {
            let Ok(meta) = f.metadata() else { continue };
            let old = meta.modified().is_ok_and(|m| m < cutoff);
            if meta.is_file() && old && std::fs::remove_file(f.path()).is_ok() {
                removed += 1;
            }
        }
    }
    if removed > 0 {
        tracing::info!(count = removed, retention_days, "bot_journal_files_purged");
    }
    removed
}

/// New journal id (`jrn_<uuidv7>`).
pub fn new_journal_id() -> String {
    new_id()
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

    fn entry(inbox: &str, t: i64, thumb: Option<String>) -> JournalEntry {
        JournalEntry {
            id: new_journal_id(),
            bot_id: "bot_a".into(),
            inbox_id: inbox.into(),
            tool: "click".into(),
            target: serde_json::json!({"app": "Notes", "n": t}),
            decision: JournalDecision::ApprovedOnce,
            outcome: JournalOutcome::Ok,
            duration_ms: 12,
            thumb_path: thumb,
            created_at: t,
        }
    }

    fn add(s: &BotStore, inbox: &str, t: i64) -> JournalEntry {
        let e = entry(inbox, t, None);
        s.append_journal(&e).unwrap();
        e
    }

    #[test]
    fn page_is_newest_first_and_paginates_by_before() {
        let (_d, s) = store();
        for t in 1..=5 {
            add(&s, "i1", t);
        }
        let p1 = s.journal_page("bot_a", None, 2, None).unwrap();
        assert_eq!(p1.iter().map(|e| e.created_at).collect::<Vec<_>>(), [5, 4]);
        let p2 = s.journal_page("bot_a", Some(4), 10, None).unwrap();
        assert_eq!(
            p2.iter().map(|e| e.created_at).collect::<Vec<_>>(),
            [3, 2, 1]
        );
        assert_eq!(p1[0], s.journal_entry(&p1[0].id).unwrap().unwrap());
        assert!(s.journal_entry("jrn_missing").unwrap().is_none());
    }

    #[test]
    fn filter_by_turn() {
        let (_d, s) = store();
        add(&s, "i1", 1);
        add(&s, "i2", 2);
        add(&s, "i1", 3);
        let p = s.journal_page("bot_a", None, 10, Some("i1")).unwrap();
        assert_eq!(p.len(), 2);
        assert!(p.iter().all(|e| e.inbox_id == "i1"));
    }

    #[test]
    fn summary_returns_last_20_oldest_first() {
        let (_d, s) = store();
        let all: Vec<_> = (1..=25).map(|t| add(&s, "i1", t)).collect();
        let sum = s.journal_summary("bot_a", 20).unwrap();
        assert_eq!(sum.len(), 20);
        assert_eq!(sum[0].id, all[5].id);
        assert_eq!(sum[19].id, all[24].id);
    }

    #[test]
    fn purge_drops_rows_and_thumbs_older_than_retention() {
        let (d, s) = store();
        let now = 100 * MS_PER_DAY;
        let old_thumb = d.path().join("old.png");
        let new_thumb = d.path().join("new.png");
        std::fs::write(&old_thumb, b"x").unwrap();
        std::fs::write(&new_thumb, b"x").unwrap();
        let old = entry(
            "i1",
            now - 15 * MS_PER_DAY,
            Some(old_thumb.to_string_lossy().into()),
        );
        let recent = entry(
            "i1",
            now - 13 * MS_PER_DAY,
            Some(new_thumb.to_string_lossy().into()),
        );
        s.append_journal(&old).unwrap();
        s.append_journal(&recent).unwrap();
        assert_eq!(purge_journal(&s, 14, now).unwrap(), 1);
        assert!(s.journal_entry(&old.id).unwrap().is_none());
        assert!(s.journal_entry(&recent.id).unwrap().is_some());
        assert!(!old_thumb.exists());
        assert!(new_thumb.exists());
    }

    /// I8: files of `journal/` older than the retention go even without a row (a capture of a
    /// deleted turn, a card preview left by a crash); recent ones and other folders stay.
    #[test]
    fn purge_files_sweeps_old_journal_files_by_age() {
        let dir = tempfile::tempdir().unwrap();
        let paths = BotPaths::new(dir.path().to_path_buf());
        paths.ensure("bot_a").unwrap();
        let now = 100 * MS_PER_DAY;
        let at = |days: i64| {
            std::time::UNIX_EPOCH
                + std::time::Duration::from_millis(u64::try_from(now - days * MS_PER_DAY).unwrap())
        };
        let file = |p: std::path::PathBuf, days: i64| {
            std::fs::write(&p, b"x").unwrap();
            std::fs::File::options()
                .write(true)
                .open(&p)
                .unwrap()
                .set_modified(at(days))
                .unwrap();
            p
        };
        let journal = paths.journal_dir("bot_a");
        let old_card = file(journal.join("card_botreq_1.jpg"), 15);
        let old_thumb = file(journal.join("jrn_1.jpg"), 20);
        let recent = file(journal.join("jrn_2.jpg"), 13);
        let work = file(paths.work("bot_a").join("notes.txt"), 30);
        std::fs::create_dir_all(dir.path().join("not-a-bot/journal")).unwrap();
        let stranger = file(dir.path().join("not-a-bot/journal/x.jpg"), 30);
        assert_eq!(purge_journal_files(&paths, 14, now), 2);
        assert!(!old_card.exists() && !old_thumb.exists());
        assert!(recent.exists() && work.exists() && stranger.exists());
        // No bots folder yet: nothing to do.
        let none = BotPaths::new(dir.path().join("missing"));
        assert_eq!(purge_journal_files(&none, 14, now), 0);
    }

    #[test]
    fn purge_ignores_missing_thumb_files() {
        let (_d, s) = store();
        s.append_journal(&entry("i1", 1, Some("/nonexistent/x.png".into())))
            .unwrap();
        assert_eq!(purge_journal(&s, 14, 100 * MS_PER_DAY).unwrap(), 1);
    }

    #[test]
    fn limit_is_clamped() {
        let (_d, s) = store();
        for t in 1..=210 {
            add(&s, "i1", t);
        }
        assert_eq!(s.journal_page("bot_a", None, 0, None).unwrap().len(), 1);
        assert_eq!(
            s.journal_page("bot_a", None, 10_000, None).unwrap().len(),
            200
        );
    }
}
