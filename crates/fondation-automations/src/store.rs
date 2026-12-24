//! SQLite persistence of automations, their queue, runs and run items (tables in
//! `store_tables.rs`), plus the global stop flag (KV).

use std::sync::Arc;

use fondation_store::FondationStore;
use rusqlite::{OptionalExtension, Row, params};
use serde_json::json;

use crate::error::{AutomationsError, AutomationsResult};
use crate::model::*;
use crate::store_tables::AutomationTables;

pub const KV_STOPPED: &str = "automations.stopped";

const AUT_COLUMNS: &str =
    "id, template, name, enabled, scope_json, trigger_json, settings_json, created_at, updated_at";
const QUEUE_COLUMNS: &str = "automation_id, project_id, project_name, number, title, url, position, state, attempts, added_at";
const RUN_COLUMNS: &str =
    "id, automation_id, started_at, ended_at, status, stop_reason, manual, spent_usd, digest_seen";
const ITEM_COLUMNS: &str = "id, run_id, automation_id, project_id, project_name, number, title, \
    url, status, tries, started_at, ended_at, duration_ms, cost_usd, cost_source, branch, pr_url, \
    report_path, thread_id, summary_json, log, reviewed";

struct AutRow {
    id: String,
    template: String,
    name: String,
    enabled: bool,
    scope: String,
    trigger: String,
    settings: String,
    created_at: i64,
    updated_at: i64,
}

impl AutRow {
    fn read(r: &Row<'_>) -> rusqlite::Result<Self> {
        Ok(Self {
            id: r.get(0)?,
            template: r.get(1)?,
            name: r.get(2)?,
            enabled: r.get::<_, i64>(3)? != 0,
            scope: r.get(4)?,
            trigger: r.get(5)?,
            settings: r.get(6)?,
            created_at: r.get(7)?,
            updated_at: r.get(8)?,
        })
    }
    fn into_model(self) -> AutomationsResult<Automation> {
        Ok(Automation {
            template: AutomationTemplate::parse(&self.template).ok_or_else(|| {
                AutomationsError::Invalid(format!("unknown template {}", self.template))
            })?,
            id: self.id,
            name: self.name,
            enabled: self.enabled,
            scope: serde_json::from_str(&self.scope)?,
            trigger: serde_json::from_str(&self.trigger)?,
            settings: serde_json::from_str(&self.settings)?,
            created_at: self.created_at,
            updated_at: self.updated_at,
        })
    }
}

fn read_queue(r: &Row<'_>) -> rusqlite::Result<QueueItem> {
    Ok(QueueItem {
        automation_id: r.get(0)?,
        project_id: r.get(1)?,
        project_name: r.get(2)?,
        number: r.get::<_, i64>(3)? as u64,
        title: r.get(4)?,
        url: r.get(5)?,
        position: r.get(6)?,
        state: QueueState::parse(&r.get::<_, String>(7)?),
        attempts: r.get::<_, i64>(8)? as u32,
        added_at: r.get(9)?,
    })
}

fn read_run(r: &Row<'_>) -> rusqlite::Result<Run> {
    Ok(Run {
        id: r.get(0)?,
        automation_id: r.get(1)?,
        started_at: r.get(2)?,
        ended_at: r.get(3)?,
        status: RunStatus::parse(&r.get::<_, String>(4)?),
        stop_reason: r
            .get::<_, Option<String>>(5)?
            .and_then(|s| StopReason::parse(&s)),
        manual: r.get::<_, i64>(6)? != 0,
        spent_usd: r.get(7)?,
        digest_seen: r.get::<_, i64>(8)? != 0,
    })
}

fn read_item(r: &Row<'_>) -> rusqlite::Result<RunItem> {
    let summary: Option<String> = r.get(19)?;
    Ok(RunItem {
        id: r.get(0)?,
        run_id: r.get(1)?,
        automation_id: r.get(2)?,
        project_id: r.get(3)?,
        project_name: r.get(4)?,
        number: r.get::<_, i64>(5)? as u64,
        title: r.get(6)?,
        url: r.get(7)?,
        status: ItemStatus::parse(&r.get::<_, String>(8)?),
        tries: r.get::<_, i64>(9)? as u32,
        started_at: r.get(10)?,
        ended_at: r.get(11)?,
        duration_ms: r.get(12)?,
        cost_usd: r.get(13)?,
        cost_source: if r.get::<_, String>(14)? == "provider" {
            CostSource::Provider
        } else {
            CostSource::Estimate
        },
        branch: r.get(15)?,
        pr_url: r.get(16)?,
        report_path: r.get(17)?,
        thread_id: r.get(18)?,
        summary: summary.and_then(|s| serde_json::from_str(&s).ok()),
        log: r.get(20)?,
        reviewed: r.get::<_, i64>(21)? != 0,
    })
}

/// An open, labeled issue found by the watcher.
#[derive(Debug, Clone, PartialEq)]
pub struct FoundIssue {
    pub project_id: String,
    pub project_name: String,
    pub number: u64,
    pub title: String,
    pub url: String,
}

#[derive(Clone)]
pub struct AutomationStore {
    store: Arc<FondationStore>,
}

impl AutomationStore {
    /// Brings the automations tables to this build's schema. The core created them in its
    /// migration 1, so a failure is logged and the tables stay usable.
    pub fn new(store: Arc<FondationStore>) -> Self {
        if let Err(e) = crate::store_tables::migrate(&store) {
            tracing::error!(error = %e, "automations_tables_migrate_failed");
        }
        Self { store }
    }

    pub fn fondation(&self) -> &Arc<FondationStore> {
        &self.store
    }

    // ── Automations ──

    pub fn create(&self, a: &Automation) -> AutomationsResult<()> {
        let (scope, trigger, settings) = (
            serde_json::to_string(&a.scope)?,
            serde_json::to_string(&a.trigger)?,
            serde_json::to_string(&a.settings)?,
        );
        self.store.with_automation_tables(|tx| {
            tx.execute(
                &format!(
                    "INSERT INTO automations({AUT_COLUMNS}) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)"
                ),
                params![
                    a.id,
                    a.template.as_str(),
                    a.name,
                    a.enabled as i64,
                    scope,
                    trigger,
                    settings,
                    a.created_at,
                    a.updated_at
                ],
            )
        })?;
        Ok(())
    }

    pub fn get(&self, id: &str) -> AutomationsResult<Option<Automation>> {
        let row = self.store.with_automation_tables(|tx| {
            tx.query_row(
                &format!("SELECT {AUT_COLUMNS} FROM automations WHERE id = ?1"),
                params![id],
                AutRow::read,
            )
            .optional()
        })?;
        row.map(AutRow::into_model).transpose()
    }

    pub fn require(&self, id: &str) -> AutomationsResult<Automation> {
        self.get(id)?
            .ok_or_else(|| AutomationsError::NotFound(format!("unknown automation: {id}")))
    }

    pub fn list(&self) -> AutomationsResult<Vec<Automation>> {
        let rows = self.store.with_automation_tables(|tx| {
            let mut st = tx.prepare(&format!(
                "SELECT {AUT_COLUMNS} FROM automations ORDER BY created_at ASC, id ASC"
            ))?;
            st.query_map([], AutRow::read)?
                .collect::<Result<Vec<_>, _>>()
        })?;
        rows.into_iter().map(AutRow::into_model).collect()
    }

    pub fn update(&self, a: &Automation) -> AutomationsResult<()> {
        let (scope, trigger, settings) = (
            serde_json::to_string(&a.scope)?,
            serde_json::to_string(&a.trigger)?,
            serde_json::to_string(&a.settings)?,
        );
        let n = self.store.with_automation_tables(|tx| {
            tx.execute(
                "UPDATE automations SET name=?2, enabled=?3, scope_json=?4, trigger_json=?5, \
                 settings_json=?6, updated_at=?7 WHERE id=?1",
                params![
                    a.id,
                    a.name,
                    a.enabled as i64,
                    scope,
                    trigger,
                    settings,
                    a.updated_at
                ],
            )
        })?;
        if n == 0 {
            return Err(AutomationsError::NotFound(format!(
                "unknown automation: {}",
                a.id
            )));
        }
        Ok(())
    }

    pub fn delete(&self, id: &str) -> AutomationsResult<bool> {
        let n = self.store.with_automation_tables(|tx| {
            tx.execute(
                "DELETE FROM automation_run_items WHERE automation_id = ?1",
                params![id],
            )?;
            tx.execute(
                "DELETE FROM automation_runs WHERE automation_id = ?1",
                params![id],
            )?;
            tx.execute(
                "DELETE FROM automation_queue WHERE automation_id = ?1",
                params![id],
            )?;
            tx.execute("DELETE FROM automations WHERE id = ?1", params![id])
        })?;
        Ok(n > 0)
    }

    // ── Queue ──

    /// Queue rows in passing order; `queued_only` leaves out done and removed ones.
    pub fn queue(
        &self,
        automation_id: &str,
        queued_only: bool,
    ) -> AutomationsResult<Vec<QueueItem>> {
        let filter = if queued_only {
            " AND state = 'queued'"
        } else {
            ""
        };
        Ok(self.store.with_automation_tables(|tx| {
            let mut st = tx.prepare(&format!(
                "SELECT {QUEUE_COLUMNS} FROM automation_queue WHERE automation_id = ?1{filter} \
                 ORDER BY position ASC, added_at ASC"
            ))?;
            st.query_map(params![automation_id], read_queue)?
                .collect::<Result<Vec<_>, _>>()
        })?)
    }

    pub fn queue_item(
        &self,
        automation_id: &str,
        project_id: &str,
        number: u64,
    ) -> AutomationsResult<Option<QueueItem>> {
        Ok(self.store.with_automation_tables(|tx| {
            tx.query_row(
                &format!(
                    "SELECT {QUEUE_COLUMNS} FROM automation_queue \
                     WHERE automation_id = ?1 AND project_id = ?2 AND number = ?3"
                ),
                params![automation_id, project_id, number as i64],
                read_queue,
            )
            .optional()
        })?)
    }

    /// Merges what the watcher found for the projects it could read (`scanned`): new issues go
    /// to the end of the queue, a queued issue no longer found (label removed, closed) leaves
    /// the queue. Done and user-removed rows stay as they are. Returns (added, dropped).
    pub fn merge_found(
        &self,
        automation_id: &str,
        scanned: &[String],
        found: &[FoundIssue],
        now: i64,
    ) -> AutomationsResult<(usize, usize)> {
        Ok(self.store.with_automation_tables(|tx| {
            let mut added = 0;
            let mut dropped = 0;
            let mut max_pos: i64 = tx.query_row(
                "SELECT COALESCE(MAX(position), 0) FROM automation_queue WHERE automation_id = ?1",
                params![automation_id],
                |r| r.get(0),
            )?;
            for f in found {
                let exists: Option<String> = tx
                    .query_row(
                        "SELECT state FROM automation_queue WHERE automation_id = ?1 \
                         AND project_id = ?2 AND number = ?3",
                        params![automation_id, f.project_id, f.number as i64],
                        |r| r.get(0),
                    )
                    .optional()?;
                if exists.is_some() {
                    // Keep the title fresh.
                    tx.execute(
                        "UPDATE automation_queue SET title = ?4, url = ?5, project_name = ?6 \
                         WHERE automation_id = ?1 AND project_id = ?2 AND number = ?3",
                        params![
                            automation_id,
                            f.project_id,
                            f.number as i64,
                            f.title,
                            f.url,
                            f.project_name
                        ],
                    )?;
                    continue;
                }
                max_pos += 1;
                tx.execute(
                    &format!("INSERT INTO automation_queue({QUEUE_COLUMNS}) VALUES(?1,?2,?3,?4,?5,?6,?7,'queued',0,?8)"),
                    params![
                        automation_id,
                        f.project_id,
                        f.project_name,
                        f.number as i64,
                        f.title,
                        f.url,
                        max_pos,
                        now
                    ],
                )?;
                added += 1;
            }
            let mut st = tx.prepare(
                "SELECT project_id, number FROM automation_queue \
                 WHERE automation_id = ?1 AND state = 'queued'",
            )?;
            let queued: Vec<(String, i64)> = st
                .query_map(params![automation_id], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect::<Result<_, _>>()?;
            drop(st);
            for (pid, n) in queued {
                let in_scan = scanned.iter().any(|s| s == &pid);
                let still = found
                    .iter()
                    .any(|f| f.project_id == pid && f.number as i64 == n);
                if in_scan && !still {
                    tx.execute(
                        "DELETE FROM automation_queue WHERE automation_id = ?1 AND project_id = ?2 AND number = ?3",
                        params![automation_id, pid, n],
                    )?;
                    dropped += 1;
                }
            }
            Ok((added, dropped))
        })?)
    }

    /// Queued rows of projects that left the scope are dropped.
    pub fn drop_out_of_scope(&self, a: &Automation) -> AutomationsResult<usize> {
        let rows = self.queue(&a.id, true)?;
        let mut n = 0;
        for r in rows.iter().filter(|r| !a.scope.includes(&r.project_id)) {
            self.store.with_automation_tables(|tx| {
                tx.execute(
                    "DELETE FROM automation_queue WHERE automation_id = ?1 AND project_id = ?2 AND number = ?3",
                    params![a.id, r.project_id, r.number as i64],
                )
            })?;
            n += 1;
        }
        Ok(n)
    }

    pub fn set_queue_state(
        &self,
        automation_id: &str,
        project_id: &str,
        number: u64,
        state: QueueState,
    ) -> AutomationsResult<bool> {
        let n = self.store.with_automation_tables(|tx| {
            tx.execute(
                "UPDATE automation_queue SET state = ?4 WHERE automation_id = ?1 AND project_id = ?2 AND number = ?3",
                params![automation_id, project_id, number as i64, state.as_str()],
            )
        })?;
        Ok(n > 0)
    }

    /// Back in the queue (Requeue, Retry): at the end, with its tries given back.
    pub fn requeue(
        &self,
        automation_id: &str,
        project_id: &str,
        number: u64,
    ) -> AutomationsResult<bool> {
        let n = self.store.with_automation_tables(|tx| {
            let max_pos: i64 = tx.query_row(
                "SELECT COALESCE(MAX(position), 0) FROM automation_queue WHERE automation_id = ?1",
                params![automation_id],
                |r| r.get(0),
            )?;
            tx.execute(
                "UPDATE automation_queue SET state = 'queued', attempts = 0, position = ?4 \
                 WHERE automation_id = ?1 AND project_id = ?2 AND number = ?3",
                params![automation_id, project_id, number as i64, max_pos + 1],
            )
        })?;
        Ok(n > 0)
    }

    /// Puts an issue back at the front (an item interrupted by a restart).
    pub fn requeue_front(
        &self,
        automation_id: &str,
        project_id: &str,
        number: u64,
    ) -> AutomationsResult<()> {
        self.store.with_automation_tables(|tx| {
            let min_pos: i64 = tx.query_row(
                "SELECT COALESCE(MIN(position), 0) FROM automation_queue WHERE automation_id = ?1",
                params![automation_id],
                |r| r.get(0),
            )?;
            tx.execute(
                "UPDATE automation_queue SET state = 'queued', position = ?4 \
                 WHERE automation_id = ?1 AND project_id = ?2 AND number = ?3",
                params![automation_id, project_id, number as i64, min_pos - 1],
            )
        })?;
        Ok(())
    }

    /// New passing order: the given keys first, in that order, then the other queued rows.
    pub fn reorder(&self, automation_id: &str, keys: &[String]) -> AutomationsResult<()> {
        let rows = self.queue(automation_id, false)?;
        let mut ordered: Vec<&QueueItem> = Vec::new();
        for k in keys {
            if let Some(r) = rows.iter().find(|r| &r.key() == k)
                && !ordered.iter().any(|o| o.key() == r.key())
            {
                ordered.push(r);
            }
        }
        for r in &rows {
            if !ordered.iter().any(|o| o.key() == r.key()) {
                ordered.push(r);
            }
        }
        self.store.with_automation_tables(|tx| {
            for (i, r) in ordered.iter().enumerate() {
                tx.execute(
                    "UPDATE automation_queue SET position = ?4 WHERE automation_id = ?1 AND project_id = ?2 AND number = ?3",
                    params![automation_id, r.project_id, r.number as i64, i as i64 + 1],
                )?;
            }
            Ok(())
        })?;
        Ok(())
    }

    pub fn add_attempts(
        &self,
        automation_id: &str,
        project_id: &str,
        number: u64,
        n: u32,
    ) -> AutomationsResult<()> {
        self.store.with_automation_tables(|tx| {
            tx.execute(
                "UPDATE automation_queue SET attempts = attempts + ?4 WHERE automation_id = ?1 AND project_id = ?2 AND number = ?3",
                params![automation_id, project_id, number as i64, n as i64],
            )
        })?;
        Ok(())
    }

    // ── Runs ──

    pub fn insert_run(&self, r: &Run) -> AutomationsResult<()> {
        self.store.with_automation_tables(|tx| {
            tx.execute(
                &format!(
                    "INSERT INTO automation_runs({RUN_COLUMNS}) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)"
                ),
                params![
                    r.id,
                    r.automation_id,
                    r.started_at,
                    r.ended_at,
                    r.status.as_str(),
                    r.stop_reason.map(StopReason::as_str),
                    r.manual as i64,
                    r.spent_usd,
                    r.digest_seen as i64
                ],
            )
        })?;
        Ok(())
    }

    pub fn update_run(&self, r: &Run) -> AutomationsResult<()> {
        self.store.with_automation_tables(|tx| {
            tx.execute(
                "UPDATE automation_runs SET ended_at=?2, status=?3, stop_reason=?4, spent_usd=?5, digest_seen=?6 WHERE id=?1",
                params![
                    r.id,
                    r.ended_at,
                    r.status.as_str(),
                    r.stop_reason.map(StopReason::as_str),
                    r.spent_usd,
                    r.digest_seen as i64
                ],
            )
        })?;
        Ok(())
    }

    pub fn get_run(&self, id: &str) -> AutomationsResult<Option<Run>> {
        Ok(self.store.with_automation_tables(|tx| {
            tx.query_row(
                &format!("SELECT {RUN_COLUMNS} FROM automation_runs WHERE id = ?1"),
                params![id],
                read_run,
            )
            .optional()
        })?)
    }

    /// Newest first.
    pub fn runs(&self, automation_id: &str, limit: usize) -> AutomationsResult<Vec<Run>> {
        Ok(self.store.with_automation_tables(|tx| {
            let mut st = tx.prepare(&format!(
                "SELECT {RUN_COLUMNS} FROM automation_runs WHERE automation_id = ?1 \
                 ORDER BY started_at DESC, id DESC LIMIT ?2"
            ))?;
            st.query_map(params![automation_id, limit as i64], read_run)?
                .collect::<Result<Vec<_>, _>>()
        })?)
    }

    pub fn running_runs(&self) -> AutomationsResult<Vec<Run>> {
        Ok(self.store.with_automation_tables(|tx| {
            let mut st = tx.prepare(&format!(
                "SELECT {RUN_COLUMNS} FROM automation_runs WHERE status = 'running'"
            ))?;
            st.query_map([], read_run)?.collect::<Result<Vec<_>, _>>()
        })?)
    }

    // ── Run items ──

    pub fn insert_item(&self, i: &RunItem) -> AutomationsResult<()> {
        let summary = i.summary.as_ref().map(serde_json::to_string).transpose()?;
        self.store.with_automation_tables(|tx| {
            tx.execute(
                &format!(
                    "INSERT INTO automation_run_items({ITEM_COLUMNS}) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18,?19,?20,?21,?22)"
                ),
                params![
                    i.id,
                    i.run_id,
                    i.automation_id,
                    i.project_id,
                    i.project_name,
                    i.number as i64,
                    i.title,
                    i.url,
                    i.status.as_str(),
                    i.tries as i64,
                    i.started_at,
                    i.ended_at,
                    i.duration_ms,
                    i.cost_usd,
                    cost_source(i.cost_source),
                    i.branch,
                    i.pr_url,
                    i.report_path,
                    i.thread_id,
                    summary,
                    i.log,
                    i.reviewed as i64
                ],
            )
        })?;
        Ok(())
    }

    /// An error when the item has no row: nothing was saved.
    pub fn update_item(&self, i: &RunItem) -> AutomationsResult<()> {
        let summary = i.summary.as_ref().map(serde_json::to_string).transpose()?;
        let saved = self.store.with_automation_tables(|tx| {
            tx.execute(
                "UPDATE automation_run_items SET status=?2, tries=?3, started_at=?4, ended_at=?5, \
                 duration_ms=?6, cost_usd=?7, cost_source=?8, branch=?9, pr_url=?10, report_path=?11, \
                 thread_id=?12, summary_json=?13, log=?14, reviewed=?15 WHERE id=?1",
                params![
                    i.id,
                    i.status.as_str(),
                    i.tries as i64,
                    i.started_at,
                    i.ended_at,
                    i.duration_ms,
                    i.cost_usd,
                    cost_source(i.cost_source),
                    i.branch,
                    i.pr_url,
                    i.report_path,
                    i.thread_id,
                    summary,
                    i.log,
                    i.reviewed as i64
                ],
            )
        })?;
        if saved == 0 {
            return Err(AutomationsError::NotFound("the item is gone".into()));
        }
        Ok(())
    }

    pub fn get_item(&self, id: &str) -> AutomationsResult<Option<RunItem>> {
        Ok(self.store.with_automation_tables(|tx| {
            tx.query_row(
                &format!("SELECT {ITEM_COLUMNS} FROM automation_run_items WHERE id = ?1"),
                params![id],
                read_item,
            )
            .optional()
        })?)
    }

    /// The automation whose run works in this chat.
    pub fn automation_of_thread(&self, thread_id: &str) -> AutomationsResult<Option<String>> {
        Ok(self.store.with_automation_tables(|tx| {
            tx.query_row(
                "SELECT automation_id FROM automation_run_items WHERE thread_id = ?1 LIMIT 1",
                params![thread_id],
                |r| r.get(0),
            )
            .optional()
        })?)
    }

    pub fn run_items(&self, run_id: &str) -> AutomationsResult<Vec<RunItem>> {
        Ok(self.store.with_automation_tables(|tx| {
            let mut st = tx.prepare(&format!(
                "SELECT {ITEM_COLUMNS} FROM automation_run_items WHERE run_id = ?1 \
                 ORDER BY COALESCE(started_at, 0) ASC, id ASC"
            ))?;
            st.query_map(params![run_id], read_item)?
                .collect::<Result<Vec<_>, _>>()
        })?)
    }

    /// Items of an automation, newest first.
    pub fn items(&self, automation_id: &str, limit: usize) -> AutomationsResult<Vec<RunItem>> {
        Ok(self.store.with_automation_tables(|tx| {
            let mut st = tx.prepare(&format!(
                "SELECT {ITEM_COLUMNS} FROM automation_run_items WHERE automation_id = ?1 \
                 ORDER BY COALESCE(started_at, 0) DESC, id DESC LIMIT ?2"
            ))?;
            st.query_map(params![automation_id, limit as i64], read_item)?
                .collect::<Result<Vec<_>, _>>()
        })?)
    }

    /// Finished items not yet dismissed: "Needs your review".
    pub fn needs_review(&self, automation_id: &str) -> AutomationsResult<Vec<RunItem>> {
        Ok(self
            .items(automation_id, 500)?
            .into_iter()
            .filter(|i| i.status.needs_review() && !i.reviewed)
            .collect())
    }

    // ── Global stop ──

    pub fn stopped(&self) -> bool {
        matches!(
            self.store.get_kv(KV_STOPPED),
            Ok(Some(serde_json::Value::Bool(true)))
        )
    }

    pub fn set_stopped(&self, stopped: bool, now: i64) -> AutomationsResult<()> {
        if stopped {
            self.store.put_kv(KV_STOPPED, &json!(true), now)?;
        } else {
            self.store.delete_kv(KV_STOPPED)?;
        }
        Ok(())
    }
}

fn cost_source(c: CostSource) -> &'static str {
    match c {
        CostSource::Provider => "provider",
        CostSource::Estimate => "estimate",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    pub(crate) fn store() -> (tempfile::TempDir, AutomationStore) {
        let dir = tempfile::tempdir().unwrap();
        let s = Arc::new(FondationStore::open(dir.path()).unwrap());
        (dir, AutomationStore::new(s))
    }

    fn found(p: &str, n: u64) -> FoundIssue {
        FoundIssue {
            project_id: p.into(),
            project_name: p.into(),
            number: n,
            title: format!("issue {n}"),
            url: format!("https://github.com/o/{p}/issues/{n}"),
        }
    }

    #[test]
    fn merge_adds_at_the_end_and_drops_unlabeled_only_for_scanned_projects() {
        let (_d, s) = store();
        let scanned = vec!["a".to_string(), "b".to_string()];
        let (added, _) = s
            .merge_found("aut", &scanned, &[found("a", 1), found("b", 2)], 1)
            .unwrap();
        assert_eq!(added, 2);
        // b could not be read this time: its issue stays; a#1 lost its label: dropped.
        let (added, dropped) = s
            .merge_found("aut", &["a".to_string()], &[found("a", 3)], 2)
            .unwrap();
        assert_eq!((added, dropped), (1, 1));
        let keys: Vec<_> = s
            .queue("aut", true)
            .unwrap()
            .iter()
            .map(|q| q.key())
            .collect();
        assert_eq!(keys, ["b:2", "a:3"]);
    }

    #[test]
    fn user_removed_and_done_rows_do_not_come_back() {
        let (_d, s) = store();
        let scanned = vec!["a".to_string()];
        s.merge_found("aut", &scanned, &[found("a", 1), found("a", 2)], 1)
            .unwrap();
        s.set_queue_state("aut", "a", 1, QueueState::Removed)
            .unwrap();
        s.set_queue_state("aut", "a", 2, QueueState::Done).unwrap();
        let (added, dropped) = s
            .merge_found("aut", &scanned, &[found("a", 1), found("a", 2)], 2)
            .unwrap();
        assert_eq!((added, dropped), (0, 0));
        assert!(s.queue("aut", true).unwrap().is_empty());
        s.requeue("aut", "a", 1).unwrap();
        assert_eq!(s.queue("aut", true).unwrap().len(), 1);
    }

    #[test]
    fn reorder_puts_given_keys_first() {
        let (_d, s) = store();
        let scanned = vec!["a".to_string()];
        s.merge_found(
            "aut",
            &scanned,
            &[found("a", 1), found("a", 2), found("a", 3)],
            1,
        )
        .unwrap();
        s.reorder("aut", &["a:3".into(), "a:1".into()]).unwrap();
        let keys: Vec<_> = s
            .queue("aut", true)
            .unwrap()
            .iter()
            .map(|q| q.key())
            .collect();
        assert_eq!(keys, ["a:3", "a:1", "a:2"]);
        s.requeue_front("aut", "a", 2).unwrap();
        assert_eq!(s.queue("aut", true).unwrap()[0].key(), "a:2");
    }

    #[test]
    fn global_stop_round_trips() {
        let (_d, s) = store();
        assert!(!s.stopped());
        s.set_stopped(true, 1).unwrap();
        assert!(s.stopped());
        s.set_stopped(false, 2).unwrap();
        assert!(!s.stopped());
    }
}
