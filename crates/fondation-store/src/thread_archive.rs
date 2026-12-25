//! Archived threads.
//!
//! `proj_threads.archived_at` mirrors `ThreadSummary.archived_at_ms` so the shell and the settled
//! shelf leave archived threads out in SQL. `migrate` adds the column to an older database and
//! moves the marks of the first archive version (kv rows `thread_archived:<id>`) onto the
//! threads themselves, then deletes those rows.

use super::*;

const LEGACY_KV_PREFIX: &str = "kv:thread_archived:";

/// Which threads a list endpoint returns with respect to archiving.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ArchivedFilter {
    /// Not archived (default of every list).
    #[default]
    Exclude,
    /// Archived or not.
    Include,
    /// Archived only.
    Only,
}

impl ArchivedFilter {
    /// `exclude` (default), `include` or `only`; anything else is `None`.
    pub fn parse(value: Option<&str>) -> Option<Self> {
        match value.map(str::trim) {
            None | Some("") | Some("exclude") => Some(Self::Exclude),
            Some("include") => Some(Self::Include),
            Some("only") => Some(Self::Only),
            _ => None,
        }
    }
}

/// Adds `archived_at` to `proj_threads` when missing and folds the legacy kv marks in.
pub(crate) fn migrate(conn: &Connection) -> Result<(), StoreError> {
    let has_column: bool = conn
        .prepare("SELECT 1 FROM pragma_table_info('proj_threads') WHERE name = 'archived_at'")?
        .exists([])?;
    if !has_column {
        conn.execute_batch("ALTER TABLE proj_threads ADD COLUMN archived_at INTEGER;")?;
    }
    conn.execute_batch(
        "CREATE INDEX IF NOT EXISTS idx_threads_archived ON proj_threads(archived_at, updated_at DESC);",
    )?;
    let legacy: Vec<(String, String)> = {
        let mut stmt =
            conn.prepare("SELECT key, json FROM kv_settings WHERE substr(key, 1, ?2) = ?1")?;
        let rows = stmt.query_map(
            params![LEGACY_KV_PREFIX, LEGACY_KV_PREFIX.len() as i64],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
        )?;
        rows.collect::<Result<_, _>>()?
    };
    for (key, json) in legacy {
        let id = key.trim_start_matches(LEGACY_KV_PREFIX);
        let at = serde_json::from_str::<serde_json::Value>(&json)
            .ok()
            .and_then(|v| v.get("archived_at_ms").and_then(|n| n.as_i64()))
            .unwrap_or(0);
        let payload: Option<Vec<u8>> = conn
            .query_row(
                "SELECT payload FROM proj_threads WHERE id = ?1",
                params![id],
                |r| r.get(0),
            )
            .optional()?;
        // An unreadable thread row keeps its legacy mark: it must never stop the store from
        // opening (C1: the daemon crash-looped on `expect("open sqlite store")`).
        if let Some(payload) = payload {
            let Some(mut t) = decode_row::<ThreadSummary>("proj_threads", &payload) else {
                continue;
            };
            if t.archived_at_ms.is_none() {
                t.archived_at_ms = Some(at);
            }
            conn.execute(
                "UPDATE proj_threads SET archived_at = ?2, payload = ?3 WHERE id = ?1",
                params![id, t.archived_at_ms, rmp_serde::to_vec_named(&t)?],
            )?;
        }
        conn.execute("DELETE FROM kv_settings WHERE key = ?1", params![key])?;
    }
    Ok(())
}

impl FondationStore {
    /// Settled shelf page (`GET /api/shell/archived`) with an archive filter: `Exclude` is the
    /// settled shelf, `Include` adds archived threads, `Only` lists archived threads.
    pub fn get_settled_threads_page_filtered(
        &self,
        limit: usize,
        offset: usize,
        filter: ArchivedFilter,
    ) -> Result<Vec<ThreadSummary>, StoreError> {
        let sql = match filter {
            ArchivedFilter::Exclude => {
                "SELECT payload FROM proj_threads WHERE settled_at IS NOT NULL AND archived_at IS NULL
                 ORDER BY settled_at DESC LIMIT ?1 OFFSET ?2"
            }
            ArchivedFilter::Include => {
                "SELECT payload FROM proj_threads WHERE settled_at IS NOT NULL OR archived_at IS NOT NULL
                 ORDER BY COALESCE(archived_at, settled_at) DESC LIMIT ?1 OFFSET ?2"
            }
            ArchivedFilter::Only => {
                "SELECT payload FROM proj_threads WHERE archived_at IS NOT NULL
                 ORDER BY archived_at DESC LIMIT ?1 OFFSET ?2"
            }
        };
        let conn = self.readers.get()?;
        let mut stmt = conn.prepare(sql)?;
        let mut out = Vec::new();
        for r in stmt.query_map(params![limit as i64, offset as i64], |r| {
            r.get::<_, Vec<u8>>(0)
        })? {
            out.extend(decode_row::<ThreadSummary>("proj_threads", &r?));
        }
        Ok(out)
    }

    /// Archived threads, newest archived first, optionally of one project and whose title holds
    /// `query` (case ignored). Side chats are left out of the archived list.
    pub fn get_archived_threads(
        &self,
        project_id: Option<&str>,
        query: Option<&str>,
    ) -> Result<Vec<ThreadSummary>, StoreError> {
        let conn = self.readers.get()?;
        let mut stmt = conn.prepare(
            "SELECT payload FROM proj_threads WHERE archived_at IS NOT NULL ORDER BY archived_at DESC",
        )?;
        let needle = query
            .map(|q| q.trim().to_lowercase())
            .filter(|q| !q.is_empty());
        let mut out = Vec::new();
        for r in stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))? {
            let Some(t) = decode_row::<ThreadSummary>("proj_threads", &r?) else {
                continue;
            };
            if t.is_side_chat || project_id.is_some_and(|p| p != t.project_id) {
                continue;
            }
            if needle
                .as_ref()
                .is_some_and(|n| !t.title.to_lowercase().contains(n))
            {
                continue;
            }
            out.push(t);
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn summary(id: &str) -> ThreadSummary {
        ThreadSummary {
            id: id.into(),
            project_id: "p".into(),
            parent_thread_id: None,
            link_origin: None,
            title: format!("Title {id}"),
            branch: None,
            worktree_path: None,
            provider_instance_id: "replay".into(),
            model_id: None,
            provider_session_id: None,
            runtime_mode: fondation_protocol::RuntimeMode::Auto,
            interaction_mode: fondation_protocol::InteractionMode::Default,
            run_state: fondation_protocol::RunState::Idle,
            settled_at_ms: Some(5),
            snoozed_until_ms: None,
            pinned: false,
            group_name: None,
            is_side_chat: false,
            queued_turns: 0,
            pin_order: None,
            active_order: None,
            auto_settle_disabled_at_ms: None,
            user_unsettled_at_ms: None,
            archived_at_ms: None,
            last_seq: 0,
            pending_approvals: 0,
            pending_request_kind: None,
            request_expired: false,
            mode: Default::default(),
            diff_added: 0,
            diff_removed: 0,
            updated_at_ms: 5,
        }
    }

    #[test]
    fn migration_adds_the_column_and_folds_legacy_marks() {
        let conn = Connection::open_in_memory().unwrap();
        // Database of a build before the column.
        conn.execute_batch(
            "CREATE TABLE proj_threads (id TEXT PRIMARY KEY, project_id TEXT NOT NULL, settled_at INTEGER,
                payload BLOB NOT NULL, updated_at INTEGER NOT NULL);
             CREATE TABLE kv_settings (key TEXT PRIMARY KEY, json TEXT NOT NULL, updated_at INTEGER NOT NULL);",
        )
        .unwrap();
        for id in ["a", "b"] {
            conn.execute(
                "INSERT INTO proj_threads(id, project_id, settled_at, payload, updated_at) VALUES(?1, 'p', 5, ?2, 5)",
                params![id, rmp_serde::to_vec_named(&summary(id)).unwrap()],
            )
            .unwrap();
        }
        conn.execute(
            "INSERT INTO kv_settings(key, json, updated_at) VALUES('kv:thread_archived:a', '{\"archived_at_ms\":42}', 1)",
            [],
        )
        .unwrap();
        migrate(&conn).unwrap();
        migrate(&conn).unwrap(); // idempotent
        let at: Option<i64> = conn
            .query_row(
                "SELECT archived_at FROM proj_threads WHERE id = 'a'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(at, Some(42));
        let p: Vec<u8> = conn
            .query_row("SELECT payload FROM proj_threads WHERE id = 'a'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(
            rmp_serde::from_slice::<ThreadSummary>(&p)
                .unwrap()
                .archived_at_ms,
            Some(42)
        );
        let b: Option<i64> = conn
            .query_row(
                "SELECT archived_at FROM proj_threads WHERE id = 'b'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(b, None);
        let left: i64 = conn
            .query_row("SELECT COUNT(*) FROM kv_settings", [], |r| r.get(0))
            .unwrap();
        assert_eq!(left, 0);
    }

    #[test]
    fn archive_filter_parses() {
        assert_eq!(ArchivedFilter::parse(None), Some(ArchivedFilter::Exclude));
        assert_eq!(
            ArchivedFilter::parse(Some("only")),
            Some(ArchivedFilter::Only)
        );
        assert_eq!(
            ArchivedFilter::parse(Some("include")),
            Some(ArchivedFilter::Include)
        );
        assert_eq!(ArchivedFilter::parse(Some("nope")), None);
    }
}
